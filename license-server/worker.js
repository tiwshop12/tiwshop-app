// ===================== TIWSHOP License Server (Cloudflare Worker + D1) =====================
// ระบบล็อกคีย์: แอปส่ง {device, code} มาปลดล็อก -> ผูก 1 รหัส = 1 เครื่อง + นับอายุเมื่อเปิดใช้ครั้งแรก
// อายุ: 1d / 3d / 7d / 15d / 30d / 1y / perm (ถาวร)  ·  หน้าแอดมินที่ /admin
// ต้องตั้ง: D1 binding ชื่อ DB, secret ADMIN_PASS, secret SIGN_SECRET

const CODE_CHARS = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; // ตัด 0 O 1 I ออกกันสับสน
const KIND_SEC = { '1d': 86400, '3d': 259200, '7d': 604800, '15d': 1296000, '30d': 2592000, '1y': 31536000, 'perm': 0 };
const KIND_NAME = { '1d': '1 วัน', '3d': '3 วัน', '7d': '7 วัน', '15d': '15 วัน', '30d': '30 วัน', '1y': '1 ปี', 'perm': 'ถาวร' };

const now = () => Math.floor(Date.now() / 1000);
const J = (o, s = 200) => new Response(JSON.stringify(o), { status: s, headers: { 'content-type': 'application/json; charset=utf-8', 'access-control-allow-origin': '*', 'access-control-allow-headers': '*', 'access-control-allow-methods': 'GET,POST,OPTIONS' } });

function rnd(n) { let s = ''; const a = new Uint8Array(n); crypto.getRandomValues(a); for (let i = 0; i < n; i++) s += CODE_CHARS[a[i] % CODE_CHARS.length]; return s; }
function newCode() { return `TIW-${rnd(4)}-${rnd(4)}-${rnd(4)}`; }

async function hmac(secret, msg) {
  const k = await crypto.subtle.importKey('raw', new TextEncoder().encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const sig = await crypto.subtle.sign('HMAC', k, new TextEncoder().encode(msg));
  return [...new Uint8Array(sig)].map(b => b.toString(16).padStart(2, '0')).join('');
}
async function makeToken(secret, device, code, exp) {
  const payload = btoa(JSON.stringify({ d: device, c: code, e: exp }));
  return payload + '.' + (await hmac(secret, payload));
}

async function ensureSchema(env) {
  await env.DB.exec("CREATE TABLE IF NOT EXISTS licenses (code TEXT PRIMARY KEY, kind TEXT NOT NULL, customer TEXT, phone TEXT, note TEXT, device TEXT, activated_at INTEGER, expires_at INTEGER, status TEXT DEFAULT 'active', created_at INTEGER)");
}

export default {
  async fetch(req, env) {
    const url = new URL(req.url);
    const p = url.pathname;
    if (req.method === 'OPTIONS') return J({ ok: true });
    try {
      await ensureSchema(env);

      // ---------- แอปเรียกปลดล็อก ----------
      if (p === '/api/activate' && req.method === 'POST') {
        const b = await req.json().catch(() => ({}));
        const device = (b.device || '').trim(), code = (b.code || '').trim().toUpperCase();
        if (!device || !code) return J({ ok: false, err: 'ข้อมูลไม่ครบ' });
        const row = await env.DB.prepare('SELECT * FROM licenses WHERE code=?').bind(code).first();
        if (!row) return J({ ok: false, err: 'รหัสปลดล็อกไม่ถูกต้อง' });
        if (row.status === 'revoked') return J({ ok: false, err: 'รหัสนี้ถูกระงับการใช้งาน' });
        let { device: dev, activated_at, expires_at } = row;
        // ถ้าล็อกเครื่องไว้แล้ว (ร้านผูกตอนออกรหัส หรือเปิดใช้ไปแล้ว) ต้องเป็นเครื่องเดิมเท่านั้น
        if (dev && dev !== device) return J({ ok: false, err: 'รหัสนี้ล็อกกับอีกเครื่องแล้ว' });
        if (!activated_at) { // เปิดใช้ครั้งแรก -> ผูกเครื่อง (ถ้ายังไม่ล็อกไว้) + เริ่มนับอายุ
          dev = device; activated_at = now();
          expires_at = row.kind === 'perm' ? null : activated_at + KIND_SEC[row.kind];
          await env.DB.prepare('UPDATE licenses SET device=?, activated_at=?, expires_at=? WHERE code=?').bind(dev, activated_at, expires_at, code).run();
        }
        if (expires_at && now() > expires_at) return J({ ok: false, err: 'รหัสหมดอายุแล้ว' });
        const token = await makeToken(env.SIGN_SECRET, device, code, expires_at || 0);
        return J({ ok: true, kind: row.kind, kindName: KIND_NAME[row.kind], expiresAt: expires_at || 0, token });
      }

      // ---------- แอปเช็คสถานะซ้ำ (เผื่อถูกระงับ/หมดอายุ) ----------
      if (p === '/api/check' && req.method === 'POST') {
        const b = await req.json().catch(() => ({}));
        const device = (b.device || '').trim(), code = (b.code || '').trim().toUpperCase();
        const row = await env.DB.prepare('SELECT * FROM licenses WHERE code=?').bind(code).first();
        if (!row || row.status === 'revoked') return J({ ok: false, err: 'ถูกระงับ' });
        if (row.device && row.device !== device) return J({ ok: false, err: 'เครื่องไม่ตรง' });
        if (row.expires_at && now() > row.expires_at) return J({ ok: false, err: 'หมดอายุ' });
        return J({ ok: true, expiresAt: row.expires_at || 0 });
      }

      // ---------- หน้าแอดมิน ----------
      if (p === '/admin' || p === '/admin/') return new Response(ADMIN_HTML, { headers: { 'content-type': 'text/html; charset=utf-8' } });

      // ---------- Admin API (ต้องมี header X-Admin = ADMIN_PASS) ----------
      if (p.startsWith('/api/admin/')) {
        if ((req.headers.get('x-admin') || '') !== env.ADMIN_PASS) return J({ ok: false, err: 'รหัสผ่านแอดมินไม่ถูกต้อง' }, 401);

        if (p === '/api/admin/list') {
          const { results } = await env.DB.prepare('SELECT * FROM licenses ORDER BY created_at DESC').all();
          const t = now();
          const rows = results.map(r => ({
            code: r.code, kind: r.kind, kindName: KIND_NAME[r.kind], customer: r.customer || '', phone: r.phone || '', note: r.note || '',
            device: r.device || '', bound: r.device ? 1 : 0,
            activatedAt: r.activated_at || 0, expiresAt: r.expires_at || 0, status: r.status,
            state: r.status === 'revoked' ? 'revoked' : (!r.activated_at ? 'unused' : (r.kind === 'perm' ? 'perm' : (r.expires_at && t > r.expires_at ? 'expired' : (r.expires_at && r.expires_at - t < 259200 ? 'near' : 'active')))),
          }));
          const stat = { total: rows.length, active: 0, near: 0, expired: 0, perm: 0, unused: 0 };
          for (const r of rows) { if (r.state === 'active') stat.active++; else if (r.state === 'near') { stat.active++; stat.near++; } else if (r.state === 'expired') stat.expired++; else if (r.state === 'perm') { stat.active++; stat.perm++; } else if (r.state === 'unused') stat.unused++; }
          return J({ ok: true, stat, rows });
        }
        if (p === '/api/admin/gen' && req.method === 'POST') {
          const b = await req.json().catch(() => ({}));
          const kind = b.kind;
          const device = (b.device || '').trim().toUpperCase();
          if (!KIND_SEC.hasOwnProperty(kind)) return J({ ok: false, err: 'ประเภทอายุไม่ถูกต้อง' });
          if (device && !/^TIW-[A-Z0-9]{4}-[A-Z0-9]{4}$/.test(device)) return J({ ok: false, err: 'รหัสเครื่องไม่ถูกต้อง (ตัวอย่าง TIW-XXXX-XXXX)' });
          // ถ้าระบุรหัสเครื่อง = ล็อกเครื่องตั้งแต่แรก ออกได้ทีละ 1 รหัส
          const count = device ? 1 : Math.min(Math.max(parseInt(b.count || 1), 1), 100);
          const made = [];
          for (let i = 0; i < count; i++) {
            const code = newCode();
            await env.DB.prepare('INSERT INTO licenses (code, kind, customer, phone, note, device, created_at) VALUES (?,?,?,?,?,?,?)')
              .bind(code, kind, (b.customer || '').trim(), (b.phone || '').trim(), (b.note || '').trim(), device || null, now()).run();
            made.push(code);
          }
          return J({ ok: true, codes: made });
        }
        if (p === '/api/admin/reset' && req.method === 'POST') { // รีเซ็ตเครื่อง (ให้ย้ายไปเครื่องใหม่) — อายุคงเดิม
          const b = await req.json().catch(() => ({}));
          await env.DB.prepare('UPDATE licenses SET device=NULL WHERE code=?').bind((b.code || '').toUpperCase()).run();
          return J({ ok: true });
        }
        if (p === '/api/admin/revoke' && req.method === 'POST') {
          const b = await req.json().catch(() => ({}));
          await env.DB.prepare('UPDATE licenses SET status=? WHERE code=?').bind(b.on ? 'revoked' : 'active', (b.code || '').toUpperCase()).run();
          return J({ ok: true });
        }
        if (p === '/api/admin/edit' && req.method === 'POST') { // แก้ชื่อลูกค้า/เบอร์/โน้ต
          const b = await req.json().catch(() => ({}));
          await env.DB.prepare('UPDATE licenses SET customer=?, phone=?, note=? WHERE code=?').bind(b.customer || '', b.phone || '', b.note || '', (b.code || '').toUpperCase()).run();
          return J({ ok: true });
        }
        if (p === '/api/admin/delete' && req.method === 'POST') {
          const b = await req.json().catch(() => ({}));
          await env.DB.prepare('DELETE FROM licenses WHERE code=?').bind((b.code || '').toUpperCase()).run();
          return J({ ok: true });
        }
        return J({ ok: false, err: 'not found' }, 404);
      }

      if (p === '/') return new Response('TIWSHOP License Server · ok', { headers: { 'content-type': 'text/plain; charset=utf-8' } });
      return J({ ok: false, err: 'not found' }, 404);
    } catch (e) {
      return J({ ok: false, err: 'server error: ' + e.message }, 500);
    }
  },
};

const ADMIN_HTML = `<!DOCTYPE html><html lang="th"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>TIWSHOP · จัดการรหัสปลดล็อก</title>
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link href="https://fonts.googleapis.com/css2?family=Kanit:wght@300;400;500;600;700&family=JetBrains+Mono:wght@600;700&family=Orbitron:wght@600;700;800;900&display=swap" rel="stylesheet">
<style>
:root{
 --grn:#3cff8a;--grn2:#17c767;--amb:#ffb020;--red:#ff4d5e;--cy:#35c5ff;--mut:#8aa0b4;
 --bg0:#05080c;--card:rgba(18,26,36,.66);--line:rgba(255,255,255,.08);--ink:#eaf2f8;
}
*{box-sizing:border-box;font-family:'Kanit',system-ui,-apple-system,sans-serif}
html,body{margin:0;min-height:100%}
body{background:var(--bg0);color:var(--ink);position:relative;overflow-x:hidden;-webkit-font-smoothing:antialiased}
body::before,body::after{content:'';position:fixed;z-index:0;filter:blur(90px);opacity:.55;pointer-events:none;border-radius:50%}
body::before{width:65vw;height:65vw;left:-18vw;top:-22vw;background:radial-gradient(circle,#0f8f52,transparent 60%);animation:f1 20s ease-in-out infinite alternate}
body::after{width:58vw;height:58vw;right:-22vw;top:28vh;background:radial-gradient(circle,#12567f,transparent 60%);animation:f2 26s ease-in-out infinite alternate}
@keyframes f1{to{transform:translate(9vw,11vh) scale(1.18)}}
@keyframes f2{to{transform:translate(-7vw,-9vh) scale(1.12)}}
.wrap{position:relative;z-index:1;max-width:1180px;margin:0 auto;padding:24px 16px 70px}
@property --a{syntax:'<angle>';inherits:false;initial-value:0deg}
.brand{display:flex;margin-bottom:6px}
.titlewrap{position:relative;display:inline-block}
.titlewrap::before{content:'';position:absolute;inset:-7px;border-radius:22px;z-index:0;
 background:conic-gradient(from var(--a),#ff2d2d,#ff9a00,#ffe600,#28ff7a,#00e5ff,#2a6bff,#c400ff,#ff2d7a,#ff2d2d);
 filter:blur(16px);opacity:.6;animation:spin 4.5s linear infinite}
.titlebox{position:relative;z-index:1;border-radius:16px;padding:14px 22px;background:#070b11;overflow:hidden}
.titlebox::before{content:'';position:absolute;inset:0;padding:2.5px;border-radius:16px;z-index:0;
 background:conic-gradient(from var(--a),#ff2d2d,#ff9a00,#ffe600,#28ff7a,#00e5ff,#2a6bff,#c400ff,#ff2d7a,#ff2d2d);
 -webkit-mask:linear-gradient(#000 0 0) content-box,linear-gradient(#000 0 0);-webkit-mask-composite:xor;
 mask:linear-gradient(#000 0 0) content-box,linear-gradient(#000 0 0);mask-composite:exclude;
 animation:spin 4.5s linear infinite}
.ttl{position:relative;z-index:1;font-family:'Orbitron',sans-serif;font-weight:800;letter-spacing:1.5px;line-height:1.25;
 font-size:clamp(14px,4.3vw,26px);color:#eaf2f8;text-shadow:0 0 18px rgba(255,255,255,.12)}
.ttl .app{background:linear-gradient(90deg,#9effc6,var(--grn));-webkit-background-clip:text;background-clip:text;color:transparent;
 text-shadow:0 0 20px rgba(60,255,138,.4)}
@keyframes spin{to{--a:360deg}}
.sub{color:var(--mut);font-size:13px;margin:12px 0 20px 2px}
.stats{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:12px;margin-bottom:18px}
.stat{position:relative;background:var(--card);backdrop-filter:blur(16px);-webkit-backdrop-filter:blur(16px);
 border:1px solid var(--line);border-radius:18px;padding:16px 16px 14px;overflow:hidden;transition:transform .25s,box-shadow .25s,border-color .25s}
.stat::after{content:'';position:absolute;inset:0;border-radius:18px;pointer-events:none;
 box-shadow:inset 0 1px 0 rgba(255,255,255,.07)}
.stat::before{content:'';position:absolute;right:-30px;top:-30px;width:90px;height:90px;border-radius:50%;
 background:radial-gradient(circle,color-mix(in srgb,var(--c) 40%,transparent),transparent 70%);opacity:.6}
.stat:hover{transform:translateY(-5px);border-color:color-mix(in srgb,var(--c) 45%,var(--line));
 box-shadow:0 14px 34px rgba(0,0,0,.5),0 0 28px color-mix(in srgb,var(--c) 22%,transparent)}
.stat .n{position:relative;font-family:'Orbitron',sans-serif;font-size:32px;font-weight:800;line-height:1;color:var(--c);
 text-shadow:0 0 20px color-mix(in srgb,var(--c) 55%,transparent)}
.stat .l{position:relative;color:var(--mut);font-size:12.5px;margin-top:7px;font-weight:400}
.bar{display:flex;gap:10px;flex-wrap:wrap;align-items:center;margin-bottom:14px}
.search{position:relative;flex:1;min-width:210px}
.search .si{position:absolute;left:13px;top:50%;transform:translateY(-50%);color:var(--mut);font-size:17px}
.search input{width:100%;padding:12px 14px 12px 38px}
input,select{background:rgba(8,13,19,.8);border:1px solid var(--line);color:var(--ink);border-radius:12px;
 padding:12px 13px;font-size:14px;outline:none;transition:border-color .2s,box-shadow .2s}
input::placeholder{color:#5f738a}
input:focus,select:focus{border-color:var(--grn);box-shadow:0 0 0 3px rgba(60,255,138,.15)}
button{cursor:pointer;border:1px solid var(--line);background:rgba(255,255,255,.04);color:var(--ink);
 border-radius:12px;padding:12px 16px;font-size:14px;font-weight:500;transition:transform .15s,box-shadow .2s,background .2s,border-color .2s}
button:active{transform:translateY(1px)}
.go{border:none;color:#03130a;font-weight:700;background:linear-gradient(135deg,#78ffb3,var(--grn2));
 box-shadow:0 8px 22px rgba(60,255,138,.32),inset 0 1px 0 rgba(255,255,255,.4)}
.go:hover{box-shadow:0 10px 30px rgba(60,255,138,.45);transform:translateY(-2px)}
.ghost:hover{border-color:rgba(255,255,255,.22);background:rgba(255,255,255,.07)}
.panel{background:var(--card);backdrop-filter:blur(16px);-webkit-backdrop-filter:blur(16px);
 border:1px solid var(--line);border-radius:20px;overflow:hidden;box-shadow:0 20px 50px rgba(0,0,0,.4)}
.scroll{overflow:auto;max-height:62vh}
table{width:100%;border-collapse:collapse;font-size:13.5px}
th,td{text-align:left;padding:13px 12px;white-space:nowrap}
.cen{text-align:center}
thead th{position:sticky;top:0;z-index:2;color:var(--mut);font-weight:600;font-size:12px;letter-spacing:.3px;
 background:rgba(12,18,26,.92);backdrop-filter:blur(10px);border-bottom:1px solid var(--line)}
tbody tr{border-bottom:1px solid rgba(255,255,255,.05);transition:background .15s,box-shadow .15s}
tbody tr:last-child{border-bottom:none}
tbody tr:hover{background:linear-gradient(90deg,rgba(60,255,138,.09),transparent 60%);box-shadow:inset 3px 0 0 var(--grn)}
.code{font-family:'JetBrains Mono',monospace;font-weight:700;color:#d7ffe8;text-shadow:0 0 14px rgba(60,255,138,.25)}
.mut{color:var(--mut)}
.pill{display:inline-block;padding:4px 11px;border-radius:30px;font-size:11.5px;font-weight:600;border:1px solid transparent}
.s-active{color:var(--grn);background:color-mix(in srgb,var(--grn) 15%,transparent);border-color:color-mix(in srgb,var(--grn) 35%,transparent);box-shadow:0 0 14px color-mix(in srgb,var(--grn) 25%,transparent)}
.s-near{color:var(--amb);background:color-mix(in srgb,var(--amb) 15%,transparent);border-color:color-mix(in srgb,var(--amb) 35%,transparent)}
.s-expired{color:var(--red);background:color-mix(in srgb,var(--red) 15%,transparent);border-color:color-mix(in srgb,var(--red) 35%,transparent)}
.s-perm{color:var(--cy);background:color-mix(in srgb,var(--cy) 15%,transparent);border-color:color-mix(in srgb,var(--cy) 35%,transparent)}
.s-unused{color:var(--mut);background:rgba(255,255,255,.05);border-color:var(--line)}
.s-revoked{color:#9aa;background:rgba(150,150,150,.12);border-color:rgba(150,150,150,.25)}
.act{display:flex;gap:6px}
.sm{padding:6px 10px;font-size:12px;font-weight:600;border-radius:9px;background:rgba(255,255,255,.04)}
.a-grn:hover{color:var(--grn);border-color:color-mix(in srgb,var(--grn) 50%,transparent);background:color-mix(in srgb,var(--grn) 12%,transparent)}
.a-cy:hover{color:var(--cy);border-color:color-mix(in srgb,var(--cy) 50%,transparent);background:color-mix(in srgb,var(--cy) 12%,transparent)}
.a-amb:hover{color:var(--amb);border-color:color-mix(in srgb,var(--amb) 50%,transparent);background:color-mix(in srgb,var(--amb) 12%,transparent)}
.a-red:hover{color:var(--red);border-color:color-mix(in srgb,var(--red) 50%,transparent);background:color-mix(in srgb,var(--red) 12%,transparent)}
.empty{padding:50px 0;text-align:center}
dialog{background:rgba(16,23,32,.9);backdrop-filter:blur(22px);-webkit-backdrop-filter:blur(22px);color:var(--ink);
 border:1px solid var(--line);border-radius:22px;padding:22px;width:min(440px,92vw);
 box-shadow:0 30px 80px rgba(0,0,0,.6),0 0 0 1px rgba(60,255,138,.08)}
dialog::backdrop{background:rgba(2,5,8,.6);backdrop-filter:blur(4px)}
dialog h3{margin:0 0 4px;color:var(--grn);font-size:19px}
dialog .hint{color:var(--mut);font-size:12.5px;margin-bottom:14px}
.row{display:flex;gap:9px;margin-bottom:9px}.row>*{flex:1}
.full{width:100%;margin-bottom:9px}
.lock-note{font-size:12px;line-height:1.55;color:var(--mut);background:rgba(60,255,138,.06);
 border:1px solid rgba(60,255,138,.18);border-radius:11px;padding:10px 12px;margin:4px 0 2px}
.gen-out{font-family:'JetBrains Mono',monospace;font-size:14px;background:rgba(8,13,19,.85);border:1px solid rgba(60,255,138,.25);
 border-radius:12px;padding:12px;max-height:170px;overflow:auto;white-space:pre-wrap;margin-top:12px;color:var(--grn);
 box-shadow:inset 0 0 20px rgba(60,255,138,.08)}
.dlg-foot{display:flex;gap:9px;margin-top:14px}.dlg-foot button{flex:1}
</style></head><body><div class="wrap">
<div class="brand"><div class="titlewrap"><div class="titlebox"><div class="ttl">TIWSHOP SMART GAUGE <span class="app">APP</span></div></div></div></div>
<div class="sub">จัดการรหัสปลดล็อก · ออกรหัส / ดูอายุ / ผูกเครื่อง 1 รหัส = 1 เครื่อง</div>
<div id="app"><div class="empty mut">กำลังโหลด…</div></div>
</div>

<dialog id="dlgGen">
<h3>ออกรหัสใหม่</h3><div class="hint">เลือกอายุการใช้งาน แล้วกดออกรหัส</div>
<div class="row">
 <select id="gKind">
  <option value="1d">1 วัน</option><option value="3d">3 วัน</option><option value="7d">7 วัน</option>
  <option value="15d">15 วัน</option><option value="30d" selected>30 วัน</option><option value="1y">1 ปี</option><option value="perm">ถาวร</option>
 </select>
 <input id="gCount" type="number" value="1" min="1" max="100" placeholder="จำนวน">
</div>
<div class="row"><input id="gCust" placeholder="ชื่อลูกค้า (ไม่บังคับ)"><input id="gPhone" placeholder="เบอร์โทร (ไม่บังคับ)"></div>
<input id="gNote" class="full" placeholder="โน้ต (ไม่บังคับ)">
<input id="gDev" class="full" placeholder="รหัสเครื่องลูกค้า เช่น TIW-XXXX-XXXX" style="font-family:'JetBrains Mono',monospace" oninput="this.value=this.value.toUpperCase();document.getElementById('gCount').disabled=!!this.value.trim()">
<div class="lock-note">🔒 ใส่รหัสเครื่อง = ล็อกรหัสนี้ให้ใช้ได้<b>เฉพาะเครื่องนั้น</b> เอาไปแจกต่อไม่ได้ (ออกทีละ 1) · เว้นว่าง = ใครเปิดก่อนผูกเครื่องนั้นอัตโนมัติ</div>
<div class="gen-out" id="gOut" style="display:none"></div>
<div class="dlg-foot"><button class="ghost" onclick="document.getElementById('dlgGen').close()">ปิด</button><button class="go" onclick="doGen()">ออกรหัส</button></div>
</dialog>

<script>
var PASS=localStorage.getItem('tiw_admin')||'';
var ROWS=[];
function esc(s){return(''+s).replace(/[<>&]/g,function(c){return{'<':'&lt;','>':'&gt;','&':'&amp;'}[c];});}
function api(path,body){return fetch(path,{method:body?'POST':'GET',headers:{'x-admin':PASS,'content-type':'application/json'},body:body?JSON.stringify(body):undefined}).then(function(r){return r.json();});}
function login(){var p=prompt('รหัสผ่านแอดมิน');if(p===null)return;PASS=p;localStorage.setItem('tiw_admin',p);load();}
function fmtDate(e){if(!e)return'—';var d=new Date(e*1000);return d.toLocaleString('th-TH',{day:'2-digit',month:'2-digit',year:'numeric',hour:'2-digit',minute:'2-digit'});}
function stateLabel(s){return{active:'ใช้งานอยู่',near:'ใกล้หมดอายุ',expired:'หมดอายุแล้ว',perm:'ถาวร',unused:'ยังไม่เปิดใช้',revoked:'ระงับ'}[s]||s;}
function load(){
 api('/api/admin/list').then(function(d){
  if(!d.ok){document.getElementById('app').innerHTML='<div class="empty"><button class="go" onclick="login()">🔓 ใส่รหัสผ่านแอดมิน</button></div>';return;}
  ROWS=d.rows;render(d.stat);
 });
}
function render(stat){
 var st=[['ใช้งานอยู่',stat.active,'grn'],['ใกล้หมดอายุ (3 วัน)',stat.near,'amb'],['หมดอายุแล้ว',stat.expired,'red'],['ถาวร',stat.perm,'cy'],['ยังไม่เปิดใช้',stat.unused,'mut'],['ทั้งหมด',stat.total,'grn']];
 var h='<div class="stats">';
 st.forEach(function(s){h+='<div class="stat" style="--c:var(--'+s[2]+')"><div class="n">'+s[1]+'</div><div class="l">'+s[0]+'</div></div>';});
 h+='</div>';
 h+='<div class="bar"><div class="search"><span class="si">⌕</span><input id="q" placeholder="ค้นหา รหัส / ลูกค้า / เบอร์" oninput="draw()"></div>'+
    '<button class="go" id="btnGen">+ ออกรหัสใหม่</button>'+
    '<button class="ghost" onclick="load()">↻ รีเฟรช</button></div>';
 h+='<div class="panel"><div class="scroll"><table><thead><tr>'+
    '<th>รหัสใช้งาน</th><th>ลูกค้า</th><th>อายุ</th><th class="cen">เครื่อง</th><th>หมดอายุ</th><th>สถานะ</th><th></th>'+
    '</tr></thead><tbody id="tb"></tbody></table></div></div>';
 document.getElementById('app').innerHTML=h;
 document.getElementById('btnGen').onclick=function(){document.getElementById('dlgGen').showModal();};
 draw();
}
function mkBtn(label,cls,act,r){var b=document.createElement('button');b.className='sm '+cls;b.textContent=label;b.onclick=function(){handle(act,r);};return b;}
function handle(act,r){
 if(act==='copy'){copy(r.code);}
 else if(act==='reset'){if(confirm('รีเซ็ตเครื่องของ '+r.code+' ? (ให้ย้ายไปเครื่องใหม่ได้ อายุคงเดิม)'))api('/api/admin/reset',{code:r.code}).then(load);}
 else if(act==='revoke'){api('/api/admin/revoke',{code:r.code,on:r.status!=='revoked'}).then(load);}
 else if(act==='del'){if(confirm('ลบรหัส '+r.code+' ถาวร?'))api('/api/admin/delete',{code:r.code}).then(load);}
}
function draw(){
 var qel=document.getElementById('q');var q=(qel?qel.value:'').toLowerCase();
 var tb=document.getElementById('tb');tb.innerHTML='';
 ROWS.filter(function(r){return!q||(r.code+r.customer+r.phone).toLowerCase().indexOf(q)>=0;}).forEach(function(r){
  var tr=document.createElement('tr');
  var exp=r.kind==='perm'?'ไม่หมดอายุ':(r.activatedAt?fmtDate(r.expiresAt):'เริ่มนับเมื่อเปิดใช้');
  tr.innerHTML='<td class="code">'+r.code+'</td>'+
   '<td>'+(r.customer?esc(r.customer):'<span class="mut">—</span>')+(r.phone?' <span class="mut">'+esc(r.phone)+'</span>':'')+'</td>'+
   '<td>'+r.kindName+'</td>'+
   '<td class="cen">'+r.bound+'/1</td>'+
   '<td>'+exp+'</td>'+
   '<td><span class="pill s-'+r.state+'">'+stateLabel(r.state)+'</span></td>'+
   '<td></td>';
  var act=tr.lastChild;var box=document.createElement('div');box.className='act';
  box.appendChild(mkBtn('คัดลอก','a-grn','copy',r));
  box.appendChild(mkBtn('รีเซ็ตเครื่อง','a-cy','reset',r));
  box.appendChild(mkBtn(r.status==='revoked'?'ปลดระงับ':'ระงับ','a-amb','revoke',r));
  box.appendChild(mkBtn('ลบ','a-red','del',r));
  act.appendChild(box);
  tb.appendChild(tr);
 });
}
function copy(c){navigator.clipboard.writeText(c);}
function doGen(){
 var dev=(document.getElementById('gDev').value||'').trim().toUpperCase();
 api('/api/admin/gen',{kind:document.getElementById('gKind').value,count:document.getElementById('gCount').value,customer:document.getElementById('gCust').value,phone:document.getElementById('gPhone').value,note:document.getElementById('gNote').value,device:dev}).then(function(d){
  if(!d.ok){alert(d.err||'ผิดพลาด');return;}
  var o=document.getElementById('gOut');o.style.display='block';
  o.textContent=d.codes.join(String.fromCharCode(10))+(dev?(String.fromCharCode(10)+'🔒 ล็อกกับเครื่อง '+dev):'');
  load();
 });
}
load();
</script></body></html>`;

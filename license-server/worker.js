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

const ADMIN_HTML = `<!DOCTYPE html><html lang="th"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>TIWSHOP · จัดการรหัสปลดล็อก</title>
<style>
:root{--bg:#0a0f14;--card:#121a24;--line:#1e2b3a;--grn:#3cff8a;--amb:#ffb020;--red:#ff4d4d;--cy:#35c5ff;--mut:#8aa0b4}
*{box-sizing:border-box;font-family:system-ui,-apple-system,'Segoe UI',sans-serif}
body{margin:0;background:var(--bg);color:#e8eef4}
.wrap{max-width:1200px;margin:0 auto;padding:16px}
h1{font-size:20px;margin:0 0 4px;color:var(--grn)} .sub{color:var(--mut);font-size:13px;margin-bottom:14px}
.stats{display:grid;grid-template-columns:repeat(auto-fit,minmax(120px,1fr));gap:10px;margin-bottom:14px}
.stat{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:12px}
.stat .n{font-size:26px;font-weight:700} .stat .l{color:var(--mut);font-size:12px}
.bar{display:flex;gap:8px;flex-wrap:wrap;align-items:center;margin-bottom:12px}
input,select,button{background:#0e151d;border:1px solid var(--line);color:#e8eef4;border-radius:9px;padding:9px 11px;font-size:14px}
button{cursor:pointer} button.go{background:var(--grn);color:#002;border:none;font-weight:700}
button.sm{padding:5px 8px;font-size:12px}
table{width:100%;border-collapse:collapse;font-size:13px}
th,td{text-align:left;padding:9px 8px;border-bottom:1px solid var(--line);white-space:nowrap}
th{color:var(--mut);font-weight:600;position:sticky;top:0;background:var(--bg)}
.code{font-family:ui-monospace,monospace;font-weight:700}
.pill{padding:2px 8px;border-radius:20px;font-size:11px;font-weight:700}
.s-active{background:#0f3a24;color:var(--grn)} .s-near{background:#3a2e0f;color:var(--amb)} .s-expired{background:#3a1414;color:var(--red)}
.s-perm{background:#0f2c3a;color:var(--cy)} .s-unused{background:#232c38;color:var(--mut)} .s-revoked{background:#2a2a2a;color:#888}
.tbl{background:var(--card);border:1px solid var(--line);border-radius:12px;overflow:auto;max-height:65vh}
dialog{background:var(--card);color:#e8eef4;border:1px solid var(--line);border-radius:14px;padding:18px;width:min(420px,92vw)}
dialog h3{margin:0 0 12px;color:var(--grn)} .row{display:flex;gap:8px;margin-bottom:8px} .row>*{flex:1}
.gen-out{font-family:ui-monospace,monospace;background:#0e151d;border:1px solid var(--line);border-radius:9px;padding:10px;max-height:160px;overflow:auto;white-space:pre-wrap;margin-top:8px}
.muted{color:var(--mut)}
</style></head><body><div class="wrap">
<h1>TIWSHOP · จัดการรหัสปลดล็อก</h1><div class="sub">ออกรหัส / ดูอายุ / ผูกเครื่อง 1 รหัส = 1 เครื่อง</div>
<div id="app" class="muted">กำลังโหลด…</div>
</div>

<dialog id="dlgGen"><h3>ออกรหัสใหม่</h3>
<div class="row"><select id="gKind">
<option value="1d">1 วัน</option><option value="3d">3 วัน</option><option value="7d">7 วัน</option>
<option value="15d">15 วัน</option><option value="30d" selected>30 วัน</option><option value="1y">1 ปี</option><option value="perm">ถาวร</option>
</select><input id="gCount" type="number" value="1" min="1" max="100" placeholder="จำนวน"></div>
<div class="row"><input id="gCust" placeholder="ชื่อลูกค้า (ไม่บังคับ)"><input id="gPhone" placeholder="เบอร์โทร (ไม่บังคับ)"></div>
<input id="gNote" placeholder="โน้ต (ไม่บังคับ)" style="width:100%">
<input id="gDev" placeholder="รหัสเครื่องลูกค้า เช่น TIW-XXXX-XXXX" oninput="this.value=this.value.toUpperCase();gCount.disabled=!!this.value.trim()" style="width:100%;margin-top:8px;font-family:ui-monospace,monospace">
<div class="muted" style="font-size:12px;margin-top:6px;line-height:1.5">🔒 ใส่รหัสเครื่อง = ล็อกรหัสนี้ให้ใช้ได้<b>เฉพาะเครื่องนั้น</b> เอาไปแจกต่อไม่ได้ (ออกทีละ 1) · เว้นว่าง = ใครเปิดก่อนผูกเครื่องนั้นอัตโนมัติ</div>
<div class="gen-out" id="gOut" style="display:none"></div>
<div class="row" style="margin-top:12px"><button onclick="dlgGen.close()">ปิด</button><button class="go" onclick="doGen()">ออกรหัส</button></div>
</dialog>

<script>
let PASS = localStorage.getItem('tiw_admin') || '';
let ROWS = [];
async function api(path, body){
  const r = await fetch(path, {method: body?'POST':'GET', headers:{'x-admin':PASS,'content-type':'application/json'}, body: body?JSON.stringify(body):undefined});
  return r.json();
}
async function login(){
  const p = prompt('รหัสผ่านแอดมิน'); if(p===null) return;
  PASS = p; localStorage.setItem('tiw_admin', p); load();
}
function fmtDate(e){ if(!e) return '—'; const d=new Date(e*1000); return d.toLocaleString('th-TH',{day:'2-digit',month:'2-digit',year:'numeric',hour:'2-digit',minute:'2-digit'}); }
function stateLabel(s){ return {active:'ใช้งานอยู่',near:'ใกล้หมดอายุ',expired:'หมดอายุแล้ว',perm:'ถาวร',unused:'ยังไม่เปิดใช้',revoked:'ระงับ'}[s]||s; }
async function load(){
  const d = await api('/api/admin/list');
  if(!d.ok){ document.getElementById('app').innerHTML = '<button class="go" onclick="login()">ใส่รหัสผ่านแอดมิน</button>'; return; }
  ROWS = d.rows; render(d.stat);
}
function render(stat){
  const st = [['ใช้งานอยู่',stat.active,'grn'],['ใกล้หมดอายุ (3 วัน)',stat.near,'amb'],['หมดอายุแล้ว',stat.expired,'red'],['ถาวร',stat.perm,'cy'],['ยังไม่เปิดใช้',stat.unused,'mut'],['ทั้งหมด',stat.total,'']];
  let h = '<div class="stats">'+st.map(s=>'<div class="stat"><div class="n" style="color:var(--'+(s[2]||'')+')">'+s[1]+'</div><div class="l">'+s[0]+'</div></div>').join('')+'</div>';
  h += '<div class="bar"><input id="q" placeholder="ค้นหา รหัส / ลูกค้า / เบอร์" oninput="draw()" style="flex:1;min-width:200px"><button class="go" onclick="dlgGen.showModal()">+ ออกรหัสใหม่</button><button class="sm" onclick="load()">รีเฟรช</button></div>';
  h += '<div class="tbl"><table><thead><tr><th>รหัสใช้งาน</th><th>ลูกค้า</th><th>อายุ</th><th>เครื่อง</th><th>หมดอายุ</th><th>สถานะ</th><th></th></tr></thead><tbody id="tb"></tbody></table></div>';
  document.getElementById('app').innerHTML = h; draw();
}
function draw(){
  const q=(document.getElementById('q')?.value||'').toLowerCase();
  const tb=document.getElementById('tb'); tb.innerHTML='';
  ROWS.filter(r=> !q || (r.code+r.customer+r.phone).toLowerCase().includes(q)).forEach(r=>{
    const tr=document.createElement('tr');
    tr.innerHTML = '<td class="code">'+r.code+'</td>'
      +'<td>'+(r.customer||'<span class=muted>—</span>')+(r.phone?' <span class=muted>'+r.phone+'</span>':'')+'</td>'
      +'<td>'+r.kindName+'</td>'
      +'<td>'+r.bound+'/1</td>'
      +'<td>'+(r.kind==='perm'?'ไม่หมดอายุ':(r.activatedAt?fmtDate(r.expiresAt):'เริ่มนับเมื่อเปิดใช้'))+'</td>'
      +'<td><span class="pill s-'+r.state+'">'+stateLabel(r.state)+'</span></td>'
      +'<td><button class="sm" onclick="copy(\\''+r.code+'\\')">คัดลอก</button> '
        +'<button class="sm" onclick="reset(\\''+r.code+'\\')">รีเซ็ตเครื่อง</button> '
        +'<button class="sm" onclick="revoke(\\''+r.code+'\\','+(r.status==='revoked'?0:1)+')">'+(r.status==='revoked'?'ปลดระงับ':'ระงับ')+'</button> '
        +'<button class="sm" onclick="del(\\''+r.code+'\\')">ลบ</button></td>';
    tb.appendChild(tr);
  });
}
function copy(c){ navigator.clipboard.writeText(c); }
async function reset(c){ if(confirm('รีเซ็ตเครื่องของ '+c+' ? (ให้ย้ายไปเครื่องใหม่ได้ อายุคงเดิม)')){ await api('/api/admin/reset',{code:c}); load(); } }
async function revoke(c,on){ await api('/api/admin/revoke',{code:c,on:!!on}); load(); }
async function del(c){ if(confirm('ลบรหัส '+c+' ถาวร?')){ await api('/api/admin/delete',{code:c}); load(); } }
async function doGen(){
  const dev=(document.getElementById('gDev').value||'').trim().toUpperCase();
  const d = await api('/api/admin/gen',{kind:gKind.value,count:gCount.value,customer:gCust.value,phone:gPhone.value,note:gNote.value,device:dev});
  if(!d.ok){ alert(d.err||'ผิดพลาด'); return; }
  const o=document.getElementById('gOut'); o.style.display='block'; o.textContent=d.codes.join('\\n')+(dev?('\\n🔒 ล็อกกับเครื่อง '+dev):''); load();
}
load();
</script></body></html>`;

// ===================== TIWSHOP License Server (Cloudflare Worker + D1) =====================
// ระบบล็อกคีย์: แอปส่ง {device, code} มาปลดล็อก -> ผูก 1 รหัส = 1 เครื่อง + นับอายุเมื่อเปิดใช้ครั้งแรก
// อายุ: 1d / 3d / 7d / 15d / 30d / 1y / perm (ถาวร)  ·  หน้าแอดมินที่ /admin
// ต้องตั้ง: D1 binding ชื่อ DB, secret ADMIN_PASS, secret SIGN_SECRET

const CODE_CHARS = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; // ตัด 0 O 1 I ออกกันสับสน
const KIND_SEC = { '1d': 86400, '7d': 604800, '15d': 1296000, '30d': 2592000, '90d': 7776000, '180d': 15552000, '1y': 31536000, 'perm': 0 };
const KIND_NAME = { '1d': '1 วัน', '7d': '7 วัน', '15d': '15 วัน', '30d': '30 วัน', '90d': '90 วัน', '180d': '6 เดือน', '1y': '1 ปี', 'perm': 'ถาวร' };

// ราคาแพ็กเกจ (บาท) — แก้ได้ตามต้องการ
const PRICE_THB = { '1d': 35, '7d': 69, '15d': 139, '30d': 259, '90d': 699, '180d': 1299, '1y': 2499, 'perm': 4500 };

const now = () => Math.floor(Date.now() / 1000);
const J = (o, s = 200) => new Response(JSON.stringify(o), { status: s, headers: { 'content-type': 'application/json; charset=utf-8', 'access-control-allow-origin': '*', 'access-control-allow-headers': '*', 'access-control-allow-methods': 'GET,POST,OPTIONS' } });

function rnd(n) { let s = ''; const a = new Uint8Array(n); crypto.getRandomValues(a); for (let i = 0; i < n; i++) s += CODE_CHARS[a[i] % CODE_CHARS.length]; return s; }
function newCode() { return `TIW-${rnd(4)}-${rnd(4)}-${rnd(4)}`; }

// ---------- PromptPay QR (EMVCo) ----------
function ppF(id, v) { return id + String(v.length).padStart(2, '0') + v; }
function crc16(str) { let c = 0xFFFF; for (let i = 0; i < str.length; i++) { c ^= str.charCodeAt(i) << 8; for (let j = 0; j < 8; j++) { c = (c & 0x8000) ? ((c << 1) ^ 0x1021) : (c << 1); c &= 0xFFFF; } } return c.toString(16).toUpperCase().padStart(4, '0'); }
function promptpay(id, amount) {
  id = ('' + id).replace(/[^0-9]/g, '');
  let acc;
  if (id.length >= 13) acc = ppF('00', 'A000000677010111') + ppF('02', id);           // เลขบัตร ปชช./ภาษี
  else { let p = id.replace(/^0/, ''); acc = ppF('00', 'A000000677010111') + ppF('01', '0066' + p); } // เบอร์มือถือ
  let s = ppF('00', '01') + ppF('01', amount ? '12' : '11') + ppF('29', acc) + ppF('53', '764');
  if (amount) s += ppF('54', Number(amount).toFixed(2));
  s += ppF('58', 'TH') + '6304';
  return s + crc16(s);
}

// ---------- session (cookie ลงชื่อด้วย HMAC) ----------
function b64enc(obj) { return btoa(unescape(encodeURIComponent(JSON.stringify(obj)))); }
function b64dec(s) { s = s.replace(/-/g, '+').replace(/_/g, '/'); while (s.length % 4) s += '='; return JSON.parse(decodeURIComponent(escape(atob(s)))); }
async function makeSession(env, email, name) { const p = b64enc({ e: email, n: name, t: now() }); return p + '.' + (await hmac(env.SIGN_SECRET, p)); }
async function readSession(env, req) {
  const c = req.headers.get('cookie') || ''; const m = /tiw_s=([^;]+)/.exec(c); if (!m) return null;
  const parts = decodeURIComponent(m[1]).split('.'); if (parts.length !== 2) return null;
  if ((await hmac(env.SIGN_SECRET, parts[0])) !== parts[1]) return null;
  try { const o = JSON.parse(decodeURIComponent(escape(atob(parts[0].replace(/-/g, '+').replace(/_/g, '/'))))); if (now() - o.t > 86400 * 30) return null; return o; } catch (_) { return null; }
}

// ---------- ออกรหัสสิทธิ์ (ล็อกเครื่องถ้ามี) ----------
async function issueCode(env, kind, device, email) {
  const code = newCode();
  await env.DB.prepare('INSERT INTO licenses (code, kind, customer, phone, note, device, created_at) VALUES (?,?,?,?,?,?,?)')
    .bind(code, kind, email || '', '', 'ขายผ่านเว็บ', device || null, now()).run();
  return code;
}

// ---------- แจ้งเตือนแอดมิน (Telegram / ntfy) ----------
async function notify(env, text) {
  const jobs = [];
  if (env.TELEGRAM_BOT_TOKEN && env.TELEGRAM_CHAT_ID) {
    jobs.push(fetch('https://api.telegram.org/bot' + env.TELEGRAM_BOT_TOKEN + '/sendMessage', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ chat_id: env.TELEGRAM_CHAT_ID, text }) }).catch(() => {}));
  }
  if (env.NTFY_TOPIC) {
    jobs.push(fetch('https://ntfy.sh/' + env.NTFY_TOPIC, { method: 'POST', headers: { 'Title': 'TIWSHOP', 'Tags': 'moneybag' }, body: text }).catch(() => {}));
  }
  if (jobs.length) { try { await Promise.all(jobs); } catch (_) {} }
}

// ---------- ตรวจสลิปอัตโนมัติ (EasySlip) ----------
async function verifySlip(env, fileBlob) {
  if (!env.EASYSLIP_TOKEN) return { ok: false, err: 'no_api' };
  try {
    const fd = new FormData();
    fd.append('file', fileBlob, 'slip.jpg');
    const r = await fetch('https://developer.easyslip.com/api/v1/verify', { method: 'POST', headers: { 'Authorization': 'Bearer ' + env.EASYSLIP_TOKEN }, body: fd });
    const j = await r.json().catch(() => ({}));
    const d = j.data || {};
    if (!d || (j.status && j.status !== 200 && !d.amount)) return { ok: false, err: 'verify_fail', raw: j };
    let amount = null;
    if (d.amount && typeof d.amount === 'object') amount = d.amount.amount; else if (typeof d.amount === 'number') amount = d.amount;
    const ref = d.ref || d.transRef || (d.transaction && d.transaction.ref) || '';
    if (amount == null) return { ok: false, err: 'no_amount', raw: j };
    return { ok: true, amount: Number(amount), ref: '' + ref };
  } catch (e) { return { ok: false, err: 'exception:' + e.message }; }
}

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
  await env.DB.exec("CREATE TABLE IF NOT EXISTS orders (id TEXT PRIMARY KEY, email TEXT, device TEXT, kind TEXT, amount INTEGER, status TEXT DEFAULT 'wait', code TEXT, slip_ref TEXT, created_at INTEGER, paid_at INTEGER)");
}

export default {
  async fetch(req, env) {
    const url = new URL(req.url);
    const p = url.pathname;
    if (req.method === 'OPTIONS') return J({ ok: true });
    try {
      await ensureSchema(env);

      // ================= เว็บลูกค้า (พอร์ทัล) =================
      if (p === '/' || p === '/app' || p === '/app/') return new Response(PORTAL_HTML, { headers: { 'content-type': 'text/html; charset=utf-8' } });
      if (p === '/guide' || p === '/guide/') return new Response(GUIDE_HTML, { headers: { 'content-type': 'text/html; charset=utf-8' } });
      // ดาวน์โหลด APK ล่าสุดตรงๆ (ไม่ต้องเข้า GitHub)
      if (p === '/download' || p === '/app.apk') return Response.redirect('https://github.com/tiwshop12/tiwshop-app/releases/latest/download/TIWSHOP.apk', 302);

      // ---------- Google OAuth ----------
      if (p === '/auth/google') {
        const redir = url.origin + '/auth/callback';
        const u = 'https://accounts.google.com/o/oauth2/v2/auth?client_id=' + encodeURIComponent(env.GOOGLE_CLIENT_ID || '') +
          '&redirect_uri=' + encodeURIComponent(redir) + '&response_type=code&scope=' + encodeURIComponent('openid email profile') + '&prompt=select_account';
        return Response.redirect(u, 302);
      }
      if (p === '/auth/callback') {
        const code = url.searchParams.get('code'); const redir = url.origin + '/auth/callback';
        if (!code) return Response.redirect('/', 302);
        const tok = await fetch('https://oauth2.googleapis.com/token', { method: 'POST', headers: { 'content-type': 'application/x-www-form-urlencoded' }, body: new URLSearchParams({ code, client_id: env.GOOGLE_CLIENT_ID || '', client_secret: env.GOOGLE_CLIENT_SECRET || '', redirect_uri: redir, grant_type: 'authorization_code' }) }).then(r => r.json()).catch(() => ({}));
        if (!tok.id_token) return new Response('เข้าสู่ระบบไม่สำเร็จ (ตรวจการตั้งค่า Google OAuth)', { status: 400 });
        const claim = b64dec(tok.id_token.split('.')[1]);
        const sess = await makeSession(env, claim.email, claim.name || claim.email);
        return new Response('', { status: 302, headers: { 'location': '/', 'set-cookie': 'tiw_s=' + encodeURIComponent(sess) + '; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=' + (86400 * 30) } });
      }
      if (p === '/auth/logout') return new Response('', { status: 302, headers: { 'location': '/', 'set-cookie': 'tiw_s=; Path=/; Max-Age=0' } });
      if (p === '/api/me') {
        const s = await readSession(env, req);
        if (!s) return J({ ok: false, hasGoogle: !!env.GOOGLE_CLIENT_ID });
        const lic = await env.DB.prepare('SELECT code,kind,device,activated_at,expires_at,status FROM licenses WHERE customer=? ORDER BY created_at DESC LIMIT 1').bind(s.e).first();
        let licOut = null;
        if (lic) { const t = now(); const state = lic.status === 'revoked' ? 'revoked' : (!lic.activated_at ? 'unused' : (lic.kind === 'perm' ? 'perm' : (lic.expires_at && t > lic.expires_at ? 'expired' : 'active'))); licOut = { code: lic.code, kind: lic.kind, kindName: KIND_NAME[lic.kind], device: lic.device || '', expiresAt: lic.expires_at || 0, state }; }
        return J({ ok: true, email: s.e, name: s.n, hasGoogle: !!env.GOOGLE_CLIENT_ID, lic: licOut });
      }

      // ---------- ออเดอร์ / ชำระเงิน ----------
      if (p === '/api/order/create' && req.method === 'POST') {
        const sess = await readSession(env, req); if (!sess) return J({ ok: false, err: 'need_login' }, 401);
        const b = await req.json().catch(() => ({}));
        const kind = b.kind; const device = (b.device || '').trim().toUpperCase();
        if (!PRICE_THB[kind]) return J({ ok: false, err: 'แพ็กเกจไม่ถูกต้อง' });
        if (device && !/^TIW-[A-Z0-9]{4}-[A-Z0-9]{4}$/.test(device)) return J({ ok: false, err: 'รหัสเครื่องไม่ถูกต้อง (ตัวอย่าง TIW-XXXX-XXXX)' });
        const satang = PRICE_THB[kind] * 100 + (1 + Math.floor(Math.random() * 98)); // เติมสตางค์กันยอดซ้ำ
        const id = 'OD' + Date.now().toString(36).toUpperCase() + rnd(3);
        await env.DB.prepare('INSERT INTO orders (id, email, device, kind, amount, status, created_at) VALUES (?,?,?,?,?,?,?)')
          .bind(id, sess.e, device || null, kind, satang, 'wait', now()).run();
        const payload = env.PROMPTPAY_ID ? promptpay(env.PROMPTPAY_ID, satang / 100) : '';
        return J({ ok: true, id, amount: satang / 100, kind, kindName: KIND_NAME[kind], payload, hasPP: !!env.PROMPTPAY_ID });
      }
      if (p === '/api/order/status') {
        const id = url.searchParams.get('id'); const row = await env.DB.prepare('SELECT status, code FROM orders WHERE id=?').bind(id).first();
        if (!row) return J({ ok: false, err: 'ไม่พบคำสั่งซื้อ' });
        return J({ ok: true, status: row.status, code: row.code || '' });
      }
      if (p === '/api/order/slip' && req.method === 'POST') {
        const id = url.searchParams.get('id');
        const row = await env.DB.prepare('SELECT * FROM orders WHERE id=?').bind(id).first();
        if (!row) return J({ ok: false, err: 'ไม่พบคำสั่งซื้อ' });
        if (row.status === 'paid') return J({ ok: true, status: 'paid', code: row.code });
        const form = await req.formData().catch(() => null);
        const file = form && form.get('file');
        if (!file) return J({ ok: false, err: 'แนบสลิปก่อน' });
        const v = await verifySlip(env, file);
        if (v.ok && v.amount != null) {
          const expect = row.amount / 100;
          if (Math.abs(v.amount - expect) < 0.005) {
            if (v.ref) { const dup = await env.DB.prepare('SELECT id FROM orders WHERE slip_ref=? AND id<>?').bind(v.ref, id).first(); if (dup) return J({ ok: false, err: 'สลิปนี้ถูกใช้ไปแล้ว' }); }
            const code = await issueCode(env, row.kind, row.device, row.email);
            await env.DB.prepare('UPDATE orders SET status=?, code=?, slip_ref=?, paid_at=? WHERE id=?').bind('paid', code, v.ref || null, now(), id).run();
            await notify(env, '✅ ขายได้! ' + KIND_NAME[row.kind] + ' ฿' + (row.amount / 100).toFixed(2) + '\nอีเมล: ' + (row.email || '-') + '\nเครื่อง: ' + (row.device || '-') + '\nรหัส: ' + code + '\n(ตรวจสลิปอัตโนมัติ)');
            return J({ ok: true, status: 'paid', code });
          }
          await env.DB.prepare('UPDATE orders SET status=? WHERE id=?').bind('review', id).run();
          await notify(env, '🧾 มีสลิปรอตรวจสอบ (ยอดไม่ตรง) ' + KIND_NAME[row.kind] + ' ฿' + (row.amount / 100).toFixed(2) + '\nอีเมล: ' + (row.email || '-') + '\nเปิด /admin → ออเดอร์ เพื่ออนุมัติ');
          return J({ ok: true, status: 'review', err: 'ยอดในสลิปไม่ตรง รอร้านตรวจสอบ' });
        }
        await env.DB.prepare('UPDATE orders SET status=? WHERE id=?').bind('review', id).run();
        await notify(env, '🧾 มีสลิปรอตรวจสอบ ' + KIND_NAME[row.kind] + ' ฿' + (row.amount / 100).toFixed(2) + '\nอีเมล: ' + (row.email || '-') + '\nเครื่อง: ' + (row.device || '-') + '\nเปิด /admin → ออเดอร์ เพื่ออนุมัติ');
        return J({ ok: true, status: 'review' });
      }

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
        // ----- ออเดอร์ขายผ่านเว็บ -----
        if (p === '/api/admin/orders') {
          const { results } = await env.DB.prepare('SELECT * FROM orders ORDER BY created_at DESC LIMIT 300').all();
          const rows = results.map(r => ({ id: r.id, email: r.email || '', device: r.device || '', kind: r.kind, kindName: KIND_NAME[r.kind], amount: (r.amount || 0) / 100, status: r.status, code: r.code || '', createdAt: r.created_at || 0, paidAt: r.paid_at || 0 }));
          const stat = { wait: 0, review: 0, paid: 0, rejected: 0 };
          for (const r of rows) if (stat[r.status] != null) stat[r.status]++;
          return J({ ok: true, stat, rows });
        }
        if (p === '/api/admin/order/approve' && req.method === 'POST') {
          const b = await req.json().catch(() => ({}));
          const row = await env.DB.prepare('SELECT * FROM orders WHERE id=?').bind(b.id).first();
          if (!row) return J({ ok: false, err: 'ไม่พบออเดอร์' });
          if (row.status === 'paid') return J({ ok: true, code: row.code });
          const code = await issueCode(env, row.kind, row.device, row.email);
          await env.DB.prepare('UPDATE orders SET status=?, code=?, paid_at=? WHERE id=?').bind('paid', code, now(), b.id).run();
          return J({ ok: true, code });
        }
        if (p === '/api/admin/order/reject' && req.method === 'POST') {
          const b = await req.json().catch(() => ({}));
          await env.DB.prepare('UPDATE orders SET status=? WHERE id=?').bind('rejected', b.id).run();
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
  <option value="1d">1 วัน</option><option value="7d">7 วัน</option>
  <option value="15d">15 วัน</option><option value="30d" selected>30 วัน</option><option value="90d">90 วัน</option><option value="180d">6 เดือน</option><option value="1y">1 ปี</option><option value="perm">ถาวร</option>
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
    '<button class="ghost" onclick="loadOrders()">🧾 ออเดอร์</button>'+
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
function orderState(s){return{wait:'รอชำระ',review:'รอตรวจสลิป',paid:'จ่ายแล้ว',rejected:'ปฏิเสธ'}[s]||s;}
function orderPill(s){return{wait:'s-unused',review:'s-near',paid:'s-active',rejected:'s-revoked'}[s]||'s-unused';}
function loadOrders(){
 api('/api/admin/orders').then(function(d){
  if(!d.ok){alert(d.err||'โหลดออเดอร์ไม่ได้');return;}
  var h='<div class="bar"><button class="ghost" onclick="load()">‹ กลับหน้ารหัส</button><button class="ghost" onclick="loadOrders()">↻ รีเฟรช</button></div>';
  h+='<div class="stats">';
  var st=[['รอตรวจสลิป',d.stat.review,'amb'],['จ่ายแล้ว',d.stat.paid,'grn'],['รอชำระ',d.stat.wait,'mut'],['ปฏิเสธ',d.stat.rejected,'red']];
  st.forEach(function(s){h+='<div class="stat" style="--c:var(--'+s[2]+')"><div class="n">'+s[1]+'</div><div class="l">'+s[0]+'</div></div>';});
  h+='</div>';
  h+='<div class="panel"><div class="scroll"><table><thead><tr><th>ออเดอร์</th><th>ลูกค้า</th><th>แพ็ก</th><th>ยอด</th><th>เครื่อง</th><th>สถานะ</th><th>รหัส/จัดการ</th></tr></thead><tbody id="otb"></tbody></table></div></div>';
  document.getElementById('app').innerHTML=h;
  var tb=document.getElementById('otb');tb.innerHTML='';
  d.rows.forEach(function(r){
   var tr=document.createElement('tr');
   tr.innerHTML='<td class="code" style="font-size:12px">'+r.id+'</td>'+
    '<td>'+esc(r.email||'—')+'</td>'+
    '<td>'+r.kindName+'</td>'+
    '<td>฿'+r.amount.toFixed(2)+'</td>'+
    '<td class="code" style="font-size:12px">'+(r.device||'—')+'</td>'+
    '<td><span class="pill '+orderPill(r.status)+'">'+orderState(r.status)+'</span></td>'+
    '<td></td>';
   var cell=tr.lastChild;
   if(r.status==='paid'){ var c=document.createElement('span');c.className='code';c.style.fontSize='12px';c.textContent=r.code;cell.appendChild(c); }
   else if(r.status==='review'||r.status==='wait'){
    var ap=document.createElement('button');ap.className='sm a-grn';ap.textContent='อนุมัติ';ap.onclick=function(){approveOrder(r.id);};
    var rj=document.createElement('button');rj.className='sm a-red';rj.textContent='ปฏิเสธ';rj.onclick=function(){rejectOrder(r.id);};
    var box=document.createElement('div');box.className='act';box.appendChild(ap);box.appendChild(rj);cell.appendChild(box);
   } else { cell.textContent='—'; }
   tb.appendChild(tr);
  });
 });
}
function approveOrder(id){ if(!confirm('อนุมัติออเดอร์ '+id+' และออกรหัสให้ลูกค้า?'))return; api('/api/admin/order/approve',{id:id}).then(function(d){ if(!d.ok){alert(d.err||'ไม่สำเร็จ');return;} alert('ออกรหัสแล้ว: '+d.code); loadOrders(); }); }
function rejectOrder(id){ if(!confirm('ปฏิเสธออเดอร์ '+id+' ?'))return; api('/api/admin/order/reject',{id:id}).then(loadOrders); }
load();
</script></body></html>`;

const PORTAL_HTML = `<!DOCTYPE html><html lang="th"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>TIWSHOP SMART GAUGE · บัญชีลูกค้า</title>
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link href="https://fonts.googleapis.com/css2?family=Kanit:wght@300;400;500;600;700&family=JetBrains+Mono:wght@600;700&family=Orbitron:wght@600;700;800;900&display=swap" rel="stylesheet">
<style>
:root{--grn:#3cff8a;--grn2:#17c767;--amb:#ffb020;--red:#ff4d5e;--cy:#35c5ff;--mut:#8aa0b4;--ink:#eef5fb;
 --card:rgba(18,26,36,.7);--line:rgba(255,255,255,.08)}
@property --a{syntax:'<angle>';inherits:false;initial-value:0deg}
*{box-sizing:border-box;font-family:'Kanit',system-ui,sans-serif;margin:0;padding:0}
body{min-height:100vh;color:var(--ink);background:
 radial-gradient(60vw 60vw at 12% -8%,#0f8f5230,transparent 60%),
 radial-gradient(55vw 55vw at 112% 18%,#12567f30,transparent 60%),
 radial-gradient(50vw 50vw at 50% 120%,#5b1b8f22,transparent 60%),#05080c;
 display:flex;justify-content:center}
.app{width:100%;max-width:468px;min-height:100vh;position:relative;overflow:hidden}
.screen{display:none;flex-direction:column;min-height:100vh}
.screen.on{display:flex}
@keyframes spin{to{--a:360deg}}
.titlewrap{position:relative;display:inline-block}
.titlewrap::before{content:'';position:absolute;inset:-6px;border-radius:18px;z-index:0;
 background:conic-gradient(from var(--a),#ff2d2d,#ff9a00,#ffe600,#28ff7a,#00e5ff,#2a6bff,#c400ff,#ff2d7a,#ff2d2d);
 filter:blur(13px);opacity:.55;animation:spin 4.5s linear infinite}
.titlebox{position:relative;z-index:1;border-radius:13px;padding:10px 16px;background:#070b11;overflow:hidden}
.titlebox::before{content:'';position:absolute;inset:0;padding:2px;border-radius:13px;z-index:0;
 background:conic-gradient(from var(--a),#ff2d2d,#ff9a00,#ffe600,#28ff7a,#00e5ff,#2a6bff,#c400ff,#ff2d7a,#ff2d2d);
 -webkit-mask:linear-gradient(#000 0 0) content-box,linear-gradient(#000 0 0);-webkit-mask-composite:xor;
 mask:linear-gradient(#000 0 0) content-box,linear-gradient(#000 0 0);mask-composite:exclude;animation:spin 4.5s linear infinite}
.ttl{position:relative;z-index:1;font-family:'Orbitron',sans-serif;font-weight:800;letter-spacing:1.2px;line-height:1.3;
 text-align:center;font-size:clamp(13px,3.9vw,18px);color:#eaf2f8}
.ttl .app2{background:linear-gradient(90deg,#9effc6,var(--grn));-webkit-background-clip:text;background-clip:text;color:transparent}

#login{align-items:center;justify-content:center;padding:30px 24px;text-align:center}
.lgcard{width:100%;max-width:400px;display:flex;flex-direction:column;align-items:center}
.badge{width:70px;height:70px;border-radius:22px;display:grid;place-items:center;font-size:34px;margin:26px 0 18px;
 background:linear-gradient(145deg,rgba(60,255,138,.18),rgba(60,255,138,.03));border:1px solid rgba(60,255,138,.3);
 box-shadow:0 0 30px rgba(60,255,138,.28),inset 0 0 22px rgba(60,255,138,.1)}
#login h1{font-family:'Orbitron',sans-serif;font-size:21px;color:#fff;margin-top:8px}
#login .sub{color:var(--mut);font-size:13.5px;margin:9px 0 30px;line-height:1.55}
.gbtn{width:100%;display:flex;align-items:center;justify-content:center;gap:12px;background:#fff;color:#1f1f1f;
 border:none;border-radius:14px;padding:15px;font-size:16px;font-weight:600;cursor:pointer;font-family:'Kanit';
 box-shadow:0 10px 30px rgba(0,0,0,.35)}
.gbtn:active{transform:translateY(1px)}
.note{color:#6f8398;font-size:11.5px;margin-top:18px;line-height:1.5}

.top{display:flex;align-items:center;justify-content:space-between;padding:16px 18px 10px;gap:10px}
.user{display:flex;align-items:center;gap:9px;min-width:0}
.ava{width:36px;height:36px;border-radius:50%;background:linear-gradient(135deg,#78ffb3,#17c767);display:grid;place-items:center;
 color:#042;font-weight:700;font-family:'Orbitron';flex:none}
.uinfo{line-height:1.2;min-width:0}.uinfo .n{font-size:13.5px;font-weight:500}.uinfo .e{font-size:11px;color:var(--mut);overflow:hidden;text-overflow:ellipsis;white-space:nowrap;max-width:180px}
.lang{font-size:12px;color:var(--mut);border:1px solid var(--line);border-radius:20px;padding:6px 11px;background:rgba(255,255,255,.03);cursor:pointer;flex:none}
.body{flex:1;padding:6px 16px 96px;overflow:auto}
.sec{display:none}.sec.on{display:block}
.h2{font-size:13px;color:var(--mut);margin:16px 2px 10px}
.card{background:var(--card);backdrop-filter:blur(16px);-webkit-backdrop-filter:blur(16px);border:1px solid var(--line);
 border-radius:18px;padding:16px;box-shadow:0 14px 34px rgba(0,0,0,.35)}
.grid2{display:grid;grid-template-columns:1fr 1fr;gap:12px}
.stat .ic{width:40px;height:40px;border-radius:12px;display:grid;place-items:center;font-size:20px;margin-bottom:10px;
 background:color-mix(in srgb,var(--c) 16%,transparent);border:1px solid color-mix(in srgb,var(--c) 32%,transparent)}
.stat .v{font-family:'Orbitron';font-weight:800;font-size:16px;color:var(--c);text-shadow:0 0 16px color-mix(in srgb,var(--c) 45%,transparent)}
.stat .k{color:var(--mut);font-size:12px;margin-top:3px}
.devbox{display:flex;align-items:center;justify-content:space-between;gap:10px;margin-top:6px}
.devcode{font-family:'JetBrains Mono';font-weight:700;font-size:18px;letter-spacing:1px;color:#d7ffe8;text-shadow:0 0 14px rgba(60,255,138,.3)}
.mini{border:1px solid var(--grn);background:rgba(60,255,138,.08);color:var(--grn);border-radius:11px;padding:9px 14px;font-weight:600;font-size:13px;cursor:pointer;flex:none}
.rowbtn{display:flex;align-items:center;gap:14px;cursor:pointer}
.rowbtn .ic{width:46px;height:46px;border-radius:14px;display:grid;place-items:center;font-size:22px;flex:none;background:rgba(53,197,255,.12);border:1px solid rgba(53,197,255,.28)}
.rowbtn .t{font-weight:600;font-size:15.5px}.rowbtn .d{color:var(--mut);font-size:12px;margin-top:2px}
.rowbtn .go{margin-left:auto;color:var(--mut);font-size:20px}
input{background:rgba(8,13,19,.85);border:1px solid var(--line);color:var(--ink);border-radius:12px;padding:13px;font-size:15px;outline:none;width:100%}
input:focus{border-color:var(--grn);box-shadow:0 0 0 3px rgba(60,255,138,.14)}
.pay{display:flex;align-items:center;gap:13px;border:1.5px solid var(--line);border-radius:15px;padding:14px;margin-bottom:11px;cursor:pointer;background:rgba(255,255,255,.02)}
.pay.sel{border-color:var(--grn);background:rgba(60,255,138,.07);box-shadow:0 0 0 3px rgba(60,255,138,.12)}
.pay .ic{width:44px;height:44px;border-radius:12px;display:grid;place-items:center;font-size:22px;background:rgba(255,255,255,.05);flex:none}
.pay .t{font-weight:600;font-size:15px}.pay .d{color:var(--mut);font-size:12px;margin-top:2px}
.pay .rb{margin-left:auto;width:22px;height:22px;border-radius:50%;border:2px solid var(--line);flex:none}
.pay.sel .rb{border-color:var(--grn);background:var(--grn);box-shadow:inset 0 0 0 4px #070b11}
.pkg{position:relative;margin-bottom:14px;overflow:hidden}
.pkg.hot{border-color:color-mix(in srgb,var(--grn) 45%,var(--line));box-shadow:0 14px 34px rgba(0,0,0,.4),0 0 26px rgba(60,255,138,.12)}
.pkg .tag{position:absolute;top:0;right:0;background:linear-gradient(135deg,#78ffb3,var(--grn2));color:#042;font-size:11px;font-weight:700;padding:5px 13px;border-radius:0 18px 0 14px}
.pkg .top2{display:flex;align-items:center;gap:12px}
.pkg .pic{width:46px;height:46px;border-radius:13px;display:grid;place-items:center;font-size:23px;background:rgba(60,255,138,.1);border:1px solid rgba(60,255,138,.25);flex:none}
.pkg .nm{font-weight:600;font-size:16px}.pkg .dur{color:var(--mut);font-size:12.5px;margin-top:2px}
.pkg .price{font-family:'Orbitron';font-weight:800;font-size:28px;margin:12px 0 2px;color:#fff}
.pkg .buy{width:100%;border:none;border-radius:13px;padding:13px;cursor:pointer;font-family:'Kanit';font-weight:600;font-size:14.5px;
 display:flex;align-items:center;justify-content:center;gap:8px;color:#fff;background:linear-gradient(135deg,#2a9bff,#1b6bd6);box-shadow:0 8px 22px rgba(43,155,255,.3)}
.tabbar{position:sticky;bottom:0;display:flex;background:rgba(8,12,18,.88);backdrop-filter:blur(14px);border-top:1px solid var(--line);padding:9px 8px}
.tabbar button{flex:1;background:none;border:none;color:var(--mut);font-family:'Kanit';font-size:11.5px;cursor:pointer;display:flex;flex-direction:column;align-items:center;gap:3px;padding:5px 0}
.tabbar button .ic{font-size:21px}
.tabbar button.act{color:var(--grn);text-shadow:0 0 12px rgba(60,255,138,.4)}

.ov{position:fixed;inset:0;z-index:50;background:rgba(2,5,8,.74);backdrop-filter:blur(6px);display:none;align-items:flex-end;justify-content:center}
.ov.on{display:flex}
.sheet{width:100%;max-width:468px;background:#0a0f16;border:1px solid var(--line);border-radius:22px 22px 0 0;padding:20px 20px 30px;max-height:92vh;overflow:auto}
.sheet h3{color:var(--grn);font-family:'Orbitron';font-size:17px;margin-bottom:4px}
.sheet .amt{font-family:'Orbitron';font-weight:800;font-size:30px;color:#fff;text-align:center;margin:8px 0}
.qrbox{width:200px;height:200px;margin:6px auto;background:#fff;border-radius:14px;padding:12px;display:grid;place-items:center}
.step{color:var(--mut);font-size:13px;line-height:1.6;margin:12px 0}
.filebtn{display:block;text-align:center;border:1.5px dashed var(--grn);color:var(--grn);border-radius:13px;padding:14px;cursor:pointer;background:rgba(60,255,138,.05);font-weight:600}
.okcode{font-family:'JetBrains Mono';font-weight:700;font-size:24px;letter-spacing:1px;color:var(--grn);text-align:center;margin:10px 0;text-shadow:0 0 18px rgba(60,255,138,.4)}
.cls{width:100%;border:1px solid var(--line);background:rgba(255,255,255,.04);color:var(--ink);border-radius:13px;padding:13px;margin-top:12px;cursor:pointer;font-family:'Kanit';font-size:14px}
.msg{font-size:13.5px;text-align:center;margin-top:10px}
.spin2{width:26px;height:26px;border:3px solid rgba(60,255,138,.25);border-top-color:var(--grn);border-radius:50%;margin:14px auto;animation:rot 1s linear infinite}
@keyframes rot{to{transform:rotate(360deg)}}
.toast{position:fixed;left:50%;bottom:92px;transform:translateX(-50%) translateY(20px);background:linear-gradient(135deg,#78ffb3,#17c767);color:#042;font-weight:600;font-size:14px;padding:12px 22px;border-radius:13px;opacity:0;transition:.3s;z-index:100;box-shadow:0 12px 34px rgba(0,0,0,.45);pointer-events:none;white-space:nowrap}
.toast.show{opacity:1;transform:translateX(-50%) translateY(0)}
</style></head><body>
<div class="app">

<section id="login" class="screen on">
 <div class="lgcard">
  <div class="titlewrap"><div class="titlebox"><div class="ttl">TIWSHOP SMART GAUGE <span class="app2">APP</span></div></div></div>
  <div class="badge">🔧</div>
  <h1>เข้าสู่ระบบ</h1>
  <div class="sub">ล็อกอินด้วยบัญชี Google ของคุณ<br>เพื่อดูสิทธิ์ · ต่ออายุ · ดาวน์โหลดแอป</div>
  <button class="gbtn" onclick="goGoogle()">
   <svg width="22" height="22" viewBox="0 0 48 48"><path fill="#EA4335" d="M24 9.5c3.5 0 6.6 1.2 9 3.6l6.8-6.8C35.6 2.4 30.2 0 24 0 14.6 0 6.4 5.4 2.6 13.3l7.9 6.1C12.3 13.2 17.6 9.5 24 9.5z"/><path fill="#4285F4" d="M46.1 24.5c0-1.6-.1-3.1-.4-4.5H24v9h12.5c-.5 2.9-2.2 5.3-4.7 7l7.3 5.7c4.3-3.9 6.8-9.7 6.8-16.2z"/><path fill="#FBBC05" d="M10.5 28.6c-.5-1.5-.8-3-.8-4.6s.3-3.1.8-4.6l-7.9-6.1C1 16.5 0 20.1 0 24s1 7.5 2.6 10.7l7.9-6.1z"/><path fill="#34A853" d="M24 48c6.2 0 11.5-2 15.3-5.6l-7.3-5.7c-2 1.4-4.7 2.3-8 2.3-6.4 0-11.7-3.7-13.5-8.9l-7.9 6.1C6.4 42.6 14.6 48 24 48z"/></svg>
   เข้าสู่ระบบด้วย Google
  </button>
  <div class="note" id="lgnote">1 รหัส = 1 เครื่อง · ใช้งานได้ทันทีหลังชำระเงิน<br>ติดต่อร้าน: ช่างทิวเมืองเลย 081-012-4526</div>
 </div>
</section>

<section id="shell" class="screen">
 <div class="top">
  <div class="user"><div class="ava" id="ava">T</div><div class="uinfo"><div class="n" id="uname">ลูกค้า</div><div class="e" id="uemail"></div></div></div>
  <div class="lang" onclick="logout()">ออกจากระบบ</div>
 </div>
 <div class="body">
  <div id="home" class="sec on">
   <div class="h2">ข้อมูลบัญชีและวันใช้งาน</div>
   <div class="grid2">
    <div class="card stat" id="st-status" style="--c:var(--amb)"><div class="ic">📦</div><div class="v" id="v-status">ยังไม่มีสิทธิ์</div><div class="k">สถานะสิทธิ์</div></div>
    <div class="card stat" id="st-exp" style="--c:var(--cy)"><div class="ic">⏱️</div><div class="v" id="v-exp">—</div><div class="k">วันหมดอายุ</div></div>
   </div>
   <div style="height:12px"></div>
   <div class="card stat" id="st-dev" style="--c:var(--grn);display:none"><div class="ic">🔑</div><div class="k" style="margin:0 0 4px">รหัสเครื่องที่ผูกสิทธิ์</div>
    <div class="devbox"><div class="devcode" id="v-dev">—</div></div></div>
   <div class="card" id="st-code" style="--c:var(--grn);margin-top:12px;display:none"><div class="k" style="color:var(--mut);font-size:12px;margin-bottom:4px">รหัสปลดล็อก (กรอกในแอป)</div>
    <div class="devbox"><div class="devcode" id="v-code">—</div><div class="mini" onclick="copyCode()">คัดลอก</div></div></div>

   <div class="h2">บริการ</div>
   <div class="card" style="margin-bottom:12px"><div class="rowbtn" onclick="go('pkg')"><div class="ic" style="background:rgba(60,255,138,.12);border-color:rgba(60,255,138,.28)">⚡</div><div><div class="t">ต่ออายุ / ซื้อแพ็กเกจ</div><div class="d">เปิดสิทธิ์ · จ่ายด้วย QR พร้อมเพย์</div></div><div class="go">›</div></div></div>
   <div class="card" style="margin-bottom:12px"><div class="rowbtn" onclick="dl()"><div class="ic">⬇️</div><div><div class="t">ดาวน์โหลดแอป (Android)</div><div class="d">เวอร์ชันล่าสุด · กดโหลดได้เลย</div></div><div class="go">›</div></div></div>
   <div class="card" style="margin-bottom:12px"><div class="rowbtn" onclick="dlIos()"><div class="ic" style="background:rgba(255,255,255,.08);border-color:rgba(255,255,255,.2)">🍎</div><div><div class="t">สำหรับ iOS</div><div class="d">กดเพื่อคัดลอกลิงก์ติดตั้ง</div></div><div class="go">›</div></div></div>
   <div class="card"><div class="rowbtn" onclick="location.href='/guide'"><div class="ic" style="background:rgba(255,176,32,.12);border-color:rgba(255,176,32,.28)">📖</div><div><div class="t">คู่มือการใช้งาน</div><div class="d">จูน · เขียนกล่อง · ต่อสาย · DYNO</div></div><div class="go">›</div></div></div>
  </div>

  <div id="pkg" class="sec">
   <div class="h2">รหัสเครื่องของคุณ (จากแอป)</div>
   <input id="devInput" placeholder="TIW-XXXX-XXXX" style="font-family:'JetBrains Mono';letter-spacing:1px;text-transform:uppercase">
   <div style="color:var(--mut);font-size:11.5px;margin:7px 2px 0">เปิดแอป → หน้าปลดล็อก → คัดลอกรหัสเครื่องมาวาง · สิทธิ์จะถูกล็อกกับเครื่องนี้</div>
   <div class="h2">วิธีชำระเงิน</div>
   <div class="pay sel" id="pm-qr" onclick="selPay('qr')"><div class="ic">▦</div><div><div class="t">PromptPay QR</div><div class="d">สแกนผ่านแอปธนาคารไทย</div></div><div class="rb"></div></div>
   <div class="pay" id="pm-card" onclick="selPay('card')"><div class="ic">💳</div><div><div class="t">Visa / Mastercard</div><div class="d">เร็วๆ นี้</div></div><div class="rb"></div></div>
   <div class="h2">เลือกแพ็กเกจ</div>
   <div id="pkglist"></div>
  </div>
 </div>
 <div class="tabbar">
  <button id="t-home" class="act" onclick="go('home')"><span class="ic">🏠</span>หน้าแรก</button>
  <button id="t-pkg" onclick="go('pkg')"><span class="ic">⚡</span>แพ็กเกจ</button>
  <button onclick="dl()"><span class="ic">⬇️</span>โหลดแอป</button>
  <button onclick="logout()"><span class="ic">👤</span>ออกระบบ</button>
 </div>
</section>

<div class="ov" id="ov"><div class="sheet" id="sheet"></div></div>
<div class="toast" id="toast"></div>

</div>
<script src="https://cdnjs.cloudflare.com/ajax/libs/qrcodejs/1.0.0/qrcode.min.js"></script>
<script>
var ME=null, ORDER=null, POLL=null, PAY='qr';
var PKGS=[
 {k:'1d',ic:'⏱️',nm:'แพ็กทดลองใช้',dur:'ใช้งาน 1 วัน',hot:false},
 {k:'7d',ic:'🔔',nm:'แพ็กเกจ 7 วัน',dur:'ใช้งาน 7 วัน',hot:false},
 {k:'15d',ic:'👛',nm:'แพ็กเกจ 15 วัน',dur:'ใช้งาน 15 วัน',hot:false},
 {k:'30d',ic:'🗓️',nm:'แพ็กเกจ 30 วัน',dur:'ใช้งาน 30 วัน',hot:false},
 {k:'90d',ic:'📅',nm:'แพ็กเกจ 90 วัน',dur:'ใช้งาน 90 วัน',hot:true},
 {k:'180d',ic:'📆',nm:'แพ็กเกจ 6 เดือน',dur:'ใช้งาน 180 วัน',hot:false},
 {k:'1y',ic:'⭐',nm:'แพ็กเกจ 1 ปี',dur:'ใช้งาน 365 วัน',hot:false},
 {k:'perm',ic:'♾️',nm:'แพ็กเกจถาวร',dur:'ใช้งานตลอดชีพ',hot:false}
];
var PRICE={'1d':35,'7d':69,'15d':139,'30d':259,'90d':699,'180d':1299,'1y':2499,'perm':4500};
function el(id){return document.getElementById(id);}
function show(id){var a=document.querySelectorAll('.screen');for(var i=0;i<a.length;i++)a[i].classList.remove('on');el(id).classList.add('on');window.scrollTo(0,0);}
function go(tab){var a=document.querySelectorAll('.sec');for(var i=0;i<a.length;i++)a[i].classList.remove('on');el(tab).classList.add('on');el('t-home').classList.toggle('act',tab==='home');el('t-pkg').classList.toggle('act',tab==='pkg');document.querySelector('.body').scrollTop=0;}
function goGoogle(){ if(ME&&ME.hasGoogle===false){ el('lgnote').innerHTML='ยังไม่ได้ตั้งค่า Google OAuth ที่เซิร์ฟเวอร์<br>ติดต่อร้าน: ช่างทิวเมืองเลย 081-012-4526'; return;} location.href='/auth/google'; }
function logout(){ location.href='/auth/logout'; }
function dl(){ location.href='/download'; }
function showToast(msg){var t=document.getElementById('toast');if(!t)return;t.textContent=msg;t.classList.add('show');setTimeout(function(){t.classList.remove('show');},2200);}
var WEBAPP='https://tiwshop12.github.io/tiwshop-app/';
var BLUEFY='https://apps.apple.com/th/app/bluefy/id1492822055';
function copyWebLink(){var done=function(){showToast('✓ คัดลอกลิงก์สำเร็จ');};if(navigator.clipboard&&navigator.clipboard.writeText){navigator.clipboard.writeText(WEBAPP).then(done).catch(done);}else{done();}}
function openBluefy(){location.href=BLUEFY;}
function dlIos(){
 var h='<h3>ใช้งานบน iOS</h3>';
 h+='<div class="step" style="color:#cfeeff;background:rgba(53,197,255,.08);border-color:rgba(53,197,255,.25)">iPhone/iPad เชื่อมบลูทูธผ่าน Safari ปกติไม่ได้ ต้องเปิดเว็บแอป TIWSHOP ผ่านแอป <b style="color:#fff">Bluefy</b> (ฟรี) ซึ่งรองรับบลูทูธบนเว็บ</div>';
 h+='<div style="font-size:14.5px;line-height:2;margin:14px 2px">'
  +'<b style="color:var(--grn)">1.</b> ติดตั้งแอป <b>Bluefy – Web BLE Browser</b> จาก App Store<br>'
  +'<b style="color:var(--grn)">2.</b> กดปุ่ม <b>คัดลอกลิงก์เว็บแอป</b> ด้านล่าง<br>'
  +'<b style="color:var(--grn)">3.</b> เปิดแอป <b>Bluefy</b> → แตะช่องพิมพ์ URL ด้านบน → <b>วางลิงก์</b> → กด Go/ไป<br>'
  +'<b style="color:var(--grn)">4.</b> ใช้งานได้เลย — ปลดล็อก · ดูค่าสด · เชื่อมเกจบลูทูธ · จูน</div>';
 h+='<div class="step" style="font-family:ui-monospace,monospace;color:#d7ffe8;text-align:center">tiwshop12.github.io/tiwshop-app</div>';
 h+='<button class="filebtn" onclick="copyWebLink()">📋 คัดลอกลิงก์เว็บแอป</button>';
 h+='<button class="cls" style="border-color:var(--cy);color:var(--cy);margin-top:10px" onclick="openBluefy()"> ไปหน้า App Store (Bluefy)</button>';
 h+='<button class="cls" onclick="closePay()">ปิด</button>';
 el('sheet').innerHTML=h; el('ov').classList.add('on');
}
function fmtDate(e){if(!e)return'—';var d=new Date(e*1000);return d.toLocaleDateString('th-TH',{day:'2-digit',month:'short',year:'numeric'});}
function selPay(m){PAY=m;el('pm-qr').classList.toggle('sel',m==='qr');el('pm-card').classList.toggle('sel',m==='card');}

function renderPkgs(){
 var h='';
 for(var i=0;i<PKGS.length;i++){var p=PKGS[i];
  h+='<div class="card pkg'+(p.hot?' hot':'')+'">'+(p.hot?'<div class="tag">คุ้มสุด</div>':'')+
   '<div class="top2"><div class="pic">'+p.ic+'</div><div><div class="nm">'+p.nm+'</div><div class="dur">'+p.dur+'</div></div></div>'+
   '<div class="price">฿'+PRICE[p.k].toLocaleString()+'</div>'+
   '<button class="buy" onclick="buy(&quot;'+p.k+'&quot;)">▦ จ่ายด้วย QR PromptPay</button></div>';
 }
 el('pkglist').innerHTML=h;
}

function loadMe(){
 fetch('/api/me').then(function(r){return r.json();}).then(function(d){
  ME=d;
  if(!d.ok){ show('login'); if(d.hasGoogle===false) el('lgnote').innerHTML='ผู้ดูแลยังไม่ได้ตั้งค่า Google OAuth<br>ติดต่อร้าน: ช่างทิวเมืองเลย 081-012-4526'; return; }
  show('shell');
  el('uname').textContent=d.name||'ลูกค้า';
  el('uemail').textContent=d.email||'';
  el('ava').textContent=((d.name||d.email||'T').trim().charAt(0)||'T').toUpperCase();
  var L=d.lic;
  if(L){
   var map={active:['ใช้งานอยู่','--grn'],perm:['ถาวร','--cy'],unused:['ยังไม่เปิดใช้','--mut'],expired:['หมดอายุแล้ว','--red'],revoked:['ถูกระงับ','--red']};
   var s=map[L.state]||['-','--amb'];
   el('st-status').style.setProperty('--c','var('+s[1]+')');
   el('v-status').textContent=s[0];
   el('v-exp').textContent=L.kind==='perm'?'ไม่หมดอายุ':(L.state==='unused'?'เริ่มเมื่อเปิดใช้':fmtDate(L.expiresAt));
   if(L.device){el('st-dev').style.display='';el('v-dev').textContent=L.device;el('devInput').value=L.device;}
   if(L.code){el('st-code').style.display='';el('v-code').textContent=L.code;}
  }
  var sd=localStorage.getItem('tiw_dev'); if(sd&&!el('devInput').value) el('devInput').value=sd;
 }).catch(function(){ show('login'); });
}
function copyCode(){var c=el('v-code').textContent;navigator.clipboard&&navigator.clipboard.writeText(c);}

function buy(kind){
 if(PAY==='card'){ alert('ช่องทางบัตรเครดิตเปิดเร็วๆ นี้ ใช้ PromptPay QR ไปก่อนนะครับ'); return; }
 var dev=(el('devInput').value||'').trim().toUpperCase();
 if(dev) localStorage.setItem('tiw_dev',dev);
 fetch('/api/order/create',{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify({kind:kind,device:dev})})
 .then(function(r){return r.json();}).then(function(d){
  if(!d.ok){ alert(d.err||'สร้างออเดอร์ไม่สำเร็จ'); return; }
  ORDER=d; openPay(d);
 });
}
function openPay(d){
 var h='<h3>จ่ายด้วย QR PromptPay</h3>';
 h+='<div style="color:var(--mut);font-size:13px">'+d.kindName+' · ออเดอร์ '+d.id+'</div>';
 h+='<div class="amt">฿'+Number(d.amount).toFixed(2)+'</div>';
 if(d.payload){ h+='<div class="qrbox" id="qrbox"></div>'; }
 else { h+='<div class="step" style="color:var(--amb);text-align:center">ร้านยังไม่ได้ตั้งค่า PromptPay — โอนตามยอดนี้แล้วแนบสลิปได้เลย</div>'; }
 h+='<div class="step">1. สแกน/โอนตาม<b> ยอดเป๊ะ ฿'+Number(d.amount).toFixed(2)+'</b> (เลขสตางค์ไว้ยืนยันอัตโนมัติ)<br>2. แนบสลิป ระบบตรวจและเปิดสิทธิ์ให้ทันที</div>';
 h+='<label class="filebtn" id="flab">📎 แนบสลิปการโอน<input type="file" id="slip" accept="image/*" style="display:none"></label>';
 h+='<div class="msg" id="paymsg"></div>';
 h+='<button class="cls" onclick="closePay()">ปิด</button>';
 el('sheet').innerHTML=h; el('ov').classList.add('on');
 if(d.payload){ new QRCode(el('qrbox'),{text:d.payload,width:180,height:180,correctLevel:QRCode.CorrectLevel.M}); }
 el('slip').addEventListener('change',uploadSlip);
 startPoll();
}
function closePay(){ el('ov').classList.remove('on'); stopPoll(); }
function startPoll(){ stopPoll(); POLL=setInterval(checkStatus,4000); }
function stopPoll(){ if(POLL){clearInterval(POLL);POLL=null;} }
function checkStatus(){
 if(!ORDER)return;
 fetch('/api/order/status?id='+encodeURIComponent(ORDER.id)).then(function(r){return r.json();}).then(function(d){
  if(d.ok&&d.status==='paid'&&d.code){ paidDone(d.code); }
 });
}
function uploadSlip(e){
 var f=e.target.files&&e.target.files[0]; if(!f)return;
 el('paymsg').innerHTML='<div class="spin2"></div><div style="color:var(--mut)">กำลังตรวจสลิป...</div>';
 var fd=new FormData(); fd.append('file',f);
 fetch('/api/order/slip?id='+encodeURIComponent(ORDER.id),{method:'POST',body:fd})
 .then(function(r){return r.json();}).then(function(d){
  if(d.ok&&d.status==='paid'&&d.code){ paidDone(d.code); return; }
  if(d.ok&&d.status==='review'){ el('paymsg').innerHTML='<div style="color:var(--amb)">ได้รับสลิปแล้ว กำลังรอร้านตรวจสอบ<br>เปิดสิทธิ์ให้เร็วที่สุด (ค้างหน้านี้ไว้ได้)</div>'; return; }
  el('paymsg').innerHTML='<div style="color:var(--red)">'+(d.err||'ตรวจสลิปไม่สำเร็จ ลองใหม่')+'</div>';
 }).catch(function(){ el('paymsg').innerHTML='<div style="color:var(--red)">เชื่อมต่อไม่ได้ ลองใหม่</div>'; });
}
function paidDone(code){
 stopPoll();
 var h='<h3 style="color:var(--grn)">✓ ชำระเงินสำเร็จ</h3>';
 h+='<div class="step" style="text-align:center">รหัสปลดล็อกของคุณ (กรอกในแอป)</div>';
 h+='<div class="okcode">'+code+'</div>';
 h+='<div class="step" style="text-align:center;color:var(--mut)">เปิดแอป → หน้าปลดล็อก → วางรหัสนี้ → ปลดล็อก<br>สิทธิ์ล็อกกับเครื่องของคุณแล้ว</div>';
 h+='<button class="cls" style="border-color:var(--grn);color:var(--grn)" onclick="copyThis(&quot;'+code+'&quot;)">คัดลอกรหัส</button>';
 h+='<button class="cls" onclick="closePay();loadMe()">เสร็จสิ้น</button>';
 el('sheet').innerHTML=h;
}
function copyThis(c){navigator.clipboard&&navigator.clipboard.writeText(c);}
renderPkgs(); loadMe();
</script>
</body></html>`;

const GUIDE_HTML = `<!DOCTYPE html><html lang="th"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>TIWSHOP · คู่มือการใช้งาน</title>
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link href="https://fonts.googleapis.com/css2?family=Kanit:wght@300;400;500;600;700&family=Orbitron:wght@700;800&display=swap" rel="stylesheet">
<style>
:root{--grn:#3cff8a;--grn2:#17c767;--amb:#ffb020;--red:#ff4d5e;--cy:#35c5ff;--mut:#8aa0b4;--ink:#eef5fb;--card:rgba(18,26,36,.7);--line:rgba(255,255,255,.08)}
*{box-sizing:border-box;font-family:'Kanit',system-ui,sans-serif;margin:0;padding:0}
body{min-height:100vh;color:var(--ink);background:radial-gradient(60vw 60vw at 12% -8%,#0f8f5230,transparent 60%),radial-gradient(55vw 55vw at 112% 18%,#12567f30,transparent 60%),#05080c}
.wrap{max-width:720px;margin:0 auto;padding:18px 16px 60px}
.bar{display:flex;align-items:center;gap:12px;margin-bottom:16px}
.back{border:1px solid var(--line);background:rgba(255,255,255,.04);color:var(--ink);border-radius:11px;padding:9px 14px;font-size:14px;cursor:pointer;font-family:'Kanit'}
.h1{font-family:'Orbitron',sans-serif;font-weight:800;font-size:19px;color:#fff;letter-spacing:.5px}
.intro{color:var(--mut);font-size:13.5px;line-height:1.6;background:var(--card);border:1px solid var(--line);border-radius:14px;padding:14px;margin-bottom:16px}
.acc{background:var(--card);border:1px solid var(--line);border-radius:14px;margin-bottom:11px;overflow:hidden}
.acc-h{width:100%;text-align:left;background:none;border:none;color:var(--ink);font-family:'Kanit';font-size:16px;font-weight:600;padding:16px;cursor:pointer;display:flex;align-items:center;gap:11px}
.acc-h .ic{font-size:22px;flex:none}
.acc-h .ar{margin-left:auto;color:var(--mut);transition:.2s;font-size:14px}
.acc.open .acc-h .ar{transform:rotate(90deg);color:var(--grn)}
.acc-b{display:none;padding:0 16px 18px;color:#cdd9e5;font-size:14.5px;line-height:1.75}
.acc.open .acc-b{display:block}
.acc-b ol,.acc-b ul{margin:6px 0 6px 2px;padding-left:20px}
.acc-b li{margin-bottom:8px}
.acc-b b{color:#fff}
.acc-b .grn{color:var(--grn);font-weight:600}
.step{background:rgba(60,255,138,.06);border:1px solid rgba(60,255,138,.18);border-radius:11px;padding:11px 13px;margin:10px 0}
.warn{background:rgba(255,77,94,.08);border:1px solid rgba(255,77,94,.28);border-radius:11px;padding:11px 13px;margin:10px 0;color:#ffd0d4}
.warn b{color:#ff8a92}
.tip{background:rgba(53,197,255,.08);border:1px solid rgba(53,197,255,.25);border-radius:11px;padding:11px 13px;margin:10px 0;color:#cfeeff}
.foot{text-align:center;color:var(--mut);font-size:12.5px;margin-top:22px;line-height:1.6}
.code{font-family:ui-monospace,monospace;color:#d7ffe8;background:rgba(255,255,255,.06);padding:1px 7px;border-radius:6px}
</style></head><body>
<div class="wrap">
 <div class="bar"><button class="back" onclick="location.href='/'">‹ กลับ</button><div class="h1">คู่มือการใช้งาน</div></div>
 <div class="intro">คู่มือ TIWSHOP SMART GAUGE แบบละเอียด — แตะหัวข้อเพื่อเปิดอ่าน · แนะนำอ่านตามลำดับถ้าเพิ่งเริ่มใช้ครั้งแรก</div>

 <div class="acc"><button class="acc-h" onclick="tg(this)"><span class="ic">🔑</span>1. ปลดล็อกแอป (ครั้งแรก)<span class="ar">›</span></button><div class="acc-b">
  <p>แอปต้องปลดล็อกด้วยรหัสก่อนถึงใช้งานได้ · 1 รหัส = 1 เครื่อง</p>
  <ol>
   <li>เปิดแอป จะเจอหน้า <b>"ยังไม่ได้ปลดล็อก"</b> → เห็น <span class="grn">รหัสเครื่อง</span> (เช่น <span class="code">TIW-XXXX-XXXX</span>)</li>
   <li>กด <b>คัดลอก</b> รหัสเครื่อง แล้วส่งให้ร้าน (หรือซื้อผ่านเว็บด้วยตัวเอง — ดูหัวข้อ 7)</li>
   <li>รับ <span class="grn">รหัสปลดล็อก</span> มา (เช่น <span class="code">TIW-XXXX-XXXX-XXXX</span>)</li>
   <li>วางรหัสในช่อง "รหัสปลดล็อก" → กด <b>ปลดล็อก</b></li>
  </ol>
  <div class="step">✅ ปลดล็อกสำเร็จครั้งเดียว ใช้งานได้จนหมดอายุ · <b>ออฟไลน์ก็ใช้ได้</b> ไม่ต้องต่อเน็ตตลอด</div>
  <div class="tip">เปลี่ยนมือถือใหม่? แจ้งร้าน "รีเซ็ตเครื่อง" ให้ แล้วกรอกรหัสเดิมในเครื่องใหม่ได้ (อายุนับต่อจากเดิม)</div>
 </div></div>

 <div class="acc"><button class="acc-h" onclick="tg(this)"><span class="ic">📶</span>2. เชื่อมต่อเกจ (บลูทูธ) ดูค่าสด<span class="ar">›</span></button><div class="acc-b">
  <ol>
   <li>เปิด <b>บลูทูธ</b> ที่มือถือ และเปิดกุญแจรถ (ให้เกจมีไฟ)</li>
   <li>ในแอปกด <b>เชื่อมต่อ / Connect</b> → เลือกอุปกรณ์เกจ TIWSHOP</li>
   <li>เมื่อเชื่อมต่อแล้ว จะเห็นค่าสดแบบเรียลไทม์: <span class="grn">RPM · AFR · อุณหภูมิน้ำ (W.TEMP) · แรงดันไฟ · TPS</span> ฯลฯ</li>
  </ol>
  <div class="tip">ถ้าค่าบางตัวไม่ขึ้น (เช่น อุณหภูมิน้ำ) ให้เช็กว่าเลือก "ยี่ห้อกล่อง" ถูกไหม (Keihin / Shindengen) เพราะแต่ละยี่ห้ออ่านค่าคนละตำแหน่ง</div>
  <div class="warn">ต่อบลูทูธไม่ติด? → ปิด-เปิดบลูทูธ, ปิด-เปิดกุญแจรถ, ปิดแอปแล้วเปิดใหม่ · ให้แน่ใจว่าอนุญาตสิทธิ์ Location/Bluetooth ให้แอปแล้ว</div>
 </div></div>

 <div class="acc"><button class="acc-h" onclick="tg(this)"><span class="ic">🔌</span>3. จูนผ่านสาย (USB)<span class="ar">›</span></button><div class="acc-b">
  <ol>
   <li>ต่อสาย USB จากมือถือเข้ากล่อง ECU (ผ่านสายจูนที่รองรับ)</li>
   <li>เปิดแอป → เมนู <b>จูนผ่านสาย</b> → กดเชื่อมต่อ → แอปอนุญาตการเข้าถึงอุปกรณ์ USB ให้กด <b>OK</b></li>
   <li>เมื่อเชื่อมแล้วจะอ่านค่าสดได้เหมือนเกจ (RPM, AFR, อุณหภูมิน้ำ, ค่าต่างๆ ครบ)</li>
   <li>ปรับค่าตามต้องการแล้วบันทึก/เขียนลงกล่อง (ดูหัวข้อ 4)</li>
  </ol>
  <div class="tip">กุญแจ ON แต่เครื่องไม่ติดก็ต่อสายอ่าน/เขียนได้ · ระหว่างทำงานดูสถานะการเชื่อมต่อที่มุมจอ</div>
 </div></div>

 <div class="acc"><button class="acc-h" onclick="tg(this)"><span class="ic">💾</span>4. เขียนกล่อง (FLASH ECU)<span class="ar">›</span></button><div class="acc-b">
  <ol>
   <li>เข้าเมนู <b>เขียนกล่อง / FLASH ECU</b></li>
   <li>เลือกไฟล์จูนที่จะอัด (เก็บได้หลายเบอร์ 5–10 ไฟล์ เลือกเบอร์ที่ต้องการ)</li>
   <li>ตรวจ <b>ยี่ห้อกล่อง</b> ให้ตรง (Keihin / Shindengen)</li>
   <li>กด <b>เขียนลงกล่อง</b> → รอจนเสร็จ (มีแถบความคืบหน้า + แสดงแรงดันไฟ)</li>
  </ol>
  <div class="warn">⚠️ <b>ระหว่างเขียนกล่อง ห้ามดับกุญแจ / ถอดสาย / ปิดแอปเด็ดขาด</b> — ไฟตกหรือหลุดกลางคันกล่องอาจเสีย · ให้แบตรถ/แบตมือถือเต็มพอ และจอดนิ่งๆ</div>
  <div class="tip">อยากส่งไฟล์เก็บไว้ในเกจโดยยังไม่อัดลงกล่อง → ใช้ปุ่ม <b>ส่งเข้าเกจ</b> (ไม่ใช่เขียนกล่อง) ไว้อัดทีหลังผ่านเกจได้</div>
 </div></div>

 <div class="acc"><button class="acc-h" onclick="tg(this)"><span class="ic">📊</span>5. DYNO (วัดแรงม้า)<span class="ar">›</span></button><div class="acc-b">
  <p>วัดค่าแบบไดโน่ บอก RPM · HP · แรงบิด (Torque) · AFR</p>
  <ol>
   <li>ตั้งค่ารถก่อน (เมนู Vehicle Profile): <b>น้ำหนักรถ + คนขับ</b> และค่า Calibration ให้ค่าแม่นขึ้น</li>
   <li>เปิดหน้า DYNO → โหมด <b>AUTO</b> จะเริ่มจับเองเมื่อเปิดคันเร่ง (ดูกราฟวิ่งสด)</li>
   <li>ลากรอบจนสุดในเกียร์ที่ต้องการ แล้วผ่อนคันเร่ง → ระบบหยุดบันทึกอัตโนมัติ</li>
   <li>ดูผลกราฟ HP/Torque/AFR · แตะที่ชื่อค่าเพื่อเปิด/ปิดเส้นที่อยากดู · เทียบหลายรอบได้ (COMPARE)</li>
  </ol>
  <div class="warn">⚠️ วัด DYNO บนถนนจริงให้ทำในที่ปลอดภัย เส้นตรงโล่ง ไม่มีรถสวน · เพื่อความแม่นยำควรมี GPS สัญญาณดี</div>
  <div class="tip">อยากได้ไฟล์ข้อมูลดิบไปวิเคราะห์ → ใช้ปุ่ม Export CSV (DATA LOGGER บันทึก RPM/TPS/MAP/INJ/IGN/ECT/HP/Nm)</div>
 </div></div>

 <div class="acc"><button class="acc-h" onclick="tg(this)"><span class="ic">📁</span>6. คลังจูน (ไฟล์สำเร็จรูป)<span class="ar">›</span></button><div class="acc-b">
  <ol>
   <li>เข้าเมนู <b>คลังจูน</b> → เลือกรุ่นรถ/เบอร์กล่องที่ตรงกับรถคุณ</li>
   <li>เลือกไฟล์จูน → ส่งเข้าเกจ หรือเขียนลงกล่องได้เลย</li>
  </ol>
  <div class="warn">เลือกไฟล์ให้ <b>ตรงรุ่น/ตรงเบอร์กล่อง</b> เสมอ — อัดผิดเบอร์รถอาจวิ่งผิดปกติ ถ้าไม่แน่ใจถามร้านก่อน</div>
 </div></div>

 <div class="acc"><button class="acc-h" onclick="tg(this)"><span class="ic">⚡</span>7. ซื้อ / ต่ออายุแพ็กเกจ<span class="ar">›</span></button><div class="acc-b">
  <ol>
   <li>เข้าเว็บนี้ → <b>เข้าสู่ระบบด้วย Google</b></li>
   <li>แท็บ <b>แพ็กเกจ</b> → วางรหัสเครื่อง (จากแอป) → เลือกแพ็ก → กดจ่าย</li>
   <li>สแกน <span class="grn">QR พร้อมเพย์</span> จ่ายตาม <b>ยอดเป๊ะ</b> (เลขสตางค์ไว้ยืนยัน อย่าปัดเศษ)</li>
   <li>กด <b>แนบสลิป</b> → ระบบตรวจและเปิดสิทธิ์ให้ → ได้ <span class="grn">รหัสปลดล็อก</span> มาวางในแอป</li>
  </ol>
  <div class="tip">แพ็ก: 1 วัน(ทดลอง) ฿35 · 7 วัน ฿69 · 15 วัน ฿139 · 30 วัน ฿259 · 90 วัน ฿699 · 6 เดือน ฿1,299 · 1 ปี ฿2,499 · ถาวร ฿4,500 — ยิ่งนานยิ่งคุ้ม</div>
 </div></div>

 <div class="acc"><button class="acc-h" onclick="tg(this)"><span class="ic">🛠️</span>8. ปัญหาที่พบบ่อย (FAQ)<span class="ar">›</span></button><div class="acc-b">
  <ul>
   <li><b>ติดตั้งแอปแล้วเตือน Play Protect</b> → กด "ติดตั้งต่อไป / ยืนยัน" ได้เลย เป็นเพราะแอปโหลดนอกสโตร์ ไม่อันตราย</li>
   <li><b>ปลดล็อกขึ้น "เชื่อมต่อเซิร์ฟเวอร์ไม่ได้"</b> → เช็กเน็ตมือถือ และใช้แอปเวอร์ชันล่าสุด (โหลดจากเว็บนี้)</li>
   <li><b>"รหัสนี้ล็อกกับอีกเครื่องแล้ว"</b> → รหัสผูกเครื่องอื่นไปแล้ว ให้แจ้งร้านรีเซ็ตเครื่อง</li>
   <li><b>บลูทูธ/สายต่อไม่ติด</b> → ปิด-เปิดกุญแจ, ปิด-เปิดบลูทูธ, อนุญาตสิทธิ์ให้แอป, ลองปิดแอปเปิดใหม่</li>
   <li><b>ค่าอุณหภูมิน้ำ/AFR ไม่ขึ้น</b> → เลือกยี่ห้อกล่องให้ถูก (Keihin/Shindengen)</li>
   <li><b>กราฟ DYNO เพี้ยน</b> → ตั้งน้ำหนักรถ/คนขับให้ถูก, GPS ต้องสัญญาณดี, วิ่งทางตรงราบ</li>
  </ul>
  <div class="step">ติดปัญหาอื่นๆ ติดต่อร้านได้เลย: <b>ช่างทิวเมืองเลย โทร 081-012-4526</b></div>
 </div></div>

 <div class="foot">TIWSHOP SMART GAUGE · ช่างทิวเมืองเลย<br>คู่มือนี้อัปเดตตามฟีเจอร์ล่าสุดของแอป</div>
</div>
<script>
function tg(btn){var a=btn.parentNode;a.classList.toggle('open');}
</script>
</body></html>`;

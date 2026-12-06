part of 'main.dart';

// ===================== ระบบล็อกคีย์ (License) =====================
// ตั้งค่า URL เซิร์ฟเวอร์หลัง deploy เสร็จ (เว้นว่าง = ไม่ล็อก ใช้ได้ปกติ)
const String kLicenseApi = 'https://tiwshop-license.tiwpb5.workers.dev';

const String _licChars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

class License {
  static String? _device;
  static Future<String> deviceCode() async {
    if (_device != null) return _device!;
    final p = await SharedPreferences.getInstance();
    var d = p.getString('tiw_dev');
    if (d == null || d.isEmpty) {
      final r = math.Random.secure();
      String g() => List.generate(4, (_) => _licChars[r.nextInt(_licChars.length)]).join();
      d = 'TIW-${g()}-${g()}';
      await p.setString('tiw_dev', d);
    }
    _device = d;
    return d;
  }

  // ต้องเช็คออนไลน์ซ้ำอย่างน้อยทุกกี่วัน (เผื่อออฟไลน์ใช้งานได้ภายในช่วงนี้)
  static const int graceDays = 14;

  static Future<bool> valid() async {
    if (kIsWeb || kLicenseApi.isEmpty) return true; // เว็บ / ยังไม่เปิดระบบ = ไม่ล็อก
    final p = await SharedPreferences.getInstance();
    if (!(p.getBool('lic_ok') ?? false)) return false;
    final nowS = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final exp = p.getInt('lic_exp') ?? 0; // 0 = ถาวร
    if (exp != 0 && nowS > exp) return false;
    // บังคับยืนยันกับเซิร์ฟเวอร์เป็นระยะ : กันแก้ค่าในเครื่อง / ก๊อปสิทธิ์ข้ามเครื่อง
    final grace = graceDays * 86400;
    var checked = p.getInt('lic_checked') ?? 0;
    if (checked == 0) { // อัปเกรดจากเวอร์ชันเก่า : เริ่มนับจากตอนนี้
      checked = nowS; await p.setInt('lic_checked', nowS);
    }
    if (nowS - checked > grace) {
      await recheck(); // พยายามต่อเซิร์ฟเวอร์
      final p2 = await SharedPreferences.getInstance();
      if (!(p2.getBool('lic_ok') ?? false)) return false; // เซิร์ฟเวอร์แจ้งว่าใช้ไม่ได้
      final c2 = p2.getInt('lic_checked') ?? 0;
      if (nowS - c2 > grace) return false; // ต่อเซิร์ฟเวอร์ไม่ได้เกินกำหนด -> ล็อก
      final e2 = p2.getInt('lic_exp') ?? 0;
      if (e2 != 0 && nowS > e2) return false;
    }
    return true;
  }

  static Future<int> expiresAt() async { final p = await SharedPreferences.getInstance(); return p.getInt('lic_exp') ?? 0; }

  // ปลดล็อก : คืน null = สำเร็จ, มีข้อความ = error
  static Future<String?> activate(String unlock) async {
    final dev = await deviceCode();
    final r = await _post('/api/activate', {'device': dev, 'code': unlock.trim().toUpperCase()});
    if (r == null) return 'เชื่อมต่อเซิร์ฟเวอร์ไม่ได้ (ตรวจอินเทอร์เน็ต)';
    if (r['ok'] == true) {
      final p = await SharedPreferences.getInstance();
      await p.setBool('lic_ok', true);
      await p.setString('lic_code', unlock.trim().toUpperCase());
      await p.setInt('lic_exp', (r['expiresAt'] as num?)?.toInt() ?? 0);
      await p.setString('lic_token', r['token']?.toString() ?? '');
      await p.setInt('lic_checked', DateTime.now().millisecondsSinceEpoch ~/ 1000);
      return null;
    }
    return r['err']?.toString() ?? 'ปลดล็อกไม่สำเร็จ';
  }

  // เช็คซ้ำออนไลน์ (best-effort) : ถูกระงับ/หมดอายุ -> ล็อกกลับ ; ออฟไลน์ = ไม่แตะของเดิม
  static Future<void> recheck() async {
    if (kIsWeb || kLicenseApi.isEmpty) return;
    final p = await SharedPreferences.getInstance();
    final code = p.getString('lic_code') ?? '';
    if (code.isEmpty) return;
    final dev = await deviceCode();
    final r = await _post('/api/check', {'device': dev, 'code': code});
    if (r == null) return;
    if (r['ok'] == true) {
      await p.setInt('lic_exp', (r['expiresAt'] as num?)?.toInt() ?? 0);
      await p.setInt('lic_checked', DateTime.now().millisecondsSinceEpoch ~/ 1000);
      if (r['token'] != null) await p.setString('lic_token', r['token'].toString());
    } else {
      await p.setBool('lic_ok', false);
    }
  }

  static Future<Map<String, dynamic>?> _post(String path, Map<String, dynamic> body) async {
    final cl = io.HttpClient()..connectionTimeout = const Duration(seconds: 12);
    try {
      final req = await cl.postUrl(Uri.parse('$kLicenseApi$path'));
      req.headers.contentType = io.ContentType.json;
      req.add(utf8.encode(jsonEncode(body)));
      final resp = await req.close();
      final s = await resp.transform(utf8.decoder).join();
      return jsonDecode(s) as Map<String, dynamic>;
    } catch (_) {
      return null;
    } finally {
      cl.close(force: true);
    }
  }
}

// ครอบแอป : ยังไม่ปลดล็อก -> โชว์หน้าล็อก
class LicenseGate extends StatefulWidget {
  final Widget child;
  const LicenseGate({super.key, required this.child});
  @override
  State<LicenseGate> createState() => _LicenseGateState();
}

class _LicenseGateState extends State<LicenseGate> {
  int _st = 0; // 0 เช็ค, 1 ผ่าน, 2 ล็อก
  @override
  void initState() { super.initState(); _check(); }
  Future<void> _check() async {
    final ok = await License.valid();
    if (!mounted) return;
    setState(() => _st = ok ? 1 : 2);
    if (ok) {
      License.recheck().then((_) async { if (mounted && !await License.valid()) setState(() => _st = 2); });
    }
  }
  @override
  Widget build(BuildContext context) {
    if (_st == 0) return const Scaffold(backgroundColor: Colors.black, body: Center(child: CircularProgressIndicator(color: Color(0xFF3CFF8A))));
    if (_st == 2) return LockScreen(onUnlocked: () => setState(() => _st = 1));
    return widget.child;
  }
}

class LockScreen extends StatefulWidget {
  final VoidCallback onUnlocked;
  const LockScreen({super.key, required this.onUnlocked});
  @override
  State<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends State<LockScreen> {
  String _dev = '...';
  final _ctl = TextEditingController();
  bool _busy = false;
  String _err = '';
  @override
  void initState() { super.initState(); License.deviceCode().then((d) { if (mounted) setState(() => _dev = d); }); }
  Future<void> _unlock() async {
    if (_ctl.text.trim().isEmpty) { setState(() => _err = 'กรอกรหัสปลดล็อกก่อน'); return; }
    setState(() { _busy = true; _err = ''; });
    final e = await License.activate(_ctl.text);
    if (!mounted) return;
    setState(() => _busy = false);
    if (e == null) widget.onUnlocked(); else setState(() => _err = e);
  }
  Future<void> _renew() async {
    final uri = Uri.parse(kLicenseApi);
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (ok) return;
    } catch (_) {}
    // เปิดเบราว์เซอร์ไม่ได้ -> คัดลอกลิงก์ให้แทน
    if (!mounted) return;
    Clipboard.setData(const ClipboardData(text: kLicenseApi));
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
      backgroundColor: Color(0xFF17C767),
      content: Text('คัดลอกลิงก์แล้ว — เปิดในเบราว์เซอร์เพื่อต่ออายุ/ซื้อแพ็กเกจ', style: TextStyle(color: Colors.black, fontWeight: FontWeight.w600)),
    ));
  }

  @override
  Widget build(BuildContext context) {
    const grn = Color(0xFF3CFF8A), red = Color(0xFFFF4D4D), amber = Color(0xFFFFB020);
    final labelW = MediaQuery.of(context).size.width < 420 ? 84.0 : 96.0;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(fit: StackFit.expand, children: [
        Image.asset('assets/bg.jpg', fit: BoxFit.cover),
        Container(color: Colors.black.withOpacity(0.58)),
        SafeArea(child: Center(child: SingleChildScrollView(
          padding: const EdgeInsets.all(18),
          child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 560), child: Column(mainAxisSize: MainAxisSize.min, children: [
            Stack(children: [
              Container(
                padding: const EdgeInsets.fromLTRB(20, 22, 20, 20),
                decoration: BoxDecoration(
                  color: Colors.black.withOpacity(0.74),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: grn.withOpacity(0.7), width: 1.5),
                  boxShadow: [BoxShadow(color: grn.withOpacity(0.28), blurRadius: 30, spreadRadius: 1)],
                ),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Image.asset('assets/logo.png', height: 64, fit: BoxFit.contain),
                  const SizedBox(height: 14),
                  const Text('แอพนี้ยังไม่ได้ปลดล็อก', textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 20, color: Colors.white, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 4),
                  const Text('ส่งรหัสเครื่องนี้ให้ร้าน เพื่อรับรหัสปลดล็อก', textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 13, color: Colors.white54)),
                  const SizedBox(height: 22),
                  Row(children: [
                    SizedBox(width: labelW, child: const Text('รหัสเครื่อง', style: TextStyle(color: Colors.white54, fontSize: 13))),
                    Expanded(child: Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                      decoration: BoxDecoration(color: Colors.white.withOpacity(0.04), border: Border.all(color: Colors.white24), borderRadius: BorderRadius.circular(8)),
                      child: Text(_dev, style: const TextStyle(fontFamily: 'monospace', fontSize: 18, color: Colors.white, fontWeight: FontWeight.bold)))),
                    const SizedBox(width: 8),
                    GestureDetector(onTap: () => Clipboard.setData(ClipboardData(text: _dev)),
                      child: Container(padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
                        decoration: BoxDecoration(color: grn.withOpacity(0.08), border: Border.all(color: grn), borderRadius: BorderRadius.circular(8)),
                        child: const Text('คัดลอก', style: TextStyle(color: grn, fontWeight: FontWeight.w600)))),
                  ]),
                  const SizedBox(height: 12),
                  Row(children: [
                    SizedBox(width: labelW, child: const Text('รหัสปลดล็อก', style: TextStyle(color: Colors.white54, fontSize: 13))),
                    Expanded(child: TextField(controller: _ctl, textCapitalization: TextCapitalization.characters,
                      style: const TextStyle(fontFamily: 'monospace', fontSize: 18, color: Colors.white),
                      decoration: InputDecoration(hintText: 'TIW-XXXX-XXXX-XXXX', hintStyle: const TextStyle(color: Colors.white24), isDense: true,
                        filled: true, fillColor: Colors.white.withOpacity(0.04),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
                        enabledBorder: OutlineInputBorder(borderSide: const BorderSide(color: red), borderRadius: BorderRadius.circular(8)),
                        focusedBorder: OutlineInputBorder(borderSide: const BorderSide(color: grn, width: 1.6), borderRadius: BorderRadius.circular(8))))),
                  ]),
                  if (_err.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 10), child: Text(_err, textAlign: TextAlign.center, style: const TextStyle(color: red, fontSize: 13))),
                  const SizedBox(height: 18),
                  SizedBox(width: double.infinity, child: GestureDetector(onTap: _busy ? null : _unlock,
                    child: Container(height: 52, alignment: Alignment.center,
                      decoration: BoxDecoration(color: grn.withOpacity(_busy ? 0.4 : 1), borderRadius: BorderRadius.circular(10),
                        boxShadow: _busy ? null : [BoxShadow(color: grn.withOpacity(0.4), blurRadius: 18, spreadRadius: -2)]),
                      child: Text(_busy ? 'กำลังปลดล็อก...' : 'ปลดล็อก', style: const TextStyle(fontFamily: kFont, fontSize: 17, color: Colors.black, fontWeight: FontWeight.bold))))),
                  const SizedBox(height: 12),
                  GestureDetector(onTap: _renew, child: Container(
                    width: double.infinity, padding: const EdgeInsets.symmetric(vertical: 13),
                    decoration: BoxDecoration(color: amber.withOpacity(0.06), border: Border.all(color: amber.withOpacity(0.5)), borderRadius: BorderRadius.circular(10)),
                    child: const Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                      Icon(Icons.bolt, color: amber, size: 19),
                      SizedBox(width: 7),
                      Text('ต่ออายุ / ซื้อแพ็กเกจ', style: TextStyle(color: amber, fontSize: 15, fontWeight: FontWeight.w600)),
                      SizedBox(width: 4),
                      Icon(Icons.chevron_right, color: amber, size: 18),
                    ]))),
                ]),
              ),
              Positioned(top: 7, right: 16, child: Container(width: 34, height: 3, decoration: BoxDecoration(color: grn, borderRadius: BorderRadius.circular(2)))),
              Positioned(bottom: 7, left: 16, child: Container(width: 34, height: 3, decoration: BoxDecoration(color: grn, borderRadius: BorderRadius.circular(2)))),
            ]),
            const SizedBox(height: 18),
            const Text('จัดทำโดย ช่างทิวเมืองเลย  081-012-4526', textAlign: TextAlign.center, style: TextStyle(color: Colors.white54, fontSize: 12.5, fontWeight: FontWeight.w500)),
            const SizedBox(height: 3),
            const Text('ห้ามคัดลอกหรือแจกต่อ', textAlign: TextAlign.center, style: TextStyle(color: Colors.white38, fontSize: 11.5)),
          ])),
        ))),
      ]),
    );
  }
}

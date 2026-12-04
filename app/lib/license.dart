part of 'main.dart';

// ===================== ระบบล็อกคีย์ (License) =====================
// ตั้งค่า URL เซิร์ฟเวอร์หลัง deploy เสร็จ (เว้นว่าง = ไม่ล็อก ใช้ได้ปกติ)
const String kLicenseApi = ''; // เช่น 'https://tiwshop-license.xxxx.workers.dev'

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

  static Future<bool> valid() async {
    if (kIsWeb || kLicenseApi.isEmpty) return true; // เว็บ / ยังไม่เปิดระบบ = ไม่ล็อก
    final p = await SharedPreferences.getInstance();
    if (!(p.getBool('lic_ok') ?? false)) return false;
    final exp = p.getInt('lic_exp') ?? 0; // 0 = ถาวร
    if (exp != 0 && DateTime.now().millisecondsSinceEpoch ~/ 1000 > exp) return false;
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
  @override
  Widget build(BuildContext context) {
    const grn = Color(0xFF3CFF8A), red = Color(0xFFFF4D4D);
    return Scaffold(backgroundColor: Colors.black, body: SafeArea(child: Center(child: SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 560), child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Text('TIWSHOP', style: TextStyle(fontFamily: 'Ethnocentric', fontSize: 30, color: grn)),
        const SizedBox(height: 6),
        const Text('แอพนี้ยังไม่ได้ปลดล็อก', style: TextStyle(fontFamily: kFont, fontSize: 20, color: Colors.white)),
        const SizedBox(height: 4),
        const Text('ส่งรหัสเครื่องนี้ให้ร้าน เพื่อรับรหัสปลดล็อก', style: TextStyle(fontSize: 13, color: Colors.white54)),
        const SizedBox(height: 22),
        Row(children: [
          const SizedBox(width: 96, child: Text('รหัสเครื่อง', style: TextStyle(color: Colors.white54, fontSize: 13))),
          Expanded(child: Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            decoration: BoxDecoration(border: Border.all(color: Colors.white24), borderRadius: BorderRadius.circular(8)),
            child: Text(_dev, style: const TextStyle(fontFamily: 'monospace', fontSize: 18, color: Colors.white, fontWeight: FontWeight.bold)))),
          const SizedBox(width: 8),
          GestureDetector(onTap: () => Clipboard.setData(ClipboardData(text: _dev)),
            child: Container(padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
              decoration: BoxDecoration(border: Border.all(color: grn), borderRadius: BorderRadius.circular(8)),
              child: const Text('คัดลอก', style: TextStyle(color: grn)))),
        ]),
        const SizedBox(height: 12),
        Row(children: [
          const SizedBox(width: 96, child: Text('รหัสปลดล็อก', style: TextStyle(color: Colors.white54, fontSize: 13))),
          Expanded(child: TextField(controller: _ctl, textCapitalization: TextCapitalization.characters,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 18, color: Colors.white),
            decoration: InputDecoration(hintText: 'TIW-XXXX-XXXX-XXXX', hintStyle: const TextStyle(color: Colors.white24), isDense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
              enabledBorder: OutlineInputBorder(borderSide: const BorderSide(color: red), borderRadius: BorderRadius.circular(8)),
              focusedBorder: OutlineInputBorder(borderSide: const BorderSide(color: grn), borderRadius: BorderRadius.circular(8))))),
        ]),
        if (_err.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 10), child: Text(_err, style: const TextStyle(color: red, fontSize: 13))),
        const SizedBox(height: 18),
        SizedBox(width: double.infinity, child: GestureDetector(onTap: _busy ? null : _unlock,
          child: Container(height: 50, alignment: Alignment.center,
            decoration: BoxDecoration(color: grn.withOpacity(_busy ? 0.4 : 1), borderRadius: BorderRadius.circular(10)),
            child: Text(_busy ? 'กำลังปลดล็อก...' : 'ปลดล็อก', style: const TextStyle(fontFamily: kFont, fontSize: 17, color: Colors.black, fontWeight: FontWeight.bold))))),
        const SizedBox(height: 16),
        const Text('ติดต่อร้าน: ช่างทิวเมืองเลย 0810124526', style: TextStyle(color: Colors.white38, fontSize: 12)),
      ])),
    ))));
  }
}

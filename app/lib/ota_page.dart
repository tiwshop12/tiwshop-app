// ota_page.dart — หน้า "อัพเดทเกจ" ในตั้งค่า
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'main.dart' show GaugeController, kGreen, kFont;
import 'license.dart' show kLicenseApi;
import 'ota.dart';

String get _manifestUrl => '$kLicenseApi/fw/manifest.json';

class OtaPage extends StatefulWidget {
  final GaugeController c;
  const OtaPage({super.key, required this.c});
  @override
  State<OtaPage> createState() => _OtaPageState();
}

class _OtaPageState extends State<OtaPage> {
  OtaManifest? _mf;
  bool _loadingMf = true;
  String _disp = 'st7789';           // จอที่เลือก
  String? _curVer;                   // เวอร์ชันที่แฟลชไว้ล่าสุด (จำในเครื่อง)
  bool _running = false;
  OtaProgress _pg = const OtaProgress(OtaPhase.idle, 0, '');
  final List<String> _log = [];
  OtaRunner? _runner;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    _disp = p.getString('gauge_disp') ?? 'st7789';
    _curVer = p.getString('gauge_fw_ver');
    final mf = await fetchManifest(_manifestUrl);
    if (!mounted) return;
    setState(() { _mf = mf; _loadingMf = false; });
  }

  void _addLog(String s) { _log.add(s); if (_log.length > 60) _log.removeAt(0); }

  bool get _hasUpdate {
    final b = _mf?.builds[_disp];
    return b != null; // มีไฟล์ของจอนี้บนเซิร์ฟเวอร์ = อัปเดตได้
  }

  Future<void> _confirmStart() async {
    if (!widget.c.otaReady) {
      _snack('ยังไม่ได้เชื่อมต่อเกจผ่านบลูทูธ');
      return;
    }
    final b = _mf?.builds[_disp];
    if (b == null) { _snack('ยังไม่มีไฟล์อัปเดตของจอนี้'); return; }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF12161C),
        title: const Text('อัพเดทเกจ?', style: TextStyle(color: Colors.white, fontFamily: kFont)),
        content: Text(
          'เวอร์ชัน ${_mf?.version ?? ''} (จอ ${_dispName(_disp)})\n\n'
          '• วางมือถือไว้ใกล้เกจ ห้ามออกจากแอพ\n'
          '• ห้ามปิดเกจ/ถอดสายไฟระหว่างอัปเดต\n'
          '• ใช้เวลาประมาณ 2–4 นาที\n'
          'ถ้าอัปเดตพลาด เกจจะเข้าโหมดกู้ภัยให้ลองใหม่ได้ (ไม่พัง)',
          style: const TextStyle(color: Colors.white70, height: 1.5),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('ยกเลิก')),
          TextButton(onPressed: () => Navigator.pop(ctx, true),
              child: const Text('อัพเดทเลย', style: TextStyle(color: kGreen, fontWeight: FontWeight.bold))),
        ],
      ),
    );
    if (ok == true) _start(b);
  }

  Future<void> _start(FwBuild b) async {
    setState(() { _running = true; _log.clear(); _pg = const OtaProgress(OtaPhase.trigger, 0, 'กำลังเตรียม...'); });
    // 1) โหลดไฟล์ .bin
    _upd(const OtaProgress(OtaPhase.trigger, 0, 'กำลังดาวน์โหลดเฟิร์มแวร์...'));
    final fw = await downloadBin(b.url, onProgress: (p) {
      _upd(OtaProgress(OtaPhase.trigger, p, 'ดาวน์โหลด ${(p * 100).toStringAsFixed(0)}%'));
    });
    if (fw == null) { _fail('ดาวน์โหลดไฟล์ไม่สำเร็จ (เช็คเน็ต)'); return; }
    if (b.size > 0 && fw.length != b.size) { _fail('ไฟล์ไม่ครบ (${fw.length}/${b.size})'); return; }
    // 2) ตรวจ CRC ก่อนส่ง
    final c = crc32(fw);
    if (b.crc != 0 && c != b.crc) { _fail('ไฟล์เสีย (CRC ไม่ตรง)'); return; }
    _addLog('ไฟล์ ${(fw.length / 1024).toStringAsFixed(0)} KB พร้อมส่ง');

    // 3) สั่งเกจเข้าโหมด OTA (รีบูตเข้าตัวรับ)
    _upd(const OtaProgress(OtaPhase.trigger, 0, 'สั่งเกจเข้าโหมดอัปเดต...'));
    final entered = await widget.c.enterOtaMode();
    if (!entered) { _fail('สั่งเข้าโหมดอัปเดตไม่สำเร็จ (ลองเชื่อมต่อเกจใหม่)'); return; }

    // 4) สตรีมไฟล์เข้าเกจ
    _runner = OtaRunner(idHint: widget.c.gaugeHint, onProgress: _upd);
    final done = await _runner!.run(Uint8List.fromList(fw), b.crc != 0 ? b.crc : c);

    if (done) {
      final p = await SharedPreferences.getInstance();
      await p.setString('gauge_fw_ver', _mf?.version ?? '');
      _curVer = _mf?.version;
    }
    // กลับมาต่อเกจตัวเดิมอัตโนมัติ (เกจรีบูตเข้าเฟิร์มแวร์ใหม่แล้ว)
    await widget.c.resumeAfterOta();
    if (mounted) setState(() { _running = false; });
  }

  void _upd(OtaProgress p) {
    if (!mounted) return;
    setState(() { _pg = p; _addLog(p.msg); });
  }

  void _fail(String m) { _upd(OtaProgress(OtaPhase.error, 0, m)); if (mounted) setState(() => _running = false); }
  void _snack(String m) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));

  String _dispName(String k) => k == 'ili9341' ? 'ILI9341 (USB คู่)' : 'ST7789 (USB เดียว)';

  @override
  Widget build(BuildContext context) {
    final connected = widget.c.otaReady;
    return Scaffold(
      backgroundColor: const Color(0xFF0A0D11),
      appBar: AppBar(
        backgroundColor: const Color(0xFF0A0D11),
        title: const Text('อัพเดทเกจ', style: TextStyle(fontFamily: kFont, color: Colors.white, letterSpacing: 1)),
        iconTheme: const IconThemeData(color: Colors.white),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _statusCard(connected),
          const SizedBox(height: 14),
          _dispCard(),
          const SizedBox(height: 14),
          _versionCard(),
          const SizedBox(height: 14),
          if (_running || _pg.phase != OtaPhase.idle) _progressCard(),
          const SizedBox(height: 20),
          _actionButton(connected),
          const SizedBox(height: 18),
          const Text(
            'เฟิร์มแวร์จะถูกส่งเข้าเกจผ่านบลูทูธ แล้วเกจแฟลชตัวเอง\n'
            '* ครั้งแรกสุดต้องแฟลช "ตัวรับ OTA" ด้วยสาย USB ก่อน 1 ครั้ง จากนั้นอัปเดตผ่านแอพได้ตลอด',
            style: TextStyle(color: Colors.white38, fontSize: 12, height: 1.5),
          ),
        ],
      ),
    );
  }

  Widget _card({required Widget child}) => Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: const Color(0xFF12161C),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.white10),
        ),
        child: child,
      );

  Widget _statusCard(bool connected) => _card(
        child: Row(children: [
          Icon(connected ? Icons.bluetooth_connected : Icons.bluetooth_disabled,
              color: connected ? kGreen : Colors.redAccent, size: 30),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              connected ? 'เชื่อมต่อเกจแล้ว พร้อมอัปเดต' : 'ยังไม่ได้เชื่อมต่อเกจ — ต่อบลูทูธก่อน',
              style: TextStyle(color: connected ? Colors.white : Colors.white54, fontSize: 14),
            ),
          ),
        ]),
      );

  Widget _dispCard() => _card(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('จอของเกจ', style: TextStyle(color: Colors.white54, fontSize: 12)),
          const SizedBox(height: 8),
          Row(children: [
            _dispChip('st7789', 'ST7789'),
            const SizedBox(width: 10),
            _dispChip('ili9341', 'ILI9341'),
          ]),
          const SizedBox(height: 6),
          const Text('เลือกให้ตรงกับบอร์ด ถ้าไม่แน่ใจเลือก ST7789 (ตัวนิยม)',
              style: TextStyle(color: Colors.white30, fontSize: 11)),
        ]),
      );

  Widget _dispChip(String k, String label) {
    final sel = _disp == k;
    return Expanded(
      child: InkWell(
        onTap: _running ? null : () async {
          setState(() => _disp = k);
          final p = await SharedPreferences.getInstance();
          await p.setString('gauge_disp', k);
        },
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: sel ? kGreen.withOpacity(.14) : Colors.white10,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: sel ? kGreen : Colors.white12, width: sel ? 1.5 : 1),
          ),
          child: Text(label, style: TextStyle(color: sel ? kGreen : Colors.white60, fontFamily: kFont, fontSize: 13)),
        ),
      ),
    );
  }

  Widget _versionCard() => _card(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          _verRow('เวอร์ชันในเกจ', _curVer ?? 'ไม่ทราบ'),
          const Divider(color: Colors.white10, height: 18),
          _loadingMf
              ? const Row(children: [SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)), SizedBox(width: 10), Text('กำลังตรวจอัปเดต...', style: TextStyle(color: Colors.white54))])
              : _verRow('ล่าสุดบนเซิร์ฟเวอร์', _mf?.version ?? 'ยังไม่มี'),
          if (_mf != null && _mf!.notes.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(_mf!.notes, style: const TextStyle(color: Colors.white54, fontSize: 12.5, height: 1.4)),
          ],
          if (!_loadingMf && _mf != null && _mf!.builds[_disp] == null) ...[
            const SizedBox(height: 8),
            Text('* ยังไม่มีไฟล์สำหรับจอ ${_dispName(_disp)}', style: const TextStyle(color: Colors.orangeAccent, fontSize: 12)),
          ],
        ]),
      );

  Widget _verRow(String k, String v) => Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
        Text(k, style: const TextStyle(color: Colors.white54, fontSize: 13)),
        Text(v, style: const TextStyle(color: Colors.white, fontFamily: kFont, fontSize: 15)),
      ]);

  Widget _progressCard() {
    final up = _pg.phase == OtaPhase.uploading || _pg.phase == OtaPhase.trigger;
    final err = _pg.phase == OtaPhase.error;
    final done = _pg.phase == OtaPhase.done;
    return _card(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(done ? Icons.check_circle : err ? Icons.error : Icons.sync,
              color: done ? kGreen : err ? Colors.redAccent : Colors.amber, size: 20),
          const SizedBox(width: 8),
          Expanded(child: Text(_pg.msg, style: TextStyle(color: done ? kGreen : err ? Colors.redAccent : Colors.white, fontSize: 13.5))),
        ]),
        if (up) ...[
          const SizedBox(height: 12),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: LinearProgressIndicator(
              value: _pg.pct > 0 ? _pg.pct : null,
              minHeight: 10,
              backgroundColor: Colors.white12,
              valueColor: const AlwaysStoppedAnimation(kGreen),
            ),
          ),
        ],
        if (_log.isNotEmpty) ...[
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: Colors.black38, borderRadius: BorderRadius.circular(8)),
            child: Text(_log.reversed.take(6).toList().reversed.join('\n'),
                style: const TextStyle(color: Colors.white38, fontSize: 11, height: 1.5)),
          ),
        ],
      ]),
    );
  }

  Widget _actionButton(bool connected) {
    final enabled = connected && _hasUpdate && !_running && !_loadingMf;
    return SizedBox(
      height: 54,
      child: ElevatedButton.icon(
        onPressed: enabled ? _confirmStart : null,
        icon: Icon(_running ? Icons.hourglass_top : Icons.system_update, color: Colors.black),
        label: Text(_running ? 'กำลังอัปเดต...' : 'อัพเดทเกจ',
            style: const TextStyle(fontFamily: kFont, fontSize: 16, fontWeight: FontWeight.bold, color: Colors.black)),
        style: ElevatedButton.styleFrom(
          backgroundColor: enabled ? kGreen : Colors.white12,
          disabledBackgroundColor: Colors.white10,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        ),
      ),
    );
  }
}

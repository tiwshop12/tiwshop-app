part of 'main.dart';

// ===================== หน้า DYNO (ไดโน่เทียม / Road-Inertia Dyno) =====================
// วัด HP / Torque / RPM แบบไดโน่ โดยคำนวณจากความเร่งจริง (ฟิสิกส์ P = F·v)
// วิธี: ลากรอบ "เกียร์เดียว" คันเร่งสุด → ใช้ RPM เรตสูงจากเกจเป็นแกนหลัก
//       + ใช้ GPS ปรับสเกล (เทียบ รอบ↔ความเร็ว) ครั้งเดียว ให้กราฟละเอียดลื่น
// AFR: ใช้ O2 เดิม (narrowband) บอกได้แค่ บาง/หนา รอบ stoich (ไม่ใช่เลข AFR จริง)

// ค่าตั้งตามชนิดรถ (แรงต้านอากาศ CdA, แรงต้านล้อ Crr, การสูญเสียในระบบขับ)
class _DynoKind {
  final String name;
  final double cda, crr, loss, weight;
  const _DynoKind(this.name, this.cda, this.crr, this.loss, this.weight);
}

const List<_DynoKind> kDynoKinds = [
  _DynoKind('สกูตเตอร์ (CVT)', 0.55, 0.018, 0.14, 180),
  _DynoKind('ครอบครัว/เกียร์เล็ก', 0.42, 0.018, 0.11, 160),
  _DynoKind('สปอร์ต/เกียร์', 0.40, 0.016, 0.10, 190),
  _DynoKind('บิ๊กไบค์', 0.38, 0.015, 0.09, 260),
];

// ผลการวัด 1 รัน (เก็บเป็นกราฟ rpm↔hp↔tq↔o2)
class DynoRun {
  final List<double> rpm, hp, tq, o2; // o2 = แรงดัน O2 เฉลี่ยต่อช่วงรอบ (V)
  final double peakHp, peakHpRpm, peakTq, peakTqRpm;
  final double weight;
  final int ms;
  const DynoRun(this.rpm, this.hp, this.tq, this.o2, this.peakHp, this.peakHpRpm, this.peakTq, this.peakTqRpm, this.weight, this.ms);

  Map<String, dynamic> toJson() => {
        'r': rpm.map((e) => e.round()).toList(),
        'h': hp.map((e) => (e * 10).round()).toList(),
        't': tq.map((e) => (e * 10).round()).toList(),
        'o': o2.map((e) => (e * 100).round()).toList(),
        'ph': peakHp, 'phr': peakHpRpm, 'pt': peakTq, 'ptr': peakTqRpm, 'w': weight, 'ms': ms,
      };
  static DynoRun fromJson(Map<String, dynamic> j) => DynoRun(
        [for (final e in (j['r'] as List)) (e as num).toDouble()],
        [for (final e in (j['h'] as List)) (e as num).toDouble() / 10],
        [for (final e in (j['t'] as List)) (e as num).toDouble() / 10],
        [for (final e in (j['o'] as List)) (e as num).toDouble() / 100],
        (j['ph'] as num).toDouble(), (j['phr'] as num).toDouble(),
        (j['pt'] as num).toDouble(), (j['ptr'] as num).toDouble(),
        (j['w'] as num?)?.toDouble() ?? 0, (j['ms'] as num?)?.toInt() ?? 0,
      );
}

class DynoPage extends StatefulWidget {
  final GaugeController c;
  const DynoPage({super.key, required this.c});
  @override
  State<DynoPage> createState() => _DynoPageState();
}

class _DynoPageState extends State<DynoPage> {
  GaugeController get c => widget.c;

  int kind = 0;
  double weight = 180;
  bool recording = false;
  String msg = '';
  Timer? _tick;

  // ตัวอย่างระหว่างลากรอบ: [t(วิ), rpm, vKmh(-1=ไม่มี), o2v(-1=ไม่มี)]
  final List<List<double>> _samp = [];
  int _t0 = 0;

  DynoRun? _run; // ผลล่าสุด
  List<DynoRun> _saved = [];
  int _cmp = -1; // รันที่เอามาเทียบทับ (-1 = ไม่เทียบ)

  double _liveHp = 0, _liveRpm = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    kind = p.getInt('dynoKind') ?? 0;
    weight = p.getDouble('dynoWeight') ?? kDynoKinds[kind].weight;
    final raw = p.getString('dynoRuns');
    if (raw != null) {
      try {
        final l = (jsonDecode(raw) as List).map((e) => DynoRun.fromJson(e as Map<String, dynamic>)).toList();
        _saved = l;
      } catch (_) {}
    }
    if (mounted) setState(() {});
  }

  Future<void> _save() async {
    final p = await SharedPreferences.getInstance();
    await p.setInt('dynoKind', kind);
    await p.setDouble('dynoWeight', weight);
    await p.setString('dynoRuns', jsonEncode(_saved.map((e) => e.toJson()).toList()));
  }

  void _start() {
    if (!(c.ecuLive || c.demo)) { setState(() => msg = 'ต้องเชื่อมต่อเกจ/กล่อง ให้มีค่ารอบ (RPM) ก่อน'); return; }
    _samp.clear();
    _t0 = DateTime.now().millisecondsSinceEpoch;
    _liveHp = 0; _liveRpm = 0;
    setState(() { recording = true; _run = null; msg = 'เปิดคันเร่งสุดในเกียร์เดียว ค้างไว้จนรอบสุด แล้วกดหยุด'; });
    _tick = Timer.periodic(const Duration(milliseconds: 30), (_) {
      final r = c.demo ? c.t.rpm : (c.ecuLive ? c.t.rpm : null);
      if (r == null) return;
      final t = (DateTime.now().millisecondsSinceEpoch - _t0) / 1000.0;
      final v = c.demo ? (c.t.speed ?? -1) : (c.gpsOk ? (c.gpsSpeed ?? -1) : -1);
      final o2 = c.t.o2v ?? -1;
      _samp.add([t, r, v.toDouble(), o2.toDouble()]);
      // แสดง HP คร่าวๆ สด ระหว่างลาก (คำนวณจากช่วง ~0.4 วิ ล่าสุด เทียบความเร็ว GPS)
      _liveRpm = r;
      if (mounted && _samp.length % 4 == 0) setState(() {});
    });
  }

  void _stop() {
    _tick?.cancel();
    recording = false;
    final res = _compute();
    setState(() {
      _run = res;
      msg = res == null
          ? 'ข้อมูลไม่พอ ต้องมี GPS จับความเร็ว + ลากรอบจริงในเกียร์เดียว (ลองวิ่งบนทางราบ คันเร่งสุด)'
          : 'พีค ${res.peakHp.toStringAsFixed(1)} HP @ ${res.peakHpRpm.round()} · ${res.peakTq.toStringAsFixed(1)} N·m @ ${res.peakTqRpm.round()}';
    });
  }

  double _median(List<double> a) {
    if (a.isEmpty) return 0;
    final b = [...a]..sort();
    return b[b.length ~/ 2];
  }

  // คำนวณกราฟ HP/Torque จากตัวอย่างที่เก็บมา
  DynoRun? _compute() {
    if (_samp.length < 30) return null;
    final k = kDynoKinds[kind];
    const g = 9.81;
    double rho = 1.18;
    final iat = c.t.iat;
    if (iat != null && iat > -20 && iat < 80) rho = 1.225 * (288.15 / (273.15 + iat)); // ชดเชยอุณหภูมิอากาศคร่าวๆ

    // 1) ปรับสเกล รอบ↔ความเร็ว (m/s ต่อ 1 รอบ) จากจุดที่มี GPS และกำลังวิ่ง
    final ratios = <double>[];
    for (final s in _samp) {
      final rpm = s[1], vk = s[2];
      if (vk > 8 && rpm > 1500) ratios.add((vk / 3.6) / rpm);
    }
    if (ratios.length < 5) return null; // ไม่มี GPS พอจะปรับสเกล
    final kScale = _median(ratios); // m/s ต่อรอบ

    // 2) เรียงตามเวลา + ปรับรอบให้เรียบ (เฉลี่ยเลื่อน)
    final n = _samp.length;
    final tm = [for (final s in _samp) s[0]];
    final rp = [for (final s in _samp) s[1]];
    final o2 = [for (final s in _samp) s[3]];
    final rs = List<double>.filled(n, 0);
    for (int i = 0; i < n; i++) {
      double sum = 0; int cnt = 0;
      for (int j = i - 3; j <= i + 3; j++) { if (j >= 0 && j < n) { sum += rp[j]; cnt++; } }
      rs[i] = sum / cnt;
    }

    // 3) หาช่วงที่รอบ "ขึ้นต่อเนื่อง" ที่ยาวสุด (ช่วงลากรอบจริง)
    int bs = 0, bl = 0, cs = 0, cl = 0;
    for (int i = 1; i < n; i++) {
      if (rs[i] > rs[i - 1] - 20) { if (cl == 0) cs = i - 1; cl++; if (cl > bl) { bl = cl; bs = cs; } }
      else cl = 0;
    }
    final i0 = bs, i1 = (bs + bl).clamp(0, n - 1);
    if (i1 - i0 < 15) return null;

    // 4) ความเร่งจากความชันของรอบในหน้าต่าง ±0.25 วิ -> แรง -> กำลัง
    final pts = <List<double>>[]; // [rpm, hp, tq, o2v]
    for (int i = i0; i <= i1; i++) {
      // slope rpm/s (linear fit รอบจุด i)
      double sx = 0, sy = 0, sxx = 0, sxy = 0; int m = 0;
      for (int j = i - 6; j <= i + 6; j++) {
        if (j < i0 || j > i1) continue;
        final x = tm[j] - tm[i], y = rs[j];
        sx += x; sy += y; sxx += x * x; sxy += x * y; m++;
      }
      if (m < 4) continue;
      final denom = (m * sxx - sx * sx);
      if (denom.abs() < 1e-6) continue;
      final dRpm = (m * sxy - sx * sy) / denom; // รอบ/วินาที
      if (dRpm <= 5) continue; // ต้องกำลังเร่งขึ้น
      final rpm = rs[i];
      final v = kScale * rpm;           // m/s
      final a = kScale * dRpm;          // m/s²
      if (v < 2) continue;
      final f = weight * a + 0.5 * rho * k.cda * v * v + k.crr * weight * g; // N (ล้อ)
      final pWheel = f * v;             // W
      final pCrank = pWheel / (1 - k.loss);
      final hp = pCrank / 745.7;        // แรงม้า
      if (hp <= 0 || hp > 400) continue;
      final tq = pCrank / (rpm * 0.10472); // N·m ที่เพลาข้อเหวี่ยง
      pts.add([rpm, hp, tq, o2[i]]);
    }
    if (pts.length < 10) return null;

    // 5) รวมเป็นช่วงรอบละ 200 รอบ -> เฉลี่ย
    const binW = 200.0;
    double rMin = pts.first[0], rMax = pts.first[0];
    for (final p in pts) { rMin = math.min(rMin, p[0]); rMax = math.max(rMax, p[0]); }
    final nb = ((rMax - rMin) / binW).ceil() + 1;
    final sh = List<double>.filled(nb, 0), st = List<double>.filled(nb, 0), so = List<double>.filled(nb, 0);
    final sc = List<int>.filled(nb, 0);
    for (final p in pts) {
      final b = ((p[0] - rMin) / binW).floor().clamp(0, nb - 1);
      sh[b] += p[1]; st[b] += p[2]; if (p[3] >= 0) so[b] += p[3]; sc[b]++;
    }
    final rpmA = <double>[], hpA = <double>[], tqA = <double>[], o2A = <double>[];
    for (int b = 0; b < nb; b++) {
      if (sc[b] == 0) continue;
      rpmA.add(rMin + (b + 0.5) * binW);
      hpA.add(sh[b] / sc[b]); tqA.add(st[b] / sc[b]); o2A.add(so[b] / sc[b]);
    }
    if (rpmA.length < 4) return null;
    // เรียบอีกชั้น (3 จุด)
    List<double> sm(List<double> a) {
      final r = List<double>.filled(a.length, 0);
      for (int i = 0; i < a.length; i++) {
        double s = 0; int cc = 0;
        for (int j = i - 1; j <= i + 1; j++) if (j >= 0 && j < a.length) { s += a[j]; cc++; }
        r[i] = s / cc;
      }
      return r;
    }
    final hpS = sm(hpA), tqS = sm(tqA);
    double ph = 0, phr = 0, pt = 0, ptr = 0;
    for (int i = 0; i < rpmA.length; i++) {
      if (hpS[i] > ph) { ph = hpS[i]; phr = rpmA[i]; }
      if (tqS[i] > pt) { pt = tqS[i]; ptr = rpmA[i]; }
    }
    return DynoRun(rpmA, hpS, tqS, o2A, ph, phr, pt, ptr, weight, DateTime.now().millisecondsSinceEpoch);
  }

  void _saveRun() {
    if (_run == null) return;
    setState(() {
      _saved.insert(0, _run!);
      if (_saved.length > 6) _saved = _saved.sublist(0, 6);
    });
    _save();
  }

  @override
  Widget build(BuildContext context) {
    final th = Cfg.i.t;
    final k = kDynoKinds[kind];
    return Padding(
      padding: const EdgeInsets.all(8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        // แถวตั้งค่า: ชนิดรถ + น้ำหนัก
        FxPanel(col: th.c, glow: 0.35, padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8), child: Row(children: [
          const Icon(Icons.speed, color: Colors.white70, size: 18),
          const SizedBox(width: 6),
          const Text('DYNO', style: TextStyle(fontFamily: kFont, fontSize: 14, color: Colors.white)),
          const SizedBox(width: 12),
          Expanded(child: SingleChildScrollView(scrollDirection: Axis.horizontal, child: Row(children: [
            for (int i = 0; i < kDynoKinds.length; i++) ...[
              GestureDetector(
                onTap: recording ? null : () { setState(() { kind = i; weight = kDynoKinds[i].weight; }); _save(); },
                child: Container(
                  margin: const EdgeInsets.only(right: 6),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: i == kind ? th.c.withOpacity(0.25) : Colors.black38,
                    border: Border.all(color: i == kind ? th.c : Colors.white24, width: i == kind ? 1.5 : 1),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(kDynoKinds[i].name, style: const TextStyle(fontSize: 12, color: Colors.white)),
                ),
              ),
            ],
          ]))),
          const SizedBox(width: 8),
          // น้ำหนักรวม (รถ+คน)
          GestureDetector(
            onTap: recording ? null : () => _editWeight(th),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(border: Border.all(color: th.c, width: 1.2), borderRadius: BorderRadius.circular(8)),
              child: Text('${weight.round()} กก.', style: TextStyle(fontFamily: kFont, fontSize: 12, color: th.c)),
            ),
          ),
        ])),
        const SizedBox(height: 6),

        // กราฟ
        Expanded(child: FxPanel(col: th.c, glow: 0.35, padding: const EdgeInsets.all(10), child: LayoutBuilder(builder: (_, bc) {
          return CustomPaint(
            size: Size(bc.maxWidth, bc.maxHeight),
            painter: _DynoPainter(
              run: _run,
              cmp: (_cmp >= 0 && _cmp < _saved.length) ? _saved[_cmp] : null,
              hpCol: th.c, tqCol: kAmber,
              recording: recording, liveRpm: _liveRpm,
            ),
          );
        }))),
        const SizedBox(height: 6),

        // สถานะ + ปุ่ม
        if (msg.isNotEmpty) Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Text(msg, style: TextStyle(fontSize: 12, color: _run != null ? th.c : Colors.white70)),
        ),
        Row(children: [
          Expanded(flex: 2, child: GestureDetector(
            onTap: recording ? _stop : _start,
            child: Container(
              height: 46, alignment: Alignment.center,
              decoration: BoxDecoration(
                color: (recording ? kBad : th.c).withOpacity(0.25),
                border: Border.all(color: recording ? kBad : th.c, width: 1.6),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(recording ? 'หยุด' : 'เริ่มลากรอบ', style: const TextStyle(fontFamily: kFont, fontSize: 15, color: Colors.white)),
            ),
          )),
          const SizedBox(width: 8),
          Expanded(child: GestureDetector(
            onTap: _run == null ? null : _saveRun,
            child: Opacity(opacity: _run == null ? 0.4 : 1, child: Container(
              height: 46, alignment: Alignment.center,
              decoration: BoxDecoration(border: Border.all(color: Colors.white54, width: 1.3), borderRadius: BorderRadius.circular(10)),
              child: const Text('บันทึกรัน', style: TextStyle(fontFamily: kFont, fontSize: 12, color: Colors.white)),
            )),
          )),
          const SizedBox(width: 8),
          Expanded(child: GestureDetector(
            onTap: _saved.isEmpty ? null : () => setState(() => _cmp = _cmp + 1 >= _saved.length ? -1 : _cmp + 1),
            child: Opacity(opacity: _saved.isEmpty ? 0.4 : 1, child: Container(
              height: 46, alignment: Alignment.center,
              decoration: BoxDecoration(
                color: _cmp >= 0 ? Colors.white12 : Colors.transparent,
                border: Border.all(color: Colors.white54, width: 1.3), borderRadius: BorderRadius.circular(10)),
              child: Text(_cmp >= 0 ? 'เทียบ #${_cmp + 1}' : 'เทียบรัน', style: const TextStyle(fontFamily: kFont, fontSize: 12, color: Colors.white)),
            )),
          )),
        ]),
      ]),
    );
  }

  Future<void> _editWeight(AppTheme th) async {
    final ctl = TextEditingController(text: weight.round().toString());
    final v = await showDialog<double>(
      context: context,
      builder: (dc) => AlertDialog(
        backgroundColor: const Color(0xFF10151C),
        title: const Text('น้ำหนักรวม รถ + คนขี่ (กก.)', style: TextStyle(color: Colors.white, fontSize: 15)),
        content: TextField(
          controller: ctl, keyboardType: TextInputType.number, autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: const InputDecoration(hintText: 'เช่น 180', hintStyle: TextStyle(color: Colors.white38)),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dc), child: const Text('ยกเลิก')),
          TextButton(onPressed: () => Navigator.pop(dc, double.tryParse(ctl.text)), child: Text('ตกลง', style: TextStyle(color: th.c))),
        ],
      ),
    );
    if (v != null && v > 40 && v < 800) { setState(() => weight = v); _save(); }
  }
}

// วาดกราฟไดโน่: HP + Torque เทียบ RPM + แถบ บาง/หนา จาก O2
class _DynoPainter extends CustomPainter {
  final DynoRun? run, cmp;
  final Color hpCol, tqCol;
  final bool recording;
  final double liveRpm;
  _DynoPainter({required this.run, required this.cmp, required this.hpCol, required this.tqCol, required this.recording, required this.liveRpm});

  @override
  void paint(Canvas cv, Size s) {
    final bg = Paint()..color = Colors.black.withOpacity(0.25);
    cv.drawRect(Offset.zero & s, bg);
    const padL = 34.0, padR = 34.0, padT = 14.0, padB = 26.0;
    final gw = s.width - padL - padR, gh = s.height - padT - padB;
    final grid = Paint()..color = Colors.white12..strokeWidth = 1;
    for (int i = 0; i <= 4; i++) {
      final y = padT + gh * i / 4;
      cv.drawLine(Offset(padL, y), Offset(padL + gw, y), grid);
    }

    if (run == null) {
      final tp = TextPainter(
        text: TextSpan(text: recording ? 'กำลังลากรอบ…\nRPM ${liveRpm.round()}' : 'ยังไม่มีผล — กดเริ่มลากรอบ\nเปิดคันเร่งสุดในเกียร์เดียว', style: const TextStyle(color: Colors.white54, fontSize: 13, height: 1.4)),
        textAlign: TextAlign.center, textDirection: TextDirection.ltr,
      )..layout(maxWidth: gw);
      tp.paint(cv, Offset(padL + (gw - tp.width) / 2, padT + gh / 2 - tp.height / 2));
      return;
    }

    final r = run!;
    double rMin = r.rpm.first, rMax = r.rpm.last, hMax = r.peakHp, tMax = r.peakTq;
    if (cmp != null) {
      rMin = math.min(rMin, cmp!.rpm.first); rMax = math.max(rMax, cmp!.rpm.last);
      hMax = math.max(hMax, cmp!.peakHp); tMax = math.max(tMax, cmp!.peakTq);
    }
    hMax *= 1.15; tMax *= 1.15;
    if (rMax - rMin < 500) rMax = rMin + 500;

    double xx(double rpm) => padL + gw * (rpm - rMin) / (rMax - rMin);
    double yh(double hp) => padT + gh * (1 - hp / hMax);
    double yt(double tq) => padT + gh * (1 - tq / tMax);

    // เส้นแกน RPM (ล่าง)
    final axTp = TextPainter(textDirection: TextDirection.ltr);
    for (int i = 0; i <= 4; i++) {
      final rpm = rMin + (rMax - rMin) * i / 4;
      final x = padL + gw * i / 4;
      axTp.text = TextSpan(text: '${(rpm / 1000).toStringAsFixed(1)}k', style: const TextStyle(color: Colors.white38, fontSize: 9));
      axTp.layout(); axTp.paint(cv, Offset(x - axTp.width / 2, padT + gh + 5));
    }
    // ป้ายแกน HP (ซ้าย) / Torque (ขวา)
    void sideLabel(String t, Color col, double x) {
      axTp.text = TextSpan(text: t, style: TextStyle(color: col, fontSize: 9, fontFamily: kFont));
      axTp.layout(); axTp.paint(cv, Offset(x, padT - 12));
    }
    sideLabel('HP', hpCol, padL - 20);
    sideLabel('N·m', tqCol, padL + gw - 8);

    void curve(List<double> rpm, List<double> val, double Function(double) ymap, Color col, bool dash) {
      final p = Paint()..color = col..strokeWidth = 2.2..style = PaintingStyle.stroke..strokeJoin = StrokeJoin.round;
      final path = Path();
      for (int i = 0; i < rpm.length; i++) {
        final x = xx(rpm[i]), y = ymap(val[i]);
        if (i == 0) path.moveTo(x, y); else path.lineTo(x, y);
      }
      if (dash) {
        final dashed = Path();
        final metrics = path.computeMetrics();
        for (final m in metrics) {
          double d = 0;
          while (d < m.length) { dashed.addPath(m.extractPath(d, math.min(d + 6, m.length)), Offset.zero); d += 11; }
        }
        cv.drawPath(dashed, p);
      } else {
        cv.drawPath(path, p);
      }
    }

    // รันที่เอามาเทียบ (เส้นประจางๆ)
    if (cmp != null) {
      curve(cmp!.rpm, cmp!.hp, yh, hpCol.withOpacity(0.45), true);
      curve(cmp!.rpm, cmp!.tq, yt, tqCol.withOpacity(0.45), true);
    }
    // แถบ บาง/หนา จาก O2 (ล่างสุดของกราฟ)
    for (int i = 0; i < r.rpm.length - 1; i++) {
      final o = r.o2[i];
      Color c;
      if (o <= 0) continue;
      if (o >= 0.6) c = kBad;        // หนา (rich)
      else if (o >= 0.35) c = kGreen; // พอดี
      else c = kAmber;               // บาง (lean)
      final x1 = xx(r.rpm[i]), x2 = xx(r.rpm[i + 1]);
      cv.drawRect(Rect.fromLTRB(x1, padT + gh + 1, x2, padT + gh + 4), Paint()..color = c.withOpacity(0.9));
    }
    // เส้นหลัก
    curve(r.rpm, r.tq, yt, tqCol, false);
    curve(r.rpm, r.hp, yh, hpCol, false);

    // จุดพีค + ตัวเลข
    void peak(double rpm, double val, double Function(double) ymap, Color col, String txt) {
      final x = xx(rpm), y = ymap(val);
      cv.drawCircle(Offset(x, y), 3.5, Paint()..color = col);
      final tp = TextPainter(text: TextSpan(text: txt, style: TextStyle(color: col, fontSize: 11, fontFamily: kFont)), textDirection: TextDirection.ltr)..layout();
      double tx = x - tp.width / 2; tx = tx.clamp(padL, padL + gw - tp.width);
      tp.paint(cv, Offset(tx, (y - 16).clamp(padT, padT + gh)));
    }
    peak(r.peakTqRpm, r.peakTq, yt, tqCol, '${r.peakTq.toStringAsFixed(0)} N·m');
    peak(r.peakHpRpm, r.peakHp, yh, hpCol, '${r.peakHp.toStringAsFixed(1)} HP');
  }

  @override
  bool shouldRepaint(covariant _DynoPainter old) =>
      old.run != run || old.cmp != cmp || old.recording != recording || old.liveRpm != liveRpm;
}

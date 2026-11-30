part of 'main.dart';

// ===================== หน้า DYNO เต็มจอ (ไดโน่เทียม อัตโนมัติ) =====================
// - พื้นดำล้วน หน้าตาแบบโปรแกรมไดโน่
// - ไม่มีปุ่มเริ่ม/หยุด ไม่มีตั้งค่า : อ่านจาก TPS + RPM เอง
//   เหยียบคันเร่งจน TPS สูง + รอบขึ้น = เริ่มจับ ; ปล่อยคันเร่ง TPS ต่ำ + รอบตก = จบรัน
// - หลายรันทับกันมีสีแยก + สลับแกน ความเร็ว/เวลา/RPM + สรุป Max Power/Torque
// - คำนวณ HP/Torque จากความเร่งจริง + GPS ปรับสเกล (ค่าเริ่มต้นสกูตเตอร์)

const List<Color> kRunColors = [
  Color(0xFFFF4D4D), Color(0xFF3CFF8A), Color(0xFF35C5FF), Color(0xFFFFB020), Color(0xFFB98CFF), Color(0xFFFFFFFF),
];
// ค่าเริ่มต้นฟิสิกส์ (ไม่ต้องตั้งค่า) — โปรไฟล์สกูตเตอร์ + น้ำหนักรวมรถ+คน
const double _kCda = 0.55, _kCrr = 0.018, _kLoss = 0.14, _kWeight = 185;

enum DynoAxis { rpm, speed, time }

class DynoRun {
  final List<double> t, rpm, spd, hp, tq, o2;
  final double peakHp, peakHpRpm, peakTq, peakTqRpm;
  final int ms;
  int colorIdx;
  bool vis;
  DynoRun(this.t, this.rpm, this.spd, this.hp, this.tq, this.o2,
      this.peakHp, this.peakHpRpm, this.peakTq, this.peakTqRpm, this.ms,
      {this.colorIdx = 0, this.vis = true});

  Map<String, dynamic> toJson() => {
        't': t.map((e) => (e * 100).round()).toList(),
        'r': rpm.map((e) => e.round()).toList(),
        's': spd.map((e) => (e * 10).round()).toList(),
        'h': hp.map((e) => (e * 10).round()).toList(),
        'q': tq.map((e) => (e * 10).round()).toList(),
        'o': o2.map((e) => (e * 100).round()).toList(),
        'ph': peakHp, 'phr': peakHpRpm, 'pt': peakTq, 'ptr': peakTqRpm, 'ms': ms, 'ci': colorIdx,
      };
  static DynoRun fromJson(Map<String, dynamic> j) {
    List<double> a(String k, double d) => [for (final e in (j[k] as List? ?? [])) (e as num).toDouble() / d];
    return DynoRun(a('t', 100), a('r', 1), a('s', 10), a('h', 10), a('q', 10), a('o', 100),
        (j['ph'] as num).toDouble(), (j['phr'] as num).toDouble(), (j['pt'] as num).toDouble(), (j['ptr'] as num).toDouble(),
        (j['ms'] as num?)?.toInt() ?? 0, colorIdx: (j['ci'] as num?)?.toInt() ?? 0);
  }
}

class DynoScreen extends StatefulWidget {
  final GaugeController c;
  const DynoScreen({super.key, required this.c});
  @override
  State<DynoScreen> createState() => _DynoScreenState();
}

class _DynoScreenState extends State<DynoScreen> {
  GaugeController get c => widget.c;
  Timer? _tick;
  DynoAxis axis = DynoAxis.rpm;
  List<DynoRun> _runs = [];

  // สถานะจับรันอัตโนมัติ
  bool _rec = false;
  final List<List<double>> _buf = []; // [t, rpm, vKmh(-1), o2v(-1)]
  int _t0 = 0;
  double _rpmPeak = 0, _kRoll = 0;
  final List<List<double>> _hist = []; // [tMs, rpm] ย้อนหลังสั้นๆ ไว้หาความชันรอบ
  String _status = '';

  // ค่าสด
  double _liveRpm = 0, _liveSpd = 0, _liveHp = 0, _liveTq = 0, _liveTps = 0, _liveO2 = -1;
  int _uiDiv = 0;

  @override
  void initState() {
    super.initState();
    _load();
    _tick = Timer.periodic(const Duration(milliseconds: 30), (_) => _poll());
  }

  @override
  void dispose() { _tick?.cancel(); super.dispose(); }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString('dynoRuns');
    if (raw != null) {
      try {
        _runs = (jsonDecode(raw) as List).map((e) => DynoRun.fromJson(e as Map<String, dynamic>))
            .where((r) => r.rpm.isNotEmpty && r.t.length == r.rpm.length && r.spd.length == r.rpm.length && r.hp.length == r.rpm.length && r.tq.length == r.rpm.length && r.o2.length == r.rpm.length)
            .toList();
      } catch (_) {}
    }
    if (mounted) setState(() {});
  }

  Future<void> _persist() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('dynoRuns', jsonEncode(_runs.map((e) => e.toJson()).toList()));
  }

  double _slopeRpm() {
    final n = _hist.length;
    if (n < 4) return 0;
    double sx = 0, sy = 0, sxx = 0, sxy = 0; int m = 0;
    final t0 = _hist.first[0];
    for (final h in _hist) { final x = (h[0] - t0) / 1000.0, y = h[1]; sx += x; sy += y; sxx += x * x; sxy += x * y; m++; }
    final den = m * sxx - sx * sx;
    if (den.abs() < 1e-6) return 0;
    return (m * sxy - sx * sy) / den; // รอบ/วินาที
  }

  void _poll() {
    final live = c.ecuLive || c.demo;
    final rpm = live ? c.t.rpm : null;
    if (rpm == null) { if (_rec) _finish(); return; }
    final now = DateTime.now().millisecondsSinceEpoch;
    final tps = c.demo ? (c.t.tps ?? 0) : (c.t.tps ?? -1);
    final v = c.demo ? (c.t.speed ?? -1) : (c.gpsOk ? (c.gpsSpeed ?? -1) : -1);
    final o2 = c.t.o2v ?? -1;

    _hist.add([now.toDouble(), rpm]);
    while (_hist.length > 2 && now - _hist.first[0] > 500) _hist.removeAt(0);
    final dR = _slopeRpm();

    _liveRpm = rpm; _liveSpd = v > 0 ? v.toDouble() : 0; _liveTps = tps > 0 ? tps.toDouble() : 0; _liveO2 = o2.toDouble();
    if (v > 8 && rpm > 1500) { final k = (v / 3.6) / rpm; _kRoll = _kRoll == 0 ? k : _kRoll * 0.9 + k * 0.1; }
    // HP/Torque สด
    if (_kRoll > 0) {
      final vv = _kRoll * rpm, aa = _kRoll * dR;
      if (aa > 0) { final f = _kWeight * aa + 0.5 * 1.18 * _kCda * vv * vv + _kCrr * _kWeight * 9.81; _liveHp = (f * vv / (1 - _kLoss)) / 745.7; }
      else _liveHp = 0;
      _liveTq = (_liveHp > 0 && rpm > 500) ? _liveHp * 745.7 / (rpm * 0.10472) : 0;
    }

    final hiThrottle = tps < 0 ? (dR > 180 && rpm > 2500) : (tps >= 65); // ไม่มี TPS -> ใช้รอบพุ่งแทน
    if (!_rec) {
      // เริ่มจับ: คันเร่งสูง + รอบกำลังขึ้น
      if (hiThrottle && dR > 100 && rpm > 1800) {
        _rec = true; _buf.clear(); _t0 = now; _rpmPeak = rpm; _status = '● กำลังจับรัน';
        _buf.add([0, rpm, v.toDouble(), o2.toDouble()]);
      }
    } else {
      _buf.add([(now - _t0) / 1000.0, rpm, v.toDouble(), o2.toDouble()]);
      if (rpm > _rpmPeak) _rpmPeak = rpm;
      final lowThrottle = tps < 0 ? false : (tps <= 12);
      final falling = rpm < _rpmPeak - 350 && dR < -80;
      final tooLong = (now - _t0) > 12000;
      if (lowThrottle || falling || tooLong) _finish();
    }

    _uiDiv++;
    if (mounted && (_rec ? _uiDiv % 2 == 0 : _uiDiv % 3 == 0)) setState(() {});
  }

  void _finish() {
    _rec = false;
    final run = _compute();
    if (run != null) {
      run.colorIdx = _runs.length % kRunColors.length;
      setState(() { _runs.insert(0, run); if (_runs.length > 6) _runs = _runs.sublist(0, 6); _status = 'จบรัน · ${run.peakHp.toStringAsFixed(1)} HP @ ${run.peakHpRpm.round()}'; });
      _persist();
    } else {
      setState(() => _status = 'รันไม่สมบูรณ์ (ต้องมี GPS + ลากเกียร์เดียวรอบขึ้นต่อเนื่อง)');
    }
    _buf.clear();
  }

  double _median(List<double> a) { if (a.isEmpty) return 0; final b = [...a]..sort(); return b[b.length ~/ 2]; }

  DynoRun? _compute() {
    if (_buf.length < 25) return null;
    const g = 9.81; double rho = 1.18;
    final iat = c.t.iat;
    if (iat != null && iat > -20 && iat < 80) rho = 1.225 * (288.15 / (273.15 + iat));
    final ratios = <double>[];
    for (final s in _buf) { if (s[2] > 8 && s[1] > 1500) ratios.add((s[2] / 3.6) / s[1]); }
    if (ratios.length < 5) return null;
    final kScale = _median(ratios);

    final n = _buf.length;
    final tm = [for (final s in _buf) s[0]];
    final rp = [for (final s in _buf) s[1]];
    final o2 = [for (final s in _buf) s[3]];
    final rs = List<double>.filled(n, 0);
    for (int i = 0; i < n; i++) { double sum = 0; int cnt = 0; for (int j = i - 3; j <= i + 3; j++) if (j >= 0 && j < n) { sum += rp[j]; cnt++; } rs[i] = sum / cnt; }
    int bs = 0, bl = 0, cs = 0, cl = 0;
    for (int i = 1; i < n; i++) { if (rs[i] > rs[i - 1] - 20) { if (cl == 0) cs = i - 1; cl++; if (cl > bl) { bl = cl; bs = cs; } } else cl = 0; }
    final i0 = bs, i1 = (bs + bl).clamp(0, n - 1);
    if (i1 - i0 < 12) return null;
    if (rs[i1] - rs[i0] < 1000) return null;

    final pts = <List<double>>[];
    final tStart = tm[i0];
    for (int i = i0; i <= i1; i++) {
      double sx = 0, sy = 0, sxx = 0, sxy = 0; int m = 0;
      for (int j = i - 6; j <= i + 6; j++) { if (j < i0 || j > i1) continue; final x = tm[j] - tm[i], y = rs[j]; sx += x; sy += y; sxx += x * x; sxy += x * y; m++; }
      final den = m * sxx - sx * sx;
      if (m < 4 || den.abs() < 1e-6) continue;
      final dRpm = (m * sxy - sx * sy) / den;
      if (dRpm <= 5) continue;
      final rpm = rs[i], vel = kScale * rpm, a = kScale * dRpm;
      if (vel < 2) continue;
      final f = _kWeight * a + 0.5 * rho * _kCda * vel * vel + _kCrr * _kWeight * g;
      final pCrank = (f * vel) / (1 - _kLoss);
      final hp = pCrank / 745.7;
      if (hp <= 0 || hp > 500) continue;
      pts.add([tm[i] - tStart, rpm, vel * 3.6, hp, pCrank / (rpm * 0.10472), o2[i]]);
    }
    if (pts.length < 10) return null;
    List<double> col(int idx) => [for (final p in pts) p[idx]];
    List<double> sm(List<double> a) { final r = List<double>.filled(a.length, 0); for (int i = 0; i < a.length; i++) { double s = 0; int cc = 0; for (int j = i - 2; j <= i + 2; j++) if (j >= 0 && j < a.length) { s += a[j]; cc++; } r[i] = s / cc; } return r; }
    final hpS = sm(col(3)), tqS = sm(col(4));
    final tA = col(0), rA = col(1), sA = col(2), oA = col(5);
    List<double> ds(List<double> a) { if (a.length <= 110) return a; final r = <double>[]; final step = a.length / 110.0; for (double x = 0; x < a.length; x += step) r.add(a[x.floor()]); return r; }
    final T = ds(tA), R = ds(rA), S = ds(sA), H = ds(hpS), Q = ds(tqS), O = ds(oA);
    double ph = 0, phr = 0, pt = 0, ptr = 0;
    for (int i = 0; i < R.length; i++) { if (H[i] > ph) { ph = H[i]; phr = R[i]; } if (Q[i] > pt) { pt = Q[i]; ptr = R[i]; } }
    return DynoRun(T, R, S, H, Q, O, ph, phr, pt, ptr, DateTime.now().millisecondsSinceEpoch);
  }

  List<DynoRun> get _shown => [for (final r in _runs) if (r.vis) r];

  @override
  Widget build(BuildContext context) {
    final th = Cfg.i.t;
    final connected = c.ecuLive || c.demo;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Row(children: [
          // ---- คอลัมน์ซ้าย: ปุ่มกลับ + ค่าสด ----
          Container(
            width: 92,
            color: Colors.black,
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              GestureDetector(
                onTap: () => Navigator.of(context).pop(),
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 7),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(border: Border.all(color: th.c, width: 1.3), borderRadius: BorderRadius.circular(7)),
                  child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [Icon(Icons.arrow_back, size: 15, color: th.c), const SizedBox(width: 3), Text('กลับ', style: TextStyle(fontFamily: kFont, fontSize: 11, color: th.c))]),
                ),
              ),
              const SizedBox(height: 10),
              _readout('RPM', _liveRpm.round().toString(), const Color(0xFFFFB020)),
              _readout('SPEED', _liveSpd.round().toString(), const Color(0xFF35C5FF)),
              _readout('HP', _liveHp.toStringAsFixed(1), const Color(0xFF3CFF8A)),
              _readout('TORQUE', _liveTq.toStringAsFixed(0), Colors.white),
              _readout('TPS %', _liveTps.round().toString(), const Color(0xFFFF8A3A)),
              _readoutAfr(),
            ]),
          ),

          // ---- กลาง: กราฟ + แกน + สรุป ----
          Expanded(child: Column(children: [
            Expanded(child: CustomPaint(
              size: Size.infinite,
              painter: _DynoPainter(
                runs: _shown, axis: axis, rec: _rec, recRpm: _liveRpm,
                emptyMsg: _runs.isEmpty && !_rec
                    ? (connected ? 'เหยียบคันเร่งสุดในเกียร์เดียว รอบขึ้น = เริ่มวัดเอง\nปล่อยคันเร่ง = จบรัน' : 'ยังไม่ได้เชื่อมต่อเกจ/กล่อง')
                    : null,
              ),
            )),
            // แถวล่าง: แกน X + สถานะ + สรุปรัน
            Container(
              color: Colors.black,
              padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                _axisBtn('ความเร็ว', DynoAxis.speed, th), const SizedBox(width: 5),
                _axisBtn('เวลา', DynoAxis.time, th), const SizedBox(width: 5),
                _axisBtn('RPM', DynoAxis.rpm, th),
                const SizedBox(width: 12),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                  if (_status.isNotEmpty) Text(_status, style: TextStyle(fontSize: 10, color: _rec ? const Color(0xFFFF4D4D) : Colors.white54)),
                  for (int i = 0; i < _shown.length && i < 3; i++)
                    Text('RUN ${_runs.indexOf(_shown[i]) + 1}  ${_shown[i].peakHp.toStringAsFixed(1)}HP@${_shown[i].peakHpRpm.round()}   ${_shown[i].peakTq.toStringAsFixed(0)}Nm@${_shown[i].peakTqRpm.round()}',
                        style: TextStyle(fontSize: 10, color: kRunColors[_shown[i].colorIdx % kRunColors.length])),
                ])),
              ]),
            ),
          ])),

          // ---- คอลัมน์ขวา: รายการรัน ----
          Container(
            width: 84,
            color: Colors.black,
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              const Text('RUNS', style: TextStyle(fontFamily: kFont, fontSize: 10, color: Colors.white54), textAlign: TextAlign.center),
              const SizedBox(height: 6),
              Expanded(child: ListView(children: [
                for (int i = 0; i < _runs.length; i++) _runBtn(i),
              ])),
              if (_runs.isNotEmpty)
                GestureDetector(
                  onTap: () { setState(() => _runs.clear()); _persist(); },
                  child: Container(
                    margin: const EdgeInsets.only(top: 4), padding: const EdgeInsets.symmetric(vertical: 6), alignment: Alignment.center,
                    decoration: BoxDecoration(border: Border.all(color: Colors.white24, width: 1), borderRadius: BorderRadius.circular(6)),
                    child: const Text('ล้างทั้งหมด', style: TextStyle(fontSize: 10, color: Colors.white54)),
                  ),
                ),
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _readout(String label, String val, Color col) => Padding(
        padding: const EdgeInsets.only(bottom: 7),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
            decoration: BoxDecoration(color: col.withOpacity(0.9), borderRadius: BorderRadius.circular(3)),
            child: Text(label, style: const TextStyle(fontFamily: kFont, fontSize: 8, color: Colors.black)),
          ),
          const SizedBox(height: 2),
          Text(val, style: const TextStyle(fontFamily: kFont, fontSize: 19, color: Colors.white, height: 1.0)),
        ]),
      );

  Widget _readoutAfr() {
    final o = _liveO2;
    String w; Color col;
    if (o < 0) { w = '--'; col = Colors.white38; }
    else if (o >= 0.6) { w = 'หนา'; col = const Color(0xFFFF4D4D); }
    else if (o >= 0.35) { w = 'พอดี'; col = const Color(0xFF3CFF8A); }
    else { w = 'บาง'; col = const Color(0xFFFFB020); }
    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
          decoration: BoxDecoration(color: const Color(0xFFB98CFF).withOpacity(0.9), borderRadius: BorderRadius.circular(3)),
          child: const Text('AFR (O2)', style: TextStyle(fontFamily: kFont, fontSize: 8, color: Colors.black)),
        ),
        const SizedBox(height: 2),
        Text(w, style: TextStyle(fontFamily: kFont, fontSize: 17, color: col, height: 1.0)),
      ]),
    );
  }

  Widget _axisBtn(String label, DynoAxis a, AppTheme th) => GestureDetector(
        onTap: () => setState(() => axis = a),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
          decoration: BoxDecoration(
            color: axis == a ? const Color(0xFFFFB020) : Colors.black,
            border: Border.all(color: axis == a ? const Color(0xFFFFB020) : Colors.white24, width: 1.2),
            borderRadius: BorderRadius.circular(6)),
          child: Text(label, style: TextStyle(fontFamily: kFont, fontSize: 11, color: axis == a ? Colors.black : Colors.white60)),
        ),
      );

  Widget _runBtn(int i) {
    final r = _runs[i];
    final col = kRunColors[r.colorIdx % kRunColors.length];
    return Padding(padding: const EdgeInsets.only(bottom: 5), child: GestureDetector(
      onTap: () => setState(() => r.vis = !r.vis),
      onLongPress: () { setState(() => _runs.removeAt(i)); _persist(); },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        decoration: BoxDecoration(
          color: r.vis ? col.withOpacity(0.16) : Colors.black,
          border: Border.all(color: r.vis ? col : Colors.white24, width: 1.4), borderRadius: BorderRadius.circular(6)),
        child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          Container(width: 8, height: 8, decoration: BoxDecoration(color: r.vis ? col : Colors.white24, shape: BoxShape.circle)),
          const SizedBox(width: 5),
          Text('RUN ${i + 1}', style: TextStyle(fontFamily: kFont, fontSize: 11, color: r.vis ? Colors.white : Colors.white38)),
        ]),
      ),
    ));
  }
}

// ====== วาดกราฟไดโน่ พื้นดำ : HP (เส้นหนา สีรัน) + Torque (เส้นบาง ขาว/สีรันจาง) ======
class _DynoPainter extends CustomPainter {
  final List<DynoRun> runs;
  final DynoAxis axis;
  final bool rec;
  final double recRpm;
  final String? emptyMsg;
  _DynoPainter({required this.runs, required this.axis, required this.rec, required this.recRpm, required this.emptyMsg});

  double _ax(DynoRun r, int i) => switch (axis) { DynoAxis.rpm => r.rpm[i], DynoAxis.speed => r.spd[i], DynoAxis.time => r.t[i] };

  @override
  void paint(Canvas cv, Size s) {
    cv.drawRect(Offset.zero & s, Paint()..color = Colors.black);
    const padL = 40.0, padR = 42.0, padT = 12.0, padB = 22.0;
    final gw = s.width - padL - padR, gh = s.height - padT - padB;
    final grid = Paint()..color = const Color(0x22FFFFFF)..strokeWidth = 1;
    for (int i = 0; i <= 5; i++) { final y = padT + gh * i / 5; cv.drawLine(Offset(padL, y), Offset(padL + gw, y), grid); }
    for (int i = 0; i <= 6; i++) { final x = padL + gw * i / 6; cv.drawLine(Offset(x, padT), Offset(x, padT + gh), grid); }
    // กรอบ
    cv.drawRect(Rect.fromLTWH(padL, padT, gw, gh), Paint()..color = const Color(0x55FFFFFF)..style = PaintingStyle.stroke..strokeWidth = 1);

    final tp = TextPainter(textDirection: TextDirection.ltr);
    if (runs.isEmpty && !rec) {
      tp.text = TextSpan(text: emptyMsg ?? '', style: const TextStyle(color: Colors.white38, fontSize: 13, height: 1.5));
      tp.textAlign = TextAlign.center; tp.layout(maxWidth: gw);
      tp.paint(cv, Offset(padL + (gw - tp.width) / 2, padT + gh / 2 - tp.height / 2));
      return;
    }

    double xMin = double.infinity, xMax = -double.infinity, hMax = 0, qMax = 0;
    for (final r in runs) {
      for (int i = 0; i < r.rpm.length; i++) { final x = _ax(r, i); if (x < xMin) xMin = x; if (x > xMax) xMax = x; }
      if (r.peakHp > hMax) hMax = r.peakHp; if (r.peakTq > qMax) qMax = r.peakTq;
    }
    if (!xMin.isFinite || xMax - xMin < 1) { xMin = 0; xMax = axis == DynoAxis.rpm ? 10000 : 1; }
    hMax = hMax < 1 ? 20 : hMax * 1.18;
    qMax = qMax < 1 ? 20 : qMax * 1.18;

    double xx(double v) => padL + gw * (v - xMin) / (xMax - xMin);
    double yh(double v) => padT + gh * (1 - v / hMax);
    double yq(double v) => padT + gh * (1 - v / qMax);

    // ป้ายแกน
    for (int i = 0; i <= 6; i++) {
      final v = xMin + (xMax - xMin) * i / 6, x = padL + gw * i / 6;
      final txt = axis == DynoAxis.rpm ? '${(v / 1000).toStringAsFixed(1)}k' : v.toStringAsFixed(axis == DynoAxis.time ? 1 : 0);
      tp.text = TextSpan(text: txt, style: const TextStyle(color: Colors.white54, fontSize: 9));
      tp.layout(); tp.paint(cv, Offset(x - tp.width / 2, padT + gh + 4));
    }
    for (int i = 0; i <= 5; i++) {
      final y = padT + gh * i / 5;
      tp.text = TextSpan(text: (hMax * (1 - i / 5)).toStringAsFixed(0), style: const TextStyle(color: Color(0xFF3CFF8A), fontSize: 8));
      tp.layout(); tp.paint(cv, Offset(padL - tp.width - 4, y - 5));
      tp.text = TextSpan(text: (qMax * (1 - i / 5)).toStringAsFixed(0), style: const TextStyle(color: Color(0x88FFFFFF), fontSize: 8));
      tp.layout(); tp.paint(cv, Offset(padL + gw + 5, y - 5));
    }
    tp.text = const TextSpan(text: 'HP', style: TextStyle(color: Color(0xFF3CFF8A), fontSize: 9, fontFamily: kFont));
    tp.layout(); tp.paint(cv, Offset(3, padT - 1));
    tp.text = const TextSpan(text: 'N·m', style: TextStyle(color: Colors.white54, fontSize: 9, fontFamily: kFont));
    tp.layout(); tp.paint(cv, Offset(padL + gw + 8, padT - 1));

    void curve(DynoRun r, List<double> val, double Function(double) ymap, Color col, double w) {
      final p = Paint()..color = col..strokeWidth = w..style = PaintingStyle.stroke..strokeJoin = StrokeJoin.round..strokeCap = StrokeCap.round;
      final path = Path(); bool st = false;
      for (int i = 0; i < r.rpm.length; i++) { final x = xx(_ax(r, i)), y = ymap(val[i]); if (!st) { path.moveTo(x, y); st = true; } else path.lineTo(x, y); }
      cv.drawPath(path, p);
    }
    for (final r in runs) {
      final col = kRunColors[r.colorIdx % kRunColors.length];
      curve(r, r.tq, yq, Colors.white.withOpacity(0.85), 1.6); // Torque = ขาว (เหมือนในรูป)
      curve(r, r.hp, yh, col, 2.6);                            // HP = สีรัน
    }
    for (final r in runs) {
      final col = kRunColors[r.colorIdx % kRunColors.length];
      int bi = 0; double bd = double.infinity;
      for (int i = 0; i < r.rpm.length; i++) { final d = (r.rpm[i] - r.peakHpRpm).abs(); if (d < bd) { bd = d; bi = i; } }
      cv.drawCircle(Offset(xx(_ax(r, bi)), yh(r.hp[bi])), 3, Paint()..color = col);
    }

    if (rec) {
      tp.text = const TextSpan(text: '● REC', style: TextStyle(color: Color(0xFFFF4D4D), fontSize: 12, fontFamily: kFont));
      tp.layout(); tp.paint(cv, Offset(padL + 6, padT + 4));
    }
  }

  @override
  bool shouldRepaint(covariant _DynoPainter old) => old.runs != runs || old.axis != axis || old.rec != rec || old.recRpm != recRpm;
}

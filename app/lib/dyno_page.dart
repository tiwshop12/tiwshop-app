part of 'main.dart';

// ===================== หน้า DYNO เต็มจอ (ไดโน่เทียม) =====================
// AUTO/MANUAL · เริ่ม-หยุดอัตโนมัติจาก RPM+TPS+GPS · หยุดเมื่อผ่อนคันเร่ง/เปลี่ยนเกียร์/GPS หลุด
// COMPARE หลายรันทับกัน · GPS QUALITY · VEHICLE PROFILE (น้ำหนัก+คาลิเบรต) · DATA LOGGER (export CSV)

const List<Color> kRunColors = [
  Color(0xFFFF4D4D), Color(0xFF3CFF8A), Color(0xFF35C5FF), Color(0xFFFFB020), Color(0xFFB98CFF), Color(0xFFFFFFFF),
];
const double _kCda = 0.55, _kCrr = 0.018, _kLoss = 0.14;

enum DynoAxis { rpm, speed, time }

class DynoRun {
  // ช่องข้อมูล (ดาวน์แซมเปิลเท่ากันทุกช่อง) : t, rpm, spd, hp, tq + data logger: tps,map,inj,ign,ect,o2
  final List<double> t, rpm, spd, hp, tq, o2, tps, mapk, inj, ign, ect;
  final double peakHp, peakHpRpm, peakTq, peakTqRpm;
  final int ms;
  int colorIdx;
  bool vis;
  DynoRun(this.t, this.rpm, this.spd, this.hp, this.tq, this.o2, this.tps, this.mapk, this.inj, this.ign, this.ect,
      this.peakHp, this.peakHpRpm, this.peakTq, this.peakTqRpm, this.ms, {this.colorIdx = 0, this.vis = true});

  static List<int> _e(List<double> a, double m) => a.map((e) => e.isFinite ? (e * m).round() : -99999).toList();
  Map<String, dynamic> toJson() => {
        't': _e(t, 100), 'r': _e(rpm, 1), 's': _e(spd, 10), 'h': _e(hp, 10), 'q': _e(tq, 10), 'o': _e(o2, 100),
        'tp': _e(tps, 10), 'mp': _e(mapk, 10), 'ij': _e(inj, 100), 'ig': _e(ign, 10), 'ec': _e(ect, 10),
        'ph': peakHp, 'phr': peakHpRpm, 'pt': peakTq, 'ptr': peakTqRpm, 'ms': ms, 'ci': colorIdx,
      };
  static DynoRun fromJson(Map<String, dynamic> j) {
    List<double> a(String k, double d) => [for (final e in (j[k] as List? ?? [])) (e as num).toInt() == -99999 ? double.nan : (e as num).toDouble() / d];
    final r = a('r', 1);
    List<double> ax(String k, double d) { final v = a(k, d); return v.length == r.length ? v : List<double>.filled(r.length, double.nan); }
    return DynoRun(a('t', 100), r, a('s', 10), a('h', 10), a('q', 10), a('o', 100),
        ax('tp', 10), ax('mp', 10), ax('ij', 100), ax('ig', 10), ax('ec', 10),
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
  // เส้นที่เลือกโชว์บนกราฟ : 0=HP 1=TORQUE 2=RPM 3=SPEED 4=TPS 5=AFR(O2)  (ค่าเริ่มต้น HP+Torque)
  List<int> _chans = [0, 1];

  int _tab = 0;              // 0=แดชบอร์ด (ค่าสด) 1=กราฟ
  bool _auto = true;         // AUTO / MANUAL
  bool _rec = false;
  double _lastPeakHp = 0, _lastPeakTq = 0; // พีคของรันล่าสุด (โชว์บนแดชบอร์ด)
  final List<List<double>> _buf = []; // [t,rpm,v,o2,tps,map,inj,ign,ect]
  // บัฟเฟอร์เส้นสดระหว่าง REC (ให้เห็นกราฟก่อตัวแบบเรียลไทม์)
  final List<double> _lt = [], _lrpm = [], _lspd = [], _lhp = [], _ltq = [], _lo2 = [], _ltps = [];
  List<List<double>> _lastRaw = []; // บัฟเฟอร์ดิบรันล่าสุด (ไว้ export CSV วิเคราะห์)
  int _t0 = 0;
  double _rpmPeak = 0, _kRoll = 0;
  int _shiftCnt = 0;
  final List<List<double>> _hist = [];
  String _status = '';

  // VEHICLE PROFILE
  double _bikeKg = 115, _riderKg = 65, _cal = 1.0;
  double get _weight => _bikeKg + _riderKg;

  double _liveRpm = 0, _liveSpd = 0, _liveHp = 0, _liveTq = 0, _liveTps = 0, _liveO2 = -1;
  int _uiDiv = 0;

  @override
  void initState() { super.initState(); _load(); _tick = Timer.periodic(const Duration(milliseconds: 30), (_) => _poll()); }
  @override
  void dispose() { _tick?.cancel(); super.dispose(); }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    _auto = p.getBool('dynoAuto') ?? true;
    final ch = p.getStringList('dynoChans'); if (ch != null) _chans = ch.map(int.parse).toList();
    _bikeKg = p.getDouble('dynoBikeKg') ?? 115;
    _riderKg = p.getDouble('dynoRiderKg') ?? 65;
    _cal = p.getDouble('dynoCal') ?? 1.0;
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

  Future<void> _persistRuns() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('dynoRuns', jsonEncode(_runs.map((e) => e.toJson()).toList()));
  }
  Future<void> _persistCfg() async {
    final p = await SharedPreferences.getInstance();
    await p.setBool('dynoAuto', _auto);
    await p.setDouble('dynoBikeKg', _bikeKg); await p.setDouble('dynoRiderKg', _riderKg); await p.setDouble('dynoCal', _cal);
  }

  double _slopeRpm() {
    final n = _hist.length; if (n < 4) return 0;
    double sx = 0, sy = 0, sxx = 0, sxy = 0; int m = 0; final t0 = _hist.first[0];
    for (final h in _hist) { final x = (h[0] - t0) / 1000.0, y = h[1]; sx += x; sy += y; sxx += x * x; sxy += x * y; m++; }
    final den = m * sxx - sx * sx; if (den.abs() < 1e-6) return 0;
    return (m * sxy - sx * sy) / den;
  }

  double _d(double? v) => v ?? double.nan;

  void _poll() {
    final live = c.ecuLive || c.demo;
    final rpm = live ? c.t.rpm : null;
    if (rpm == null) { if (_rec) _finish(); return; }
    final now = DateTime.now().millisecondsSinceEpoch;
    final tps = c.demo ? (c.t.tps ?? 0) : (c.t.tps ?? -1);
    final v = c.demo ? (c.t.speed ?? -1) : (c.gpsOk ? (c.gpsSpeed ?? -1) : -1);
    final o2 = c.t.o2v ?? -1;
    final gpsOk = c.demo || c.gpsOk;

    _hist.add([now.toDouble(), rpm]);
    while (_hist.length > 2 && now - _hist.first[0] > 500) _hist.removeAt(0);
    final dR = _slopeRpm();

    _liveRpm = rpm; _liveSpd = v > 0 ? v.toDouble() : 0; _liveTps = tps > 0 ? tps.toDouble() : 0; _liveO2 = o2.toDouble();
    if (v > 8 && rpm > 1500) { final k = (v / 3.6) / rpm; _kRoll = _kRoll == 0 ? k : _kRoll * 0.9 + k * 0.1; }
    if (_kRoll > 0) {
      final vv = _kRoll * rpm, aa = _kRoll * dR;
      if (aa > 0) { final f = _weight * aa + 0.5 * 1.18 * _kCda * vv * vv + _kCrr * _weight * 9.81; _liveHp = (f * vv / (1 - _kLoss)) / 745.7 * _cal; } else { _liveHp = 0; }
      _liveTq = (_liveHp > 0 && rpm > 500) ? _liveHp * 745.7 / (rpm * 0.10472) : 0;
    }

    List<double> row() => [_rec ? (now - _t0) / 1000.0 : 0, rpm, v.toDouble(), o2.toDouble(), tps.toDouble(), _d(c.t.map), _d(c.t.inj), _d(c.t.ign), _d(c.t.ect)];

    if (!_rec) {
      if (_auto) {
        final hiThrottle = tps < 0 ? (dR > 180 && rpm > 2500) : (tps >= 65);
        final moving = c.demo ? true : (gpsOk && v > 5);     // เงื่อนไข GPS
        if (hiThrottle && dR > 100 && rpm > 1800 && moving) { _rec = true; _clearLive(); _shiftCnt = 0; _buf..clear()..add(row()); _t0 = now; _rpmPeak = rpm; _status = '● กำลังจับรัน'; }
      }
    } else {
      // ข้ามแพ็กเก็ตซ้ำ (ECU/GPS ส่งค่าเดิม) ไม่งั้นกราฟเป็นขั้นบันได
      if (_buf.isEmpty || _buf.last[1] != rpm || _buf.last[2] != v) _buf.add(row());
      if (rpm > _rpmPeak) _rpmPeak = rpm;
      // เก็บจุดเส้นสด (เฉพาะช่วงกำลังเร่ง HP>0) ให้กราฟวิ่งทันที
      if (_liveHp > 0 && rpm > 1500) {
        _lt.add((now - _t0) / 1000.0); _lrpm.add(rpm); _lspd.add(v > 0 ? v.toDouble() : 0); _lhp.add(_liveHp); _ltq.add(_liveTq); _lo2.add(o2.toDouble()); _ltps.add(tps > 0 ? tps.toDouble() : 0);
        if (_lrpm.length > 800) { for (final b in [_lt, _lrpm, _lspd, _lhp, _ltq, _lo2, _ltps]) b.removeAt(0); }
      }
      if (_auto) {
        final lowThrottle = tps >= 0 && tps <= 10;
        final falling = rpm < _rpmPeak - 700 && dR < -200;   // ตกจริงๆ ถึงหยุด (กันหยุดก่อนเวลา)
        final gpsLost = !c.demo && !gpsOk;                   // GPS หลุด
        // เปลี่ยนเกียร์: อัตราส่วน ความเร็ว/รอบ กระโดดแรง (เกณฑ์สูงขึ้น กัน GPS แกว่ง)
        bool shift = false;
        if (_kRoll > 0 && v > 15 && rpm > 2000) { final ir = (v / 3.6) / rpm; if ((ir - _kRoll).abs() / _kRoll > 0.35) { _shiftCnt++; } else { _shiftCnt = 0; } if (_shiftCnt >= 4) shift = true; }
        final tooLong = (now - _t0) > 20000;
        if (lowThrottle || falling || gpsLost || shift || tooLong) {
          _finish(reason: gpsLost ? 'GPS หลุด' : (shift ? 'เปลี่ยนเกียร์' : null));
        }
      }
    }

    _uiDiv++;
    if (mounted && (_rec ? _uiDiv % 2 == 0 : _uiDiv % 3 == 0)) setState(() {});
  }

  void _manualToggle() {
    if (_rec) { _finish(); }
    else {
      final rpm = (c.ecuLive || c.demo) ? c.t.rpm : null;
      if (rpm == null) { setState(() => _status = 'ต้องมีค่ารอบก่อน'); return; }
      _rec = true; _clearLive(); _shiftCnt = 0; _t0 = DateTime.now().millisecondsSinceEpoch; _rpmPeak = rpm; _buf.clear(); _status = '● กำลังจับรัน (MANUAL)';
      setState(() {});
    }
  }

  void _finish({String? reason}) {
    _rec = false;
    final run = _compute();
    if (run != null) {
      run.colorIdx = _runs.length % kRunColors.length;
      _lastPeakHp = run.peakHp; _lastPeakTq = run.peakTq;
      setState(() { _runs.insert(0, run); if (_runs.length > 6) _runs = _runs.sublist(0, 6); _status = 'จบรัน · ${run.peakHp.toStringAsFixed(1)} HP @ ${run.peakHpRpm.round()}'; });
      _persistRuns();
    } else {
      setState(() => _status = reason != null ? 'ยกเลิก ($reason)' : 'รันไม่สมบูรณ์ (ต้องมี GPS + ลากเกียร์เดียวรอบขึ้นต่อเนื่อง)');
    }
    _lastRaw = _buf.map((e) => List<double>.of(e)).toList();   // เก็บดิบไว้ export
    _buf.clear();
  }

  double _median(List<double> a) { if (a.isEmpty) return 0; final b = [...a]..sort(); return b[b.length ~/ 2]; }

  DynoRun? _compute() {
    if (_buf.length < 25) return null;
    const g = 9.81; double rho = 1.18;
    final iat = c.t.iat; if (iat != null && iat > -20 && iat < 80) rho = 1.225 * (288.15 / (273.15 + iat));
    final ratios = <double>[];
    for (final s in _buf) { if (s[2] > 8 && s[1] > 1500) ratios.add((s[2] / 3.6) / s[1]); }
    if (ratios.length < 5) return null;
    final kScale = _median(ratios);

    final n = _buf.length;
    final tm = [for (final s in _buf) s[0]];
    final rp = [for (final s in _buf) s[1]];

    // moving average ตามจำนวนจุด
    List<double> mav(List<double> a, int h) { final r = List<double>.filled(a.length, 0); for (int i = 0; i < a.length; i++) { double s = 0; int c = 0; for (int j = i - h; j <= i + h; j++) if (j >= 0 && j < a.length) { s += a[j]; c++; } r[i] = s / c; } return r; }
    // interp เชิงเส้น (xs เรียงจากน้อยไปมาก ช่วง lo..hi)
    double interp(double x, List<double> xs, List<double> ys, int lo, int hi) {
      if (x <= xs[lo]) return ys[lo]; if (x >= xs[hi]) return ys[hi];
      for (int k = lo; k < hi; k++) { if (x >= xs[k] && x <= xs[k + 1]) { final dx = xs[k + 1] - xs[k]; return dx.abs() < 1e-9 ? ys[k] : ys[k] + (ys[k + 1] - ys[k]) * (x - xs[k]) / dx; } }
      return ys[hi];
    }

    // 1) หา "ช่วงลากรอบ" = รอบขึ้นต่อเนื่องยาวสุด (จากรอบที่สมูทแล้ว)
    final rs0 = mav(rp, 3);
    int bs = 0, bl = 0, cs = 0, cl = 0;
    for (int i = 1; i < n; i++) { if (rs0[i] > rs0[i - 1] - 30) { if (cl == 0) cs = i - 1; cl++; if (cl > bl) { bl = cl; bs = cs; } } else cl = 0; }
    final i0 = bs, i1 = (bs + bl).clamp(0, n - 1);
    if (i1 - i0 < 10 || rs0[i1] - rs0[i0] < 800 || tm[i1] - tm[i0] < 1.0) return null;

    // 2) resample เป็นกริดเวลาเท่าๆ กัน 20Hz (กันข้อมูลมาไม่สม่ำเสมอ/เป็นสเต็ป)
    const dt = 0.05; final dur = tm[i1] - tm[i0]; final steps = (dur / dt).floor() + 1;
    List<double> colRaw(int idx) => [for (final s in _buf) s[idx]];
    final vp = colRaw(2), o2p = colRaw(3), tpsp = colRaw(4), mapp = colRaw(5), injp = colRaw(6), ignp = colRaw(7), ectp = colRaw(8);
    final gT = <double>[], gR = <double>[], gV = <double>[], gO = <double>[], gTp = <double>[], gMp = <double>[], gIj = <double>[], gIg = <double>[], gEc = <double>[];
    for (int s = 0; s < steps; s++) {
      final t = tm[i0] + s * dt;
      gT.add(s * dt); gR.add(interp(t, tm, rp, i0, i1)); gV.add(interp(t, tm, vp, i0, i1));
      gO.add(interp(t, tm, o2p, i0, i1)); gTp.add(interp(t, tm, tpsp, i0, i1)); gMp.add(interp(t, tm, mapp, i0, i1));
      gIj.add(interp(t, tm, injp, i0, i1)); gIg.add(interp(t, tm, ignp, i0, i1)); gEc.add(interp(t, tm, ectp, i0, i1));
    }
    // 3) สมูทรอบบนกริด แล้วค่อยหาความเร่ง (สำคัญ: ดิฟหลังสมูทเท่านั้น ไม่งั้นค่าพุ่งมั่ว)
    final gRs = mav(gR, 5);                    // ±0.25s
    final vPhys = [for (final r in gRs) kScale * r];   // m/s (ความเร็วจากรอบ×สเกล GPS)
    final aRaw = List<double>.filled(gRs.length, 0);
    for (int i = 0; i < gRs.length; i++) { final a = (i - 1).clamp(0, gRs.length - 1), b = (i + 1).clamp(0, gRs.length - 1); final dtt = gT[b] - gT[a]; aRaw[i] = dtt > 1e-6 ? (vPhys[b] - vPhys[a]) / dtt : 0; }
    final aS = mav(aRaw, 8);                   // ±0.4s

    final pts = <List<double>>[]; // [rpm,hp,tq,spd,t,o2,tps,map,inj,ign,ect]
    for (int i = 0; i < gRs.length; i++) {
      final rpm = gRs[i], vel = vPhys[i], a = aS[i];
      if (vel < 2 || a <= 0) continue;
      final f = _weight * a + 0.5 * rho * _kCda * vel * vel + _kCrr * _weight * g;
      final pc = (f * vel) / (1 - _kLoss);
      final hp = pc / 745.7 * _cal; if (hp <= 0 || hp > 500) continue;
      pts.add([rpm, hp, pc / (rpm * 0.10472) * _cal, vel * 3.6, gT[i], gO[i], gTp[i], gMp[i], gIj[i], gIg[i], gEc[i]]);
    }
    if (pts.length < 8) return null;

    // 4) รวมเป็นช่วงรอบละ 250 รอบ -> เฉลี่ย (ตัด noise)
    const bw = 250.0; double rMin = pts.first[0], rMax = pts.first[0];
    for (final p in pts) { if (p[0] < rMin) rMin = p[0]; if (p[0] > rMax) rMax = p[0]; }
    final nb = ((rMax - rMin) / bw).floor() + 1;
    final acc = List.generate(nb, (_) => List<double>.filled(11, 0)); final cnt = List<int>.filled(nb, 0);
    for (final p in pts) { final b = ((p[0] - rMin) / bw).floor().clamp(0, nb - 1); for (int k = 0; k < 11; k++) acc[b][k] += p[k]; cnt[b]++; }
    final R = <double>[], H = <double>[], Q = <double>[], S = <double>[], T = <double>[], O = <double>[], TP = <double>[], MP = <double>[], IJ = <double>[], IG = <double>[], EC = <double>[];
    for (int b = 0; b < nb; b++) { if (cnt[b] == 0) continue; final c = cnt[b].toDouble();
      R.add(acc[b][0] / c); H.add(acc[b][1] / c); Q.add(acc[b][2] / c); S.add(acc[b][3] / c); T.add(acc[b][4] / c);
      O.add(acc[b][5] / c); TP.add(acc[b][6] / c); MP.add(acc[b][7] / c); IJ.add(acc[b][8] / c); IG.add(acc[b][9] / c); EC.add(acc[b][10] / c); }
    if (R.length < 4) return null;
    final Hs = mav(H, 1), Qs = mav(Q, 1);   // สมูทเบาๆ อีกชั้น
    double ph = 0, phr = 0, pt = 0, ptr = 0;
    for (int i = 0; i < R.length; i++) { if (Hs[i] > ph) { ph = Hs[i]; phr = R[i]; } if (Qs[i] > pt) { pt = Qs[i]; ptr = R[i]; } }
    return DynoRun(T, R, S, Hs, Qs, O, TP, MP, IJ, IG, EC, ph, phr, pt, ptr, DateTime.now().millisecondsSinceEpoch);
  }

  void _clearLive() { for (final b in [_lt, _lrpm, _lspd, _lhp, _ltq, _lo2, _ltps]) b.clear(); }

  // สร้างเส้นสด (ยังไม่สมูท) จากบัฟเฟอร์ ให้โชว์ตอน REC
  DynoRun? _liveRun() {
    if (!_rec || _lrpm.length < 3) return null;
    double ph = 0, phr = 0, pt = 0, ptr = 0;
    for (int i = 0; i < _lrpm.length; i++) { if (_lhp[i] > ph) { ph = _lhp[i]; phr = _lrpm[i]; } if (_ltq[i] > pt) { pt = _ltq[i]; ptr = _lrpm[i]; } }
    final nan = List<double>.filled(_lrpm.length, double.nan);
    return DynoRun(List.of(_lt), List.of(_lrpm), List.of(_lspd), List.of(_lhp), List.of(_ltq), List.of(_lo2), List.of(_ltps), nan, nan, nan, nan, ph, phr, pt, ptr, 0, colorIdx: 0);
  }

  List<DynoRun> get _shown => [for (final r in _runs) if (r.vis) r];

  void _toggleChan(int ch) {
    setState(() { _chans = _chans.contains(ch) ? _chans.where((e) => e != ch).toList() : [..._chans, ch]; });
    SharedPreferences.getInstance().then((p) => p.setStringList('dynoChans', _chans.map((e) => e.toString()).toList()));
  }

  Future<void> _exportCsv() async {
    final sb = StringBuffer();
    String f(double v) => v.isFinite ? v.toStringAsFixed(2) : '';
    if (_lastRaw.isNotEmpty) {
      // ข้อมูลดิบทุกจุด (ไว้วิเคราะห์/ดีบั๊ก) : [t,rpm,gps_speed,o2,tps,map,inj,ign,ect]
      sb.writeln('# RAW LOG');
      sb.writeln('time_s,rpm,gps_speed_kmh,o2_v,tps,map,inj,ign,ect');
      for (final s in _lastRaw) { sb.writeln('${f(s[0])},${s[1].round()},${f(s[2])},${f(s[3])},${f(s[4])},${f(s[5])},${f(s[6])},${f(s[7])},${f(s[8])}'); }
      sb.writeln();
    }
    final shown = _shown;
    if (shown.isNotEmpty) {
      final r = shown.first;
      sb.writeln('# PROCESSED CURVE (RUN)');
      sb.writeln('time_s,rpm,tps,map,inj,ign,ect,speed_kmh,hp,torque_nm,o2_v');
      for (int i = 0; i < r.rpm.length; i++) {
        sb.writeln('${f(r.t[i])},${r.rpm[i].round()},${f(r.tps[i])},${f(r.mapk[i])},${f(r.inj[i])},${f(r.ign[i])},${f(r.ect[i])},${f(r.spd[i])},${f(r.hp[i])},${f(r.tq[i])},${f(r.o2[i])}');
      }
    }
    if (sb.isEmpty) { setState(() => _status = 'ยังไม่มีข้อมูลให้ส่งออก (ลากรอบ 1 ครั้งก่อน)'); return; }
    try {
      final name = 'dyno_log_${DateTime.now().toIso8601String().substring(0, 16).replaceAll(RegExp(r"[:T]"), "-")}.csv';
      final path = await FilePicker.platform.saveFile(dialogTitle: 'บันทึก CSV', fileName: name, bytes: Uint8List.fromList(utf8.encode(sb.toString())));
      setState(() => _status = path != null ? 'ส่งออก CSV แล้ว' : 'ยกเลิกส่งออก');
    } catch (e) {
      setState(() => _status = 'ส่งออกไม่ได้บนอุปกรณ์นี้');
    }
  }

  @override
  Widget build(BuildContext context) {
    final th = Cfg.i.t;
    final connected = c.ecuLive || c.demo;
    final shown = _shown;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(child: Column(children: [
        // ---- แถบบน ----
        Container(
          height: 36, color: Colors.black,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(children: [
            _topBtn(Icons.arrow_back, 'กลับ', th.c, () => Navigator.pop(context)),
            const SizedBox(width: 8),
            // แท็บ แดชบอร์ด / กราฟ
            _tabBtn('แดชบอร์ด', 0), const SizedBox(width: 4), _tabBtn('กราฟ', 1),
            const SizedBox(width: 10),
            // AUTO / MANUAL
            GestureDetector(
              onTap: () { setState(() { _auto = !_auto; if (!_auto && _rec) {} _status = _auto ? 'โหมด AUTO' : 'โหมด MANUAL'; }); _persistCfg(); },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                decoration: BoxDecoration(color: _auto ? const Color(0xFF3CFF8A) : const Color(0xFFFFB020), borderRadius: BorderRadius.circular(7)),
                child: Text(_auto ? 'AUTO' : 'MANUAL', style: const TextStyle(fontFamily: kFont, fontSize: 12, color: Colors.black)),
              ),
            ),
            if (!_auto) ...[
              const SizedBox(width: 6),
              GestureDetector(
                onTap: _manualToggle,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                  decoration: BoxDecoration(color: (_rec ? kBad : th.c).withOpacity(0.3), border: Border.all(color: _rec ? kBad : th.c, width: 1.4), borderRadius: BorderRadius.circular(7)),
                  child: Text(_rec ? 'STOP' : 'START', style: const TextStyle(fontFamily: kFont, fontSize: 12, color: Colors.white)),
                ),
              ),
            ],
            const SizedBox(width: 6),
            _topBtn(Icons.two_wheeler, 'โปรไฟล์', th.c, () => _editProfile(th)),
            const SizedBox(width: 8),
            _gpsQuality(),
            const Spacer(),
            _topBtn(Icons.ios_share, 'CSV', th.c, _exportCsv),
          ]),
        ),
        Expanded(child: _tab == 0 ? _dashView(th) : Row(children: [
          // ---- ซ้าย: ค่าสด ----
          Container(width: 80, color: Colors.black, padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 6),
            child: ListView(children: [
              _readout('RPM', _liveRpm.round().toString(), const Color(0xFFFFB020), 2),
              _readout('SPEED', _liveSpd.round().toString(), const Color(0xFF35C5FF), 3),
              _readout('HP', _liveHp.toStringAsFixed(1), const Color(0xFF3CFF8A), 0),
              _readout('TORQUE', _liveTq.toStringAsFixed(0), Colors.white, 1),
              _readout('TPS %', _liveTps.round().toString(), const Color(0xFFFF8A3A), 4),
              _afrReadout(),
            ]),
          ),
          // ---- กลาง: กราฟ + แกน + สรุป ----
          Expanded(child: Column(children: [
            Expanded(child: CustomPaint(size: Size.infinite, painter: _DynoPainter(
              runs: shown, liveRun: _liveRun(), axis: axis, chans: _chans, rec: _rec, recRpm: _liveRpm,
              emptyMsg: _runs.isEmpty && !_rec ? (connected ? (_auto ? 'AUTO: เหยียบคันเร่งสุดในเกียร์เดียว + มี GPS\nรอบขึ้น = เริ่มวัดเอง · ปล่อยคันเร่ง/เปลี่ยนเกียร์ = จบ' : 'MANUAL: กด START แล้วลากรอบ · กด STOP เพื่อจบ') : 'ยังไม่ได้เชื่อมต่อเกจ/กล่อง') : null,
            ))),
            Container(color: Colors.black, padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                _axisBtn('ความเร็ว', DynoAxis.speed), const SizedBox(width: 5),
                _axisBtn('เวลา', DynoAxis.time), const SizedBox(width: 5),
                _axisBtn('RPM', DynoAxis.rpm),
                const SizedBox(width: 12),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                  if (_status.isNotEmpty) Text(_status, style: TextStyle(fontSize: 10, color: _rec ? const Color(0xFFFF4D4D) : Colors.white54)),
                  for (int i = 0; i < shown.length && i < 3; i++)
                    Text('RUN ${_runs.indexOf(shown[i]) + 1}  ${shown[i].peakHp.toStringAsFixed(1)}HP@${shown[i].peakHpRpm.round()}   ${shown[i].peakTq.toStringAsFixed(0)}Nm@${shown[i].peakTqRpm.round()}',
                        style: TextStyle(fontSize: 10, color: kRunColors[shown[i].colorIdx % kRunColors.length])),
                  if (shown.length >= 2)
                    Text('Δ ${(shown[0].peakHp - shown[1].peakHp) >= 0 ? '+' : ''}${(shown[0].peakHp - shown[1].peakHp).toStringAsFixed(1)} HP · ${(shown[0].peakTq - shown[1].peakTq) >= 0 ? '+' : ''}${(shown[0].peakTq - shown[1].peakTq).toStringAsFixed(0)} Nm (RUN${_runs.indexOf(shown[0]) + 1} เทียบ RUN${_runs.indexOf(shown[1]) + 1})',
                        style: const TextStyle(fontSize: 10, color: Color(0xFFFFE066))),
                ])),
              ]),
            ),
          ])),
          // ---- ขวา: รายการรัน ----
          Container(width: 82, color: Colors.black, padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 6),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              const Text('RUNS', style: TextStyle(fontFamily: kFont, fontSize: 10, color: Colors.white54), textAlign: TextAlign.center),
              const SizedBox(height: 6),
              Expanded(child: ListView(children: [for (int i = 0; i < _runs.length; i++) _runBtn(i)])),
              if (_runs.isNotEmpty)
                GestureDetector(onTap: () { setState(() => _runs.clear()); _persistRuns(); },
                  child: Container(margin: const EdgeInsets.only(top: 4), padding: const EdgeInsets.symmetric(vertical: 6), alignment: Alignment.center,
                    decoration: BoxDecoration(border: Border.all(color: Colors.white24, width: 1), borderRadius: BorderRadius.circular(6)),
                    child: const Text('ล้างทั้งหมด', style: TextStyle(fontSize: 10, color: Colors.white54)))),
            ]),
          ),
        ])),
      ])),
    );
  }

  Widget _tabBtn(String label, int t) => GestureDetector(
      onTap: () => setState(() => _tab = t),
      child: Container(padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        decoration: BoxDecoration(color: _tab == t ? Colors.white : Colors.white10, borderRadius: BorderRadius.circular(7)),
        child: Text(label, style: TextStyle(fontFamily: kFont, fontSize: 11, color: _tab == t ? Colors.black : Colors.white60))));

  // ======= หน้าแดชบอร์ด (ค่าสดแบบไดโน่แท่น) =======
  Widget _dashView(AppTheme th) {
    const redline = 13000.0;
    final o = _liveO2; String afrW; Color afrC;
    if (o < 0) { afrW = '--'; afrC = Colors.white38; }
    else if (o >= 0.6) { afrW = 'หนา'; afrC = const Color(0xFFFF4D4D); }
    else if (o >= 0.35) { afrW = 'พอดี'; afrC = const Color(0xFF3CFF8A); }
    else { afrW = 'บาง'; afrC = const Color(0xFFFFB020); }
    return Padding(padding: const EdgeInsets.all(8), child: Row(children: [
      // POWER ใหญ่
      Expanded(flex: 3, child: _tile(const Color(0xFF3CFF8A), Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        const Text('POWER  (HP)', style: TextStyle(fontFamily: kFont, fontSize: 13, color: Color(0xFF3CFF8A))),
        const SizedBox(height: 4),
        FittedBox(child: Text(_liveHp.toStringAsFixed(1), style: const TextStyle(fontFamily: kFont, fontSize: 86, color: Colors.white, height: 1.0))),
        const SizedBox(height: 6),
        Text('PEAK ${_lastPeakHp.toStringAsFixed(1)} HP', style: const TextStyle(fontFamily: kFont, fontSize: 13, color: Colors.white54)),
        const SizedBox(height: 10),
        _bar('RPM', _liveRpm, redline, const Color(0xFFFFB020)),
        const SizedBox(height: 6),
        _bar('TPS', _liveTps, 100, const Color(0xFFFF8A3A)),
      ]))),
      const SizedBox(width: 8),
      // คอลัมน์ไทล์ขวา
      Expanded(flex: 4, child: Column(children: [
        Expanded(child: Row(children: [
          Expanded(child: _tile(const Color(0xFFFFB020), _val('RPM', _liveRpm.round().toString(), const Color(0xFFFFB020), big: true))),
          const SizedBox(width: 8),
          Expanded(child: _tile(Colors.white, _val('TORQUE  (N·m)', _liveTq.toStringAsFixed(0), Colors.white, big: true, sub: 'PEAK ${_lastPeakTq.toStringAsFixed(0)}'))),
        ])),
        const SizedBox(height: 8),
        Expanded(child: Row(children: [
          Expanded(child: _tile(const Color(0xFF35C5FF), _val('SPEED  (กม./ชม.)', _liveSpd.round().toString(), const Color(0xFF35C5FF)))),
          const SizedBox(width: 8),
          Expanded(child: _tile(const Color(0xFFFF8A3A), _val('TPS  (%)', _liveTps.round().toString(), const Color(0xFFFF8A3A)))),
          const SizedBox(width: 8),
          Expanded(child: _tile(afrC, Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            const Text('AFR (O2)', style: TextStyle(fontFamily: kFont, fontSize: 11, color: Color(0xFFB98CFF))),
            const SizedBox(height: 4),
            Text(afrW, style: TextStyle(fontFamily: kFont, fontSize: 30, color: afrC, height: 1.0)),
          ]))),
        ])),
        const SizedBox(height: 8),
        // แถบสถานะ
        Container(height: 34, alignment: Alignment.center,
          decoration: BoxDecoration(color: _rec ? const Color(0x33FF4D4D) : Colors.white10, border: Border.all(color: _rec ? const Color(0xFFFF4D4D) : Colors.white24), borderRadius: BorderRadius.circular(8)),
          child: Text(_rec ? '● กำลังวัด (REC)' : (_status.isNotEmpty ? _status : (_auto ? 'AUTO · เหยียบคันเร่งสุดเพื่อเริ่มวัด' : 'MANUAL · กด START')),
              style: TextStyle(fontFamily: kFont, fontSize: 12, color: _rec ? const Color(0xFFFF4D4D) : Colors.white70))),
      ])),
    ]));
  }

  Widget _tile(Color col, Widget child) => Container(
      padding: const EdgeInsets.all(8), alignment: Alignment.center,
      decoration: BoxDecoration(color: Colors.white.withOpacity(0.04), border: Border.all(color: col.withOpacity(0.5), width: 1.2), borderRadius: BorderRadius.circular(10)),
      child: child);

  Widget _val(String label, String v, Color col, {bool big = false, String? sub}) => Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        Text(label, style: TextStyle(fontFamily: kFont, fontSize: 11, color: col)),
        const SizedBox(height: 3),
        FittedBox(child: Text(v, style: TextStyle(fontFamily: kFont, fontSize: big ? 52 : 36, color: Colors.white, height: 1.0))),
        if (sub != null) ...[const SizedBox(height: 3), Text(sub, style: const TextStyle(fontFamily: kFont, fontSize: 11, color: Colors.white54))],
      ]);

  Widget _bar(String label, double v, double max, Color col) {
    final f = (v / max).clamp(0.0, 1.0);
    return Row(children: [
      SizedBox(width: 34, child: Text(label, style: TextStyle(fontFamily: kFont, fontSize: 9, color: col))),
      Expanded(child: Container(height: 12, decoration: BoxDecoration(color: Colors.white10, borderRadius: BorderRadius.circular(6)),
        child: FractionallySizedBox(alignment: Alignment.centerLeft, widthFactor: f, child: Container(decoration: BoxDecoration(color: col, borderRadius: BorderRadius.circular(6)))))),
      const SizedBox(width: 6),
      SizedBox(width: 42, child: Text(v.round().toString(), textAlign: TextAlign.right, style: const TextStyle(fontFamily: kFont, fontSize: 10, color: Colors.white))),
    ]);
  }

  Widget _topBtn(IconData ic, String label, Color col, VoidCallback f) => GestureDetector(onTap: f,
      child: Container(padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
        decoration: BoxDecoration(border: Border.all(color: col, width: 1.3), borderRadius: BorderRadius.circular(7)),
        child: Row(children: [Icon(ic, size: 14, color: col), const SizedBox(width: 4), Text(label, style: TextStyle(fontFamily: kFont, fontSize: 10, color: col))])));

  Widget _gpsQuality() {
    final ok = c.gpsOk; final acc = c.gpsAccM; final sat = c.satUsed; final hz = c.gpsHz;
    Color col; String q;
    if (c.demo) { col = const Color(0xFF3CFF8A); q = 'DEMO'; }
    else if (!ok) { col = const Color(0xFFFF4D4D); q = 'ไม่มีสัญญาณ'; }
    else { final a = acc ?? 99; col = a <= 8 ? const Color(0xFF3CFF8A) : (a <= 20 ? const Color(0xFFFFB020) : const Color(0xFFFF4D4D)); q = a <= 8 ? 'ดี' : (a <= 20 ? 'พอใช้' : 'อ่อน'); }
    return Container(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(border: Border.all(color: col, width: 1.2), borderRadius: BorderRadius.circular(7)),
      child: Row(children: [
        Icon(Icons.satellite_alt, size: 13, color: col), const SizedBox(width: 4),
        Text(c.demo ? 'GPS DEMO' : 'GPS $q · ${sat ?? '--'}★ · ${(acc ?? 0).toStringAsFixed(0)}m · ${hz.toStringAsFixed(1)}Hz',
            style: TextStyle(fontSize: 10, color: col)),
      ]));
  }

  Widget _readout(String label, String val, Color col, int ch) {
    final on = _chans.contains(ch);
    return Padding(padding: const EdgeInsets.only(bottom: 6), child: GestureDetector(
      onTap: () => _toggleChan(ch),
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.fromLTRB(4, 3, 4, 4),
        decoration: BoxDecoration(
          color: on ? col.withOpacity(0.12) : Colors.transparent,
          border: Border.all(color: on ? col : Colors.white12, width: 1.1), borderRadius: BorderRadius.circular(6)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Container(padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1), decoration: BoxDecoration(color: on ? col : col.withOpacity(0.35), borderRadius: BorderRadius.circular(3)),
              child: Text(label, style: const TextStyle(fontFamily: kFont, fontSize: 8, color: Colors.black))),
            const Spacer(),
            Icon(on ? Icons.visibility : Icons.visibility_off, size: 11, color: on ? col : Colors.white24),
          ]),
          const SizedBox(height: 2),
          FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: Text(val, maxLines: 1, style: TextStyle(fontFamily: kFont, fontSize: 18, color: on ? Colors.white : Colors.white54, height: 1.0))),
        ]),
      ),
    ));
  }

  Widget _afrReadout() {
    final o = _liveO2; String w; Color col;
    if (o < 0) { w = '--'; col = Colors.white38; }
    else if (o >= 0.6) { w = 'หนา'; col = const Color(0xFFFF4D4D); }
    else if (o >= 0.35) { w = 'พอดี'; col = const Color(0xFF3CFF8A); }
    else { w = 'บาง'; col = const Color(0xFFFFB020); }
    final on = _chans.contains(5);
    const pur = Color(0xFFB98CFF);
    return Padding(padding: const EdgeInsets.only(bottom: 6), child: GestureDetector(
      onTap: () => _toggleChan(5),
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.fromLTRB(4, 3, 4, 4),
        decoration: BoxDecoration(color: on ? pur.withOpacity(0.12) : Colors.transparent, border: Border.all(color: on ? pur : Colors.white12, width: 1.1), borderRadius: BorderRadius.circular(6)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Container(padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1), decoration: BoxDecoration(color: on ? pur : pur.withOpacity(0.35), borderRadius: BorderRadius.circular(3)),
              child: const Text('AFR (O2)', style: TextStyle(fontFamily: kFont, fontSize: 8, color: Colors.black))),
            const Spacer(),
            Icon(on ? Icons.visibility : Icons.visibility_off, size: 11, color: on ? pur : Colors.white24),
          ]),
          const SizedBox(height: 2),
          FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: Text(w, maxLines: 1, style: TextStyle(fontFamily: kFont, fontSize: 16, color: col, height: 1.0))),
        ]),
      ),
    ));
  }

  Widget _axisBtn(String label, DynoAxis a) => GestureDetector(onTap: () => setState(() => axis = a),
      child: Container(padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: BoxDecoration(color: axis == a ? const Color(0xFFFFB020) : Colors.black, border: Border.all(color: axis == a ? const Color(0xFFFFB020) : Colors.white24, width: 1.2), borderRadius: BorderRadius.circular(6)),
        child: Text(label, style: TextStyle(fontFamily: kFont, fontSize: 11, color: axis == a ? Colors.black : Colors.white60))));

  Widget _runBtn(int i) {
    final r = _runs[i]; final col = kRunColors[r.colorIdx % kRunColors.length];
    return Padding(padding: const EdgeInsets.only(bottom: 5), child: GestureDetector(
      onTap: () => setState(() => r.vis = !r.vis),
      onLongPress: () { setState(() => _runs.removeAt(i)); _persistRuns(); },
      child: Container(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        decoration: BoxDecoration(color: r.vis ? col.withOpacity(0.16) : Colors.black, border: Border.all(color: r.vis ? col : Colors.white24, width: 1.4), borderRadius: BorderRadius.circular(6)),
        child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          Container(width: 8, height: 8, decoration: BoxDecoration(color: r.vis ? col : Colors.white24, shape: BoxShape.circle)),
          const SizedBox(width: 5),
          Text('RUN ${i + 1}', style: TextStyle(fontFamily: kFont, fontSize: 11, color: r.vis ? Colors.white : Colors.white38)),
        ]))));
  }

  Future<void> _editProfile(AppTheme th) async {
    final b = TextEditingController(text: _bikeKg.round().toString());
    final rd = TextEditingController(text: _riderKg.round().toString());
    final cl = TextEditingController(text: _cal.toStringAsFixed(2));
    await showDialog(context: context, builder: (dc) => AlertDialog(
      backgroundColor: const Color(0xFF10151C),
      title: const Text('VEHICLE PROFILE', style: TextStyle(color: Colors.white, fontSize: 15, fontFamily: kFont)),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        _pfField('น้ำหนักรถ (กก.)', b), _pfField('น้ำหนักคนขับ (กก.)', rd), _pfField('คาลิเบรต (×HP, เช่น 1.00)', cl),
        const SizedBox(height: 4),
        const Text('คาลิเบรต: ถ้าตัวเลขต่างจากไดโน่แท่น ปรับค่านี้ให้ตรง เช่นได้ 18 แท่นได้ 20 ใส่ 1.11', style: TextStyle(fontSize: 10, color: Colors.white38)),
      ]),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dc), child: const Text('ยกเลิก')),
        TextButton(onPressed: () {
          final bk = double.tryParse(b.text), rk = double.tryParse(rd.text), ca = double.tryParse(cl.text);
          setState(() {
            if (bk != null && bk > 20 && bk < 600) _bikeKg = bk;
            if (rk != null && rk >= 0 && rk < 300) _riderKg = rk;
            if (ca != null && ca > 0.3 && ca < 3) _cal = ca;
          });
          _persistCfg(); Navigator.pop(dc);
        }, child: Text('บันทึก', style: TextStyle(color: th.c))),
      ],
    ));
  }

  Widget _pfField(String label, TextEditingController ctl) => Padding(padding: const EdgeInsets.only(bottom: 6),
      child: Row(children: [
        Expanded(child: Text(label, style: const TextStyle(color: Colors.white70, fontSize: 12))),
        SizedBox(width: 70, child: TextField(controller: ctl, keyboardType: TextInputType.number, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white),
          decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(vertical: 6), enabledBorder: UnderlineInputBorder(borderSide: BorderSide(color: Colors.white24))))),
      ]));
}

// ข้อมูลแต่ละเส้น (ช่อง)
const List<Color> _chanCol = [Color(0xFF3CFF8A), Color(0xFFFFFFFF), Color(0xFFFFB020), Color(0xFF35C5FF), Color(0xFFFF8A3A), Color(0xFFB98CFF)];
const List<String> _chanName = ['HP', 'N·m', 'RPM', 'SPD', 'TPS', 'AFR'];
List<double> _chanArr(DynoRun r, int ch) => switch (ch) { 0 => r.hp, 1 => r.tq, 2 => r.rpm, 3 => r.spd, 4 => r.tps, 5 => r.o2, _ => r.hp };

// ====== วาดกราฟไดโน่ พื้นดำ : เลือกได้หลายเส้น ======
class _DynoPainter extends CustomPainter {
  final List<DynoRun> runs; final DynoRun? liveRun; final DynoAxis axis; final List<int> chans; final bool rec; final double recRpm; final String? emptyMsg;
  _DynoPainter({required this.runs, required this.liveRun, required this.axis, required this.chans, required this.rec, required this.recRpm, required this.emptyMsg});
  double _ax(DynoRun r, int i) => switch (axis) { DynoAxis.rpm => r.rpm[i], DynoAxis.speed => r.spd[i], DynoAxis.time => r.t[i] };

  @override
  void paint(Canvas cv, Size s) {
    cv.drawRect(Offset.zero & s, Paint()..color = Colors.black);
    const padL = 42.0, padR = 44.0, padT = 12.0, padB = 22.0;
    final gw = s.width - padL - padR, gh = s.height - padT - padB;
    final grid = Paint()..color = const Color(0x22FFFFFF)..strokeWidth = 1;
    for (int i = 0; i <= 5; i++) { final y = padT + gh * i / 5; cv.drawLine(Offset(padL, y), Offset(padL + gw, y), grid); }
    for (int i = 0; i <= 6; i++) { final x = padL + gw * i / 6; cv.drawLine(Offset(x, padT), Offset(x, padT + gh), grid); }
    cv.drawRect(Rect.fromLTWH(padL, padT, gw, gh), Paint()..color = const Color(0x55FFFFFF)..style = PaintingStyle.stroke..strokeWidth = 1);

    final tp = TextPainter(textDirection: TextDirection.ltr);
    void center(String t) { tp.text = TextSpan(text: t, style: const TextStyle(color: Colors.white38, fontSize: 13, height: 1.5)); tp.textAlign = TextAlign.center; tp.layout(maxWidth: gw); tp.paint(cv, Offset(padL + (gw - tp.width) / 2, padT + gh / 2 - tp.height / 2)); tp.textAlign = TextAlign.left; }
    void recMark() { if (rec) { tp.text = const TextSpan(text: '● REC', style: TextStyle(color: Color(0xFFFF4D4D), fontSize: 11, fontFamily: kFont)); tp.layout(); tp.paint(cv, Offset(padL + gw - tp.width - 6, padT + 3)); } }
    final allR = [...runs, if (liveRun != null) liveRun!];
    if (allR.isEmpty) { if (emptyMsg != null) center(emptyMsg!); recMark(); return; }
    if (chans.isEmpty) { center('แตะที่ค่าทางซ้าย เพื่อเลือกเส้นที่จะแสดง'); return; }

    // ช่วงแกน X (รวมเส้นสด)
    double xMin = double.infinity, xMax = -double.infinity;
    for (final r in allR) { for (int i = 0; i < r.rpm.length; i++) { final x = _ax(r, i); if (x < xMin) xMin = x; if (x > xMax) xMax = x; } }
    if (!xMin.isFinite || xMax - xMin < 1) { xMin = 0; xMax = axis == DynoAxis.rpm ? 10000 : 1; }
    double xx(double v) => padL + gw * (v - xMin) / (xMax - xMin);

    // หาค่าสูงสุดของแต่ละช่อง (normalize แยกช่อง, รวมเส้นสด)
    final cmax = <int, double>{};
    for (final ch in chans) { double mx = 0; for (final r in allR) { for (final v in _chanArr(r, ch)) { if (v.isFinite && v > mx) mx = v; } } cmax[ch] = mx < 1e-6 ? 1 : mx * 1.15; }

    // ป้ายแกน X
    for (int i = 0; i <= 6; i++) {
      final v = xMin + (xMax - xMin) * i / 6, x = padL + gw * i / 6;
      final txt = axis == DynoAxis.rpm ? '${(v / 1000).toStringAsFixed(1)}k' : v.toStringAsFixed(axis == DynoAxis.time ? 1 : 0);
      tp.text = TextSpan(text: txt, style: const TextStyle(color: Colors.white54, fontSize: 9)); tp.textAlign = TextAlign.left; tp.layout(); tp.paint(cv, Offset(x - tp.width / 2, padT + gh + 4));
    }
    // แกน Y ซ้าย = ช่องแรกที่เลือก, ขวา = ช่องที่สอง (ถ้ามี)
    void yAxis(int ch, bool right) {
      final col = _chanCol[ch], mx = cmax[ch]!;
      for (int i = 0; i <= 5; i++) {
        final y = padT + gh * i / 5;
        tp.text = TextSpan(text: (mx * (1 - i / 5)).toStringAsFixed(0), style: TextStyle(color: col.withOpacity(0.8), fontSize: 8)); tp.layout();
        tp.paint(cv, Offset(right ? padL + gw + 5 : padL - tp.width - 4, y - 5));
      }
      tp.text = TextSpan(text: _chanName[ch], style: TextStyle(color: col, fontSize: 9, fontFamily: kFont)); tp.layout();
      tp.paint(cv, Offset(right ? padL + gw + 6 : 2, padT - 1));
    }
    if (chans.isNotEmpty) yAxis(chans[0], false);
    if (chans.length > 1) yAxis(chans[1], true);

    void curve(DynoRun r, int ch, Color col, double w) {
      final arr = _chanArr(r, ch), mx = cmax[ch]!;
      final p = Paint()..color = col..strokeWidth = w..style = PaintingStyle.stroke..strokeJoin = StrokeJoin.round..strokeCap = StrokeCap.round;
      final path = Path(); bool st = false;
      for (int i = 0; i < r.rpm.length && i < arr.length; i++) {
        final val = arr[i]; if (!val.isFinite) { st = false; continue; }
        final x = xx(_ax(r, i)), y = padT + gh * (1 - val / mx);
        if (!st) { path.moveTo(x, y); st = true; } else path.lineTo(x, y);
      }
      cv.drawPath(path, p);
    }
    final single = allR.length <= 1;
    for (final r in runs) {
      final runCol = kRunColors[r.colorIdx % kRunColors.length];
      for (final ch in chans) {
        final col = single ? _chanCol[ch] : runCol;
        final w = ch == 0 ? 2.6 : (ch == 1 ? 1.9 : 1.5);
        curve(r, ch, ch == 1 && single ? col.withOpacity(0.9) : col, w);
      }
    }
    // เส้นสด (REC) — วาดเด่นกว่า + หัวจุดที่ปลายล่าสุด
    if (liveRun != null) {
      final lr = liveRun!;
      for (final ch in chans) { curve(lr, ch, _chanCol[ch], (ch == 0 ? 2.6 : 2.0) + 0.6); }
      if (lr.rpm.isNotEmpty) {
        final li = lr.rpm.length - 1;
        for (final ch in chans) { final v = _chanArr(lr, ch)[li]; if (v.isFinite) cv.drawCircle(Offset(xx(_ax(lr, li)), padT + gh * (1 - v / cmax[ch]!)), 3.5, Paint()..color = _chanCol[ch]); }
      }
    }
    // จุดพีค HP (ถ้าเลือก HP)
    if (chans.contains(0)) {
      for (final r in runs) {
        final col = single ? _chanCol[0] : kRunColors[r.colorIdx % kRunColors.length];
        int bi = 0; double bd = double.infinity;
        for (int i = 0; i < r.rpm.length; i++) { final d = (r.rpm[i] - r.peakHpRpm).abs(); if (d < bd) { bd = d; bi = i; } }
        cv.drawCircle(Offset(xx(_ax(r, bi)), padT + gh * (1 - r.hp[bi] / cmax[0]!)), 3, Paint()..color = col);
      }
    }
    // legend ช่องที่เลือก (มุมบนซ้าย)
    double lx = padL + 8;
    for (final ch in chans) {
      tp.text = TextSpan(text: _chanName[ch], style: TextStyle(color: _chanCol[ch], fontSize: 9, fontFamily: kFont)); tp.layout();
      tp.paint(cv, Offset(lx, padT + 3)); lx += tp.width + 10;
    }
    recMark();
  }

  @override
  bool shouldRepaint(covariant _DynoPainter old) => old.runs != runs || old.liveRun != liveRun || old.axis != axis || old.chans != chans || old.rec != rec || old.recRpm != recRpm;
}

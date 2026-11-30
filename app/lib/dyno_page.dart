part of 'main.dart';

// ===================== หน้า DYNO (ไดโน่เทียม / Road-Inertia Dyno) =====================
// วัด HP / Torque เทียบ RPM แบบไดโน่ โดยคำนวณจากความเร่งจริง (ฟิสิกส์ P = F·v)
// ลากรอบ "เกียร์เดียว" คันเร่งสุด → ใช้ RPM เรตสูงจากเกจ + GPS ปรับสเกล
// รองรับหลายรันทับกัน (เทียบ before/after) + สลับแกน RPM / ความเร็ว / เวลา
// AFR: ใช้ O2 เดิม (narrowband) บอกได้แค่ บาง/หนา (ไม่ใช่เลข AFR จริง)

const List<Color> kRunColors = [
  Color(0xFFFF4D4D), Color(0xFF3CFF8A), Color(0xFF35C5FF), Color(0xFFFFB020), Color(0xFFB98CFF), Color(0xFFFFFFFF),
];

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

enum DynoAxis { rpm, speed, time }

// ผลการวัด 1 รัน : เก็บเป็นชุดข้อมูลเรียงเวลา (t, rpm, speed, hp, tq, o2)
class DynoRun {
  final List<double> t, rpm, spd, hp, tq, o2;
  final double peakHp, peakHpRpm, peakTq, peakTqRpm;
  final double weight;
  final int ms;
  int colorIdx;
  bool vis;
  DynoRun(this.t, this.rpm, this.spd, this.hp, this.tq, this.o2,
      this.peakHp, this.peakHpRpm, this.peakTq, this.peakTqRpm, this.weight, this.ms,
      {this.colorIdx = 0, this.vis = true});

  Map<String, dynamic> toJson() => {
        't': t.map((e) => (e * 100).round()).toList(),
        'r': rpm.map((e) => e.round()).toList(),
        's': spd.map((e) => (e * 10).round()).toList(),
        'h': hp.map((e) => (e * 10).round()).toList(),
        'q': tq.map((e) => (e * 10).round()).toList(),
        'o': o2.map((e) => (e * 100).round()).toList(),
        'ph': peakHp, 'phr': peakHpRpm, 'pt': peakTq, 'ptr': peakTqRpm,
        'w': weight, 'ms': ms, 'ci': colorIdx,
      };
  static DynoRun fromJson(Map<String, dynamic> j) {
    List<double> a(String k, double d) => [for (final e in (j[k] as List? ?? [])) (e as num).toDouble() / d];
    return DynoRun(a('t', 100), a('r', 1), a('s', 10), a('h', 10), a('q', 10), a('o', 100),
        (j['ph'] as num).toDouble(), (j['phr'] as num).toDouble(), (j['pt'] as num).toDouble(), (j['ptr'] as num).toDouble(),
        (j['w'] as num?)?.toDouble() ?? 0, (j['ms'] as num?)?.toInt() ?? 0,
        colorIdx: (j['ci'] as num?)?.toInt() ?? 0);
  }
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
  DynoAxis axis = DynoAxis.rpm;

  final List<List<double>> _samp = []; // [t, rpm, vKmh(-1), o2v(-1)]
  int _t0 = 0;
  double _kRoll = 0; // สเกลรอบ↔ความเร็ว ระหว่างลาก (m/s ต่อรอบ)

  DynoRun? _live; // รันที่เพิ่งวัด ยังไม่บันทึก
  List<DynoRun> _saved = [];

  double _liveHp = 0, _liveRpm = 0, _liveSpd = 0;

  @override
  void initState() { super.initState(); _load(); }
  @override
  void dispose() { _tick?.cancel(); super.dispose(); }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    kind = p.getInt('dynoKind') ?? 0;
    weight = p.getDouble('dynoWeight') ?? kDynoKinds[kind].weight;
    final raw = p.getString('dynoRuns');
    if (raw != null) {
      try {
        _saved = (jsonDecode(raw) as List)
            .map((e) => DynoRun.fromJson(e as Map<String, dynamic>))
            // กันรันฟอร์แมตเก่า: ทุก array ต้องยาวเท่ากัน ไม่งั้นแกน speed/time จะ index เกิน
            .where((r) => r.rpm.isNotEmpty && r.t.length == r.rpm.length && r.spd.length == r.rpm.length && r.hp.length == r.rpm.length && r.tq.length == r.rpm.length && r.o2.length == r.rpm.length)
            .toList();
      } catch (_) {}
    }
    if (mounted) setState(() {});
  }

  Future<void> _persist() async {
    final p = await SharedPreferences.getInstance();
    await p.setInt('dynoKind', kind);
    await p.setDouble('dynoWeight', weight);
    await p.setString('dynoRuns', jsonEncode(_saved.map((e) => e.toJson()).toList()));
  }

  List<DynoRun> get _shown {
    final l = [for (final r in _saved) if (r.vis) r];
    if (_live != null) l.add(_live!);
    return l;
  }

  void _start() {
    if (!(c.ecuLive || c.demo)) { setState(() => msg = 'ต้องเชื่อมต่อเกจ/กล่อง ให้มีค่ารอบ (RPM) ก่อน'); return; }
    _samp.clear(); _kRoll = 0;
    _t0 = DateTime.now().millisecondsSinceEpoch;
    _liveHp = 0; _liveRpm = 0; _liveSpd = 0;
    setState(() { recording = true; _live = null; msg = 'เปิดคันเร่งสุดในเกียร์เดียว ค้างจนรอบสุด แล้วกดหยุด'; });
    _tick = Timer.periodic(const Duration(milliseconds: 30), (_) {
      final r = c.demo ? c.t.rpm : (c.ecuLive ? c.t.rpm : null);
      if (r == null) return;
      final t = (DateTime.now().millisecondsSinceEpoch - _t0) / 1000.0;
      final v = c.demo ? (c.t.speed ?? -1) : (c.gpsOk ? (c.gpsSpeed ?? -1) : -1);
      final o2 = c.t.o2v ?? -1;
      _samp.add([t, r, v.toDouble(), o2.toDouble()]);
      _liveRpm = r; _liveSpd = v > 0 ? v.toDouble() : 0;
      // สเกลสด + HP สดคร่าวๆ
      if (v > 8 && r > 1500) { final k = (v / 3.6) / r; _kRoll = _kRoll == 0 ? k : _kRoll * 0.9 + k * 0.1; }
      if (_kRoll > 0 && _samp.length > 8) {
        final n = _samp.length; double sx = 0, sy = 0, sxx = 0, sxy = 0; int m = 0;
        for (int j = n - 10; j < n; j++) { if (j < 0) continue; final x = _samp[j][0], y = _samp[j][1]; sx += x; sy += y; sxx += x * x; sxy += x * y; m++; }
        final den = m * sxx - sx * sx;
        if (m >= 4 && den.abs() > 1e-6) {
          final dR = (m * sxy - sx * sy) / den;
          final kk = kDynoKinds[kind];
          final vv = _kRoll * r, aa = _kRoll * dR;
          if (aa > 0) { final f = weight * aa + 0.5 * 1.18 * kk.cda * vv * vv + kk.crr * weight * 9.81; _liveHp = (f * vv / (1 - kk.loss)) / 745.7; }
        }
      }
      if (mounted && _samp.length % 3 == 0) setState(() {});
    });
  }

  void _stop() {
    _tick?.cancel();
    recording = false;
    final res = _compute();
    if (res != null) res.colorIdx = kRunColors.length - 1; // รันสด = สีขาว
    setState(() {
      _live = res;
      msg = res == null
          ? 'ข้อมูลไม่พอ — ต้องมี GPS จับความเร็ว + ลากรอบจริงในเกียร์เดียวบนทางราบ'
          : 'พีค ${res.peakHp.toStringAsFixed(1)} HP @ ${res.peakHpRpm.round()} · ${res.peakTq.toStringAsFixed(0)} N·m @ ${res.peakTqRpm.round()} — กด “บันทึกรัน” เพื่อเก็บไว้เทียบ';
    });
  }

  double _median(List<double> a) { if (a.isEmpty) return 0; final b = [...a]..sort(); return b[b.length ~/ 2]; }

  DynoRun? _compute() {
    if (_samp.length < 30) return null;
    final k = kDynoKinds[kind];
    const g = 9.81;
    double rho = 1.18;
    final iat = c.t.iat;
    if (iat != null && iat > -20 && iat < 80) rho = 1.225 * (288.15 / (273.15 + iat));

    final ratios = <double>[];
    for (final s in _samp) { if (s[2] > 8 && s[1] > 1500) ratios.add((s[2] / 3.6) / s[1]); }
    if (ratios.length < 5) return null;
    final kScale = _median(ratios);

    final n = _samp.length;
    final tm = [for (final s in _samp) s[0]];
    final rp = [for (final s in _samp) s[1]];
    final o2 = [for (final s in _samp) s[3]];
    final rs = List<double>.filled(n, 0);
    for (int i = 0; i < n; i++) { double sum = 0; int cnt = 0; for (int j = i - 3; j <= i + 3; j++) if (j >= 0 && j < n) { sum += rp[j]; cnt++; } rs[i] = sum / cnt; }

    // ช่วงรอบขึ้นต่อเนื่องที่ยาวสุด
    int bs = 0, bl = 0, cs = 0, cl = 0;
    for (int i = 1; i < n; i++) { if (rs[i] > rs[i - 1] - 20) { if (cl == 0) cs = i - 1; cl++; if (cl > bl) { bl = cl; bs = cs; } } else cl = 0; }
    final i0 = bs, i1 = (bs + bl).clamp(0, n - 1);
    if (i1 - i0 < 15) return null;

    final pts = <List<double>>[]; // [t, rpm, spdKmh, hp, tq, o2]
    final tStart = tm[i0];
    for (int i = i0; i <= i1; i++) {
      double sx = 0, sy = 0, sxx = 0, sxy = 0; int m = 0;
      for (int j = i - 6; j <= i + 6; j++) { if (j < i0 || j > i1) continue; final x = tm[j] - tm[i], y = rs[j]; sx += x; sy += y; sxx += x * x; sxy += x * y; m++; }
      final den = m * sxx - sx * sx;
      if (m < 4 || den.abs() < 1e-6) continue;
      final dRpm = (m * sxy - sx * sy) / den;
      if (dRpm <= 5) continue;
      final rpm = rs[i], v = kScale * rpm, a = kScale * dRpm;
      if (v < 2) continue;
      final f = weight * a + 0.5 * rho * k.cda * v * v + k.crr * weight * g;
      final pCrank = (f * v) / (1 - k.loss);
      final hp = pCrank / 745.7;
      if (hp <= 0 || hp > 500) continue;
      final tq = pCrank / (rpm * 0.10472);
      pts.add([tm[i] - tStart, rpm, v * 3.6, hp, tq, o2[i]]);
    }
    if (pts.length < 10) return null;

    // เรียบ hp/tq
    List<double> col(int idx) => [for (final p in pts) p[idx]];
    List<double> sm(List<double> a) { final r = List<double>.filled(a.length, 0); for (int i = 0; i < a.length; i++) { double s = 0; int cc = 0; for (int j = i - 2; j <= i + 2; j++) if (j >= 0 && j < a.length) { s += a[j]; cc++; } r[i] = s / cc; } return r; }
    final hpS = sm(col(3)), tqS = sm(col(4));

    // ดาวน์แซมเปิลให้ ~110 จุด
    final tA = col(0), rA = col(1), sA = col(2), oA = col(5);
    List<double> ds(List<double> a) { if (a.length <= 110) return a; final r = <double>[]; final step = a.length / 110.0; for (double x = 0; x < a.length; x += step) r.add(a[x.floor()]); return r; }
    final T = ds(tA), R = ds(rA), S = ds(sA), H = ds(hpS), Q = ds(tqS), O = ds(oA);

    double ph = 0, phr = 0, pt = 0, ptr = 0;
    for (int i = 0; i < R.length; i++) { if (H[i] > ph) { ph = H[i]; phr = R[i]; } if (Q[i] > pt) { pt = Q[i]; ptr = R[i]; } }
    return DynoRun(T, R, S, H, Q, O, ph, phr, pt, ptr, weight, DateTime.now().millisecondsSinceEpoch);
  }

  void _saveRun() {
    if (_live == null) return;
    setState(() {
      _live!.colorIdx = _saved.length % kRunColors.length;
      _saved.insert(0, _live!);
      if (_saved.length > 6) _saved = _saved.sublist(0, 6);
      _live = null;
      msg = '';
    });
    _persist();
  }

  @override
  Widget build(BuildContext context) {
    final th = Cfg.i.t;
    return Padding(
      padding: const EdgeInsets.all(8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        // แถวบน: แกน X + ตั้งค่า
        Row(children: [
          _axisBtn('RPM', DynoAxis.rpm, th), const SizedBox(width: 5),
          _axisBtn('ความเร็ว', DynoAxis.speed, th), const SizedBox(width: 5),
          _axisBtn('เวลา', DynoAxis.time, th),
          const Spacer(),
          GestureDetector(
            onTap: recording ? null : () => _editSettings(th),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(border: Border.all(color: th.c, width: 1.2), borderRadius: BorderRadius.circular(8)),
              child: Row(children: [
                Icon(Icons.tune, size: 14, color: th.c), const SizedBox(width: 5),
                Text('${kDynoKinds[kind].name.split(' ').first} · ${weight.round()}กก.', style: TextStyle(fontSize: 11, color: th.c)),
              ]),
            ),
          ),
        ]),
        const SizedBox(height: 6),

        // กราฟ
        Expanded(child: FxPanel(col: th.c, glow: 0.35, padding: const EdgeInsets.fromLTRB(6, 8, 6, 6), child: LayoutBuilder(builder: (_, bc) {
          return CustomPaint(
            size: Size(bc.maxWidth, bc.maxHeight),
            painter: _DynoPainter(
              runs: _shown, axis: axis,
              recording: recording, liveRpm: _liveRpm, liveHp: _liveHp, liveSpd: _liveSpd,
              emptyMsg: _saved.isEmpty && _live == null ? (recording ? 'กำลังลากรอบ…' : 'ยังไม่มีผล — กด “เริ่มลากรอบ”\nวิ่งเกียร์เดียว เปิดคันเร่งสุด') : null,
            ),
          );
        }))),
        const SizedBox(height: 6),

        // รายการรัน (เหมือน RUN 1 / RUN 2) — แตะเปิด/ปิด, กากบาทลบ ; รันสด = LIVE
        SizedBox(height: 34, child: ListView(scrollDirection: Axis.horizontal, children: [
          if (_live != null) _runChip(_live!, -1, th, live: true),
          for (int i = 0; i < _saved.length; i++) _runChip(_saved[i], i, th),
        ])),
        const SizedBox(height: 6),

        // สรุป Max Power / Max Torque ของรันที่โชว์อยู่
        if (_shown.isNotEmpty) Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            for (int i = 0; i < _shown.length; i++)
              Padding(padding: const EdgeInsets.only(bottom: 2), child: Row(children: [
                Container(width: 9, height: 9, decoration: BoxDecoration(color: _shown[i] == _live ? Colors.white : kRunColors[_shown[i].colorIdx % kRunColors.length], shape: BoxShape.circle)),
                const SizedBox(width: 6),
                Text(_shown[i] == _live ? 'LIVE' : 'RUN ${_saved.indexOf(_shown[i]) + 1}', style: const TextStyle(fontFamily: kFont, fontSize: 10, color: Colors.white70)),
                const SizedBox(width: 10),
                Text('สูงสุด ${_shown[i].peakHp.toStringAsFixed(1)} HP @ ${_shown[i].peakHpRpm.round()}', style: const TextStyle(fontSize: 11, color: Colors.white)),
                const SizedBox(width: 12),
                Text('${_shown[i].peakTq.toStringAsFixed(0)} N·m @ ${_shown[i].peakTqRpm.round()}', style: const TextStyle(fontSize: 11, color: Colors.white70)),
              ])),
          ]),
        ),
        if (msg.isNotEmpty) Padding(padding: const EdgeInsets.only(bottom: 6), child: Text(msg, style: TextStyle(fontSize: 12, color: _live != null ? th.c : Colors.white70))),

        // ปุ่ม
        Row(children: [
          Expanded(flex: 2, child: GestureDetector(
            onTap: recording ? _stop : _start,
            child: Container(height: 46, alignment: Alignment.center,
              decoration: BoxDecoration(color: (recording ? kBad : th.c).withOpacity(0.25), border: Border.all(color: recording ? kBad : th.c, width: 1.6), borderRadius: BorderRadius.circular(10)),
              child: Text(recording ? 'หยุด' : 'เริ่มลากรอบ', style: const TextStyle(fontFamily: kFont, fontSize: 15, color: Colors.white))),
          )),
          const SizedBox(width: 8),
          Expanded(child: GestureDetector(
            onTap: _live == null ? null : _saveRun,
            child: Opacity(opacity: _live == null ? 0.4 : 1, child: Container(height: 46, alignment: Alignment.center,
              decoration: BoxDecoration(border: Border.all(color: Colors.white54, width: 1.3), borderRadius: BorderRadius.circular(10)),
              child: const Text('บันทึกรัน', style: TextStyle(fontFamily: kFont, fontSize: 12, color: Colors.white)))),
          )),
        ]),
      ]),
    );
  }

  Widget _axisBtn(String label, DynoAxis a, AppTheme th) => GestureDetector(
        onTap: () => setState(() => axis = a),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            color: axis == a ? th.c.withOpacity(0.28) : Colors.black38,
            border: Border.all(color: axis == a ? th.c : Colors.white24, width: axis == a ? 1.5 : 1),
            borderRadius: BorderRadius.circular(8)),
          child: Text(label, style: TextStyle(fontFamily: kFont, fontSize: 11, color: axis == a ? Colors.white : Colors.white54)),
        ),
      );

  Widget _runChip(DynoRun r, int idx, AppTheme th, {bool live = false}) {
    final col = live ? Colors.white : kRunColors[r.colorIdx % kRunColors.length];
    final on = live || r.vis;
    return Padding(padding: const EdgeInsets.only(right: 6), child: GestureDetector(
      onTap: live ? null : () => setState(() => r.vis = !r.vis),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: on ? col.withOpacity(0.18) : Colors.black26,
          border: Border.all(color: on ? col : Colors.white24, width: 1.4), borderRadius: BorderRadius.circular(8)),
        child: Row(children: [
          Container(width: 9, height: 9, decoration: BoxDecoration(color: on ? col : Colors.white30, shape: BoxShape.circle)),
          const SizedBox(width: 6),
          Text(live ? 'LIVE' : 'RUN ${idx + 1}', style: TextStyle(fontFamily: kFont, fontSize: 11, color: on ? Colors.white : Colors.white38)),
          if (!live) ...[
            const SizedBox(width: 8),
            GestureDetector(
              onTap: () => setState(() { _saved.removeAt(idx); _persist(); }),
              child: const Icon(Icons.close, size: 15, color: Colors.white38)),
          ],
        ]),
      ),
    ));
  }

  Future<void> _editSettings(AppTheme th) async {
    await showDialog(context: context, builder: (dc) {
      final ctl = TextEditingController(text: weight.round().toString());
      int kSel = kind;
      return StatefulBuilder(builder: (dc2, ss) => AlertDialog(
        backgroundColor: const Color(0xFF10151C),
        title: const Text('ตั้งค่าไดโน่', style: TextStyle(color: Colors.white, fontSize: 15)),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('ชนิดรถ', style: TextStyle(color: Colors.white54, fontSize: 12)),
          const SizedBox(height: 6),
          for (int i = 0; i < kDynoKinds.length; i++)
            GestureDetector(
              onTap: () => ss(() => kSel = i),
              child: Container(
                margin: const EdgeInsets.only(bottom: 5), padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(color: i == kSel ? th.c.withOpacity(0.25) : Colors.black26, border: Border.all(color: i == kSel ? th.c : Colors.white24), borderRadius: BorderRadius.circular(8)),
                child: Text(kDynoKinds[i].name, style: const TextStyle(color: Colors.white, fontSize: 13))),
            ),
          const SizedBox(height: 10),
          const Text('น้ำหนักรวม รถ + คนขี่ (กก.)', style: TextStyle(color: Colors.white54, fontSize: 12)),
          TextField(controller: ctl, keyboardType: TextInputType.number, style: const TextStyle(color: Colors.white),
            decoration: const InputDecoration(hintText: 'เช่น 180', hintStyle: TextStyle(color: Colors.white38))),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dc2), child: const Text('ยกเลิก')),
          TextButton(onPressed: () {
            final w = double.tryParse(ctl.text);
            setState(() { kind = kSel; if (w != null && w > 40 && w < 800) weight = w; });
            _persist(); Navigator.pop(dc2);
          }, child: Text('ตกลง', style: TextStyle(color: th.c))),
        ],
      ));
    });
  }
}

// วาดกราฟไดโน่แบบโปร: หลายรันทับกัน HP (เส้นหนา) + Torque (เส้นบาง) เทียบแกนที่เลือก
class _DynoPainter extends CustomPainter {
  final List<DynoRun> runs;
  final DynoAxis axis;
  final bool recording;
  final double liveRpm, liveHp, liveSpd;
  final String? emptyMsg;
  _DynoPainter({required this.runs, required this.axis, required this.recording, required this.liveRpm, required this.liveHp, required this.liveSpd, required this.emptyMsg});

  double _ax(DynoRun r, int i) => switch (axis) { DynoAxis.rpm => r.rpm[i], DynoAxis.speed => r.spd[i], DynoAxis.time => r.t[i] };

  @override
  void paint(Canvas cv, Size s) {
    cv.drawRect(Offset.zero & s, Paint()..color = Colors.black.withOpacity(0.28));
    const padL = 36.0, padR = 38.0, padT = 14.0, padB = 24.0;
    final gw = s.width - padL - padR, gh = s.height - padT - padB;
    final grid = Paint()..color = Colors.white10..strokeWidth = 1;
    for (int i = 0; i <= 4; i++) { final y = padT + gh * i / 4; cv.drawLine(Offset(padL, y), Offset(padL + gw, y), grid); }
    for (int i = 0; i <= 4; i++) { final x = padL + gw * i / 4; cv.drawLine(Offset(x, padT), Offset(x, padT + gh), grid); }

    final tp = TextPainter(textDirection: TextDirection.ltr);
    if (runs.isEmpty) {
      tp.text = TextSpan(text: emptyMsg ?? '', style: const TextStyle(color: Colors.white38, fontSize: 13, height: 1.4));
      tp.textAlign = TextAlign.center; tp.layout(maxWidth: gw);
      tp.paint(cv, Offset(padL + (gw - tp.width) / 2, padT + gh / 2 - tp.height / 2));
      if (recording) _liveBox(cv, padL, padT);
      return;
    }

    // ช่วงแกน
    double xMin = double.infinity, xMax = -double.infinity, hMax = 0, qMax = 0;
    for (final r in runs) {
      for (int i = 0; i < r.rpm.length; i++) { final x = _ax(r, i); if (x < xMin) xMin = x; if (x > xMax) xMax = x; }
      if (r.peakHp > hMax) hMax = r.peakHp;
      if (r.peakTq > qMax) qMax = r.peakTq;
    }
    if (!xMin.isFinite || xMax - xMin < 1) { xMin = 0; xMax = 1; }
    hMax *= 1.18; qMax *= 1.18;
    if (hMax < 1) hMax = 1; if (qMax < 1) qMax = 1;

    double xx(double v) => padL + gw * (v - xMin) / (xMax - xMin);
    double yh(double v) => padT + gh * (1 - v / hMax);
    double yq(double v) => padT + gh * (1 - v / qMax);

    // ป้ายแกน X
    final unit = switch (axis) { DynoAxis.rpm => '', DynoAxis.speed => ' กม./ชม.', DynoAxis.time => ' วิ' };
    for (int i = 0; i <= 4; i++) {
      final v = xMin + (xMax - xMin) * i / 4, x = padL + gw * i / 4;
      final txt = axis == DynoAxis.rpm ? '${(v / 1000).toStringAsFixed(1)}k' : v.toStringAsFixed(axis == DynoAxis.time ? 1 : 0);
      tp.text = TextSpan(text: txt, style: const TextStyle(color: Colors.white38, fontSize: 9));
      tp.layout(); tp.paint(cv, Offset(x - tp.width / 2, padT + gh + 4));
    }
    tp.text = TextSpan(text: switch (axis) { DynoAxis.rpm => 'RPM', DynoAxis.speed => 'ความเร็ว$unit', DynoAxis.time => 'เวลา$unit' }, style: const TextStyle(color: Colors.white30, fontSize: 9));
    tp.layout(); tp.paint(cv, Offset(padL + gw - tp.width, padT + gh + 12));
    // ป้ายแกน Y
    tp.text = const TextSpan(text: 'HP', style: TextStyle(color: Colors.white54, fontSize: 9, fontFamily: kFont));
    tp.layout(); tp.paint(cv, Offset(2, padT - 2));
    tp.text = const TextSpan(text: 'N·m', style: TextStyle(color: Colors.white38, fontSize: 9, fontFamily: kFont));
    tp.layout(); tp.paint(cv, Offset(padL + gw + 6, padT - 2));
    for (int i = 0; i <= 4; i++) {
      final y = padT + gh * i / 4;
      tp.text = TextSpan(text: (hMax * (1 - i / 4)).toStringAsFixed(0), style: const TextStyle(color: Colors.white30, fontSize: 8));
      tp.layout(); tp.paint(cv, Offset(padL - tp.width - 3, y - 5));
      tp.text = TextSpan(text: (qMax * (1 - i / 4)).toStringAsFixed(0), style: const TextStyle(color: Colors.white24, fontSize: 8));
      tp.layout(); tp.paint(cv, Offset(padL + gw + 4, y - 5));
    }

    void curve(DynoRun r, List<double> val, double Function(double) ymap, Color col, double w) {
      final p = Paint()..color = col..strokeWidth = w..style = PaintingStyle.stroke..strokeJoin = StrokeJoin.round..strokeCap = StrokeCap.round;
      final path = Path(); bool st = false;
      for (int i = 0; i < r.rpm.length; i++) {
        final x = xx(_ax(r, i)), y = ymap(val[i]);
        if (!st) { path.moveTo(x, y); st = true; } else path.lineTo(x, y);
      }
      cv.drawPath(path, p);
    }

    for (final r in runs) {
      final col = kRunColors[r.colorIdx % kRunColors.length];
      curve(r, r.tq, yq, col.withOpacity(0.42), 1.6); // Torque เส้นบาง
      curve(r, r.hp, yh, col, 2.4);                   // HP เส้นหนา
    }
    // จุดพีค HP ของแต่ละรัน
    for (final r in runs) {
      final col = kRunColors[r.colorIdx % kRunColors.length];
      // หา index ที่ rpm ใกล้ peakHpRpm เพื่อวางจุดตามแกนที่เลือก
      int bi = 0; double bd = double.infinity;
      for (int i = 0; i < r.rpm.length; i++) { final d = (r.rpm[i] - r.peakHpRpm).abs(); if (d < bd) { bd = d; bi = i; } }
      final x = xx(_ax(r, bi)), y = yh(r.hp[bi]);
      cv.drawCircle(Offset(x, y), 3, Paint()..color = col);
    }

    if (recording) _liveBox(cv, padL, padT);
  }

  void _liveBox(Canvas cv, double padL, double padT) {
    final tp = TextPainter(textDirection: TextDirection.ltr);
    final lines = ['RPM  ${liveRpm.round()}', 'SPD  ${liveSpd.round()} กม./ชม.', 'HP   ${liveHp.toStringAsFixed(1)}'];
    double y = padT + 4;
    for (final l in lines) {
      tp.text = TextSpan(text: l, style: const TextStyle(color: Colors.white, fontSize: 11, fontFamily: kFont));
      tp.layout(); tp.paint(cv, Offset(padL + 6, y)); y += 15;
    }
  }

  @override
  bool shouldRepaint(covariant _DynoPainter old) =>
      old.runs != runs || old.axis != axis || old.recording != recording || old.liveRpm != liveRpm || old.liveHp != liveHp;
}

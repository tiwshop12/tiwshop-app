// ota.dart — ระบบอัพเดทเฟิร์มแวร์เกจผ่านแอพ (OTA over BLE)
//
// สถาปัตยกรรม "factory recovery" (บอร์ด 4MB):
//  1) แอพส่งคำสั่ง [9,0x5A] ทาง kCmd -> เฟิร์มแวร์หลักตั้ง boot=factory แล้วรีบูต
//  2) เกจบูตเข้า "ตัวรับ OTA" (factory app) โฆษณา BLE service เดิม + มี OTA characteristic
//  3) แอพสแกนเจอเกจในโหมด OTA -> ต่อใหม่ -> สตรีมไฟล์ .bin เข้าไป
//  4) ตัวรับเขียนลงช่องแอปหลัก -> ตรวจ CRC -> ตั้ง boot=app -> รีบูตเข้าตัวใหม่
//  * ถ้าพัง ยังบูตเข้า factory ได้ ไม่บริค
//
// ฝั่งเฟิร์มแวร์ (ตัวรับ OTA) จะทำทีหลัง — ไฟล์นี้คือฝั่งแอพ + สัญญาโปรโตคอลที่ทั้งสองฝั่งต้องตรงกัน

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

// ---- UUID (เซอร์วิสเดิม + เพิ่ม characteristic สำหรับ OTA) ----
final Guid kOtaSvc  = Guid('7a0f0001-5a41-5201-9c11-2a52a1c0de01'); // ใช้เซอร์วิสเดิม
final Guid kOtaCtrl = Guid('7a0f0006-5a41-5201-9c11-2a52a1c0de01'); // WRITE + NOTIFY: คำสั่ง/สถานะ
final Guid kOtaData = Guid('7a0f0007-5a41-5201-9c11-2a52a1c0de01'); // WRITE_NR: ก้อนข้อมูลเฟิร์มแวร์

// ---- คำสั่งฝั่งควบคุม (แอพ -> เกจ ทาง kOtaCtrl) ----
const int _ctlStart = 0x01; // [0x01, size(4 LE), crc32(4 LE)]
const int _ctlEnd   = 0x02; // [0x02]
const int _ctlAbort = 0x03; // [0x03]

// ---- สถานะแจ้งกลับ (เกจ -> แอพ ทาง notify ของ kOtaCtrl) ----
const int _stReady = 0x10; // พร้อมรับข้อมูล เริ่มสตรีมได้
const int _stAck   = 0x11; // [0x11, recvd(4 LE)] รับไปแล้วกี่ไบต์ (flow control)
const int _stOk    = 0x12; // ตรวจไฟล์ผ่าน กำลังจะรีบูตเข้าตัวใหม่
const int _stErr   = 0x13; // [0x13, code] ผิดพลาด

String otaErrText(int code) {
  switch (code) {
    case 1: return 'ขนาดไฟล์ไม่ถูกต้อง';
    case 2: return 'พื้นที่แฟลชไม่พอ';
    case 3: return 'เขียนแฟลชล้มเหลว';
    case 4: return 'ตรวจ CRC ไม่ผ่าน (ไฟล์เสีย)';
    case 5: return 'ไฟล์เฟิร์มแวร์ไม่ถูกต้อง';
    default: return 'ผิดพลาด (รหัส $code)';
  }
}

// ---- CRC32 มาตรฐาน (poly 0xEDB88320) ให้ตรงกับฝั่ง ESP32 ----
int crc32(List<int> data) {
  int crc = 0xFFFFFFFF;
  for (final b in data) {
    crc ^= b & 0xFF;
    for (int i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : (crc >> 1);
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

// ---- ข้อมูลเวอร์ชันล่าสุดจากเซิร์ฟเวอร์ ----
class FwBuild {
  final String url;
  final int size;
  final int crc; // crc32 ของไฟล์ .bin (ตัวเลข)
  FwBuild(this.url, this.size, this.crc);
}

class OtaManifest {
  final String version;   // เช่น "1.0.1"
  final int versionCode;  // ตัวเลขเทียบมากกว่า/น้อยกว่า เช่น 10001
  final String notes;     // บันทึกการอัปเดต
  final Map<String, FwBuild> builds; // "st7789" / "ili9341" -> ไฟล์
  OtaManifest(this.version, this.versionCode, this.notes, this.builds);

  static OtaManifest parse(Map<String, dynamic> j) {
    final b = <String, FwBuild>{};
    final mb = (j['builds'] as Map?) ?? {};
    mb.forEach((k, v) {
      final m = v as Map;
      b['$k'] = FwBuild('${m['url']}', (m['size'] as num).toInt(),
          _asCrc(m['crc32'] ?? m['crc']));
    });
    return OtaManifest(
      '${j['version'] ?? '?'}',
      (j['versionCode'] as num?)?.toInt() ?? 0,
      '${j['notes'] ?? ''}',
      b,
    );
  }

  static int _asCrc(dynamic v) {
    if (v is num) return v.toInt() & 0xFFFFFFFF;
    final s = '$v'.replaceAll('0x', '').trim();
    return int.tryParse(s, radix: 16) ?? int.tryParse(s) ?? 0;
  }
}

// โหลด manifest จากเซิร์ฟเวอร์ (คืน null ถ้ายังไม่มี/เน็ตมีปัญหา)
Future<OtaManifest?> fetchManifest(String url) async {
  try {
    final c = io.HttpClient()..connectionTimeout = const Duration(seconds: 12);
    final req = await c.getUrl(Uri.parse(url));
    final res = await req.close().timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) { c.close(force: true); return null; }
    final body = await res.transform(utf8.decoder).join();
    c.close();
    final j = jsonDecode(body);
    if (j is Map<String, dynamic>) return OtaManifest.parse(j);
    return null;
  } catch (_) {
    return null;
  }
}

// โหลดไฟล์ .bin (คืนไบต์ หรือ null ถ้าล้มเหลว) พร้อมรายงานความคืบหน้าดาวน์โหลด
Future<Uint8List?> downloadBin(String url, {void Function(double)? onProgress}) async {
  try {
    final c = io.HttpClient()..connectionTimeout = const Duration(seconds: 15);
    final req = await c.getUrl(Uri.parse(url));
    final res = await req.close().timeout(const Duration(seconds: 60));
    if (res.statusCode != 200) { c.close(force: true); return null; }
    final total = res.contentLength;
    final bytes = <int>[];
    await for (final chunk in res) {
      bytes.addAll(chunk);
      if (total > 0 && onProgress != null) onProgress(bytes.length / total);
    }
    c.close();
    return Uint8List.fromList(bytes);
  } catch (_) {
    return null;
  }
}

// ---- สถานะของการอัพเดท (ให้ UI แสดง) ----
enum OtaPhase { idle, trigger, scanning, connecting, uploading, verifying, rebooting, done, error }

class OtaProgress {
  final OtaPhase phase;
  final double pct;    // 0..1 เฉพาะช่วง uploading
  final String msg;
  const OtaProgress(this.phase, this.pct, this.msg);
}

// ---- ตัวรันการอัพเดทจริง (จัดการ BLE ของตัวเองแยกจาก GaugeController) ----
class OtaRunner {
  final String? idHint; // remoteId ของเกจ (ตามไปต่อใหม่หลังรีบูตเข้าโหมด OTA)
  final void Function(OtaProgress) onProgress;
  bool _cancel = false;
  OtaRunner({this.idHint, required this.onProgress});

  void cancel() => _cancel = true;
  void _p(OtaPhase ph, String m, [double pct = 0]) => onProgress(OtaProgress(ph, pct, m));

  // รันทั้งกระบวนการ: สแกน -> ต่อ -> สตรีม -> ตรวจ -> รีบูต
  // ต้องเรียก "เข้าโหมด OTA" (enterOtaMode) ก่อนเรียก run() แล้วเกจรีบูต
  Future<bool> run(Uint8List fw, int expectCrc) async {
    BluetoothDevice? dev;
    StreamSubscription? scanSub, notifSub, connSub;
    final result = Completer<int>(); // รหัสผลลัพธ์ status จาก notify
    try {
      // 1) รอเกจรีบูตเข้าโหมด OTA แล้วสแกนหา
      _p(OtaPhase.scanning, 'กำลังค้นหาเกจในโหมดอัปเดต...');
      await Future.delayed(const Duration(milliseconds: 2500)); // รอรีบูต
      dev = await _findOtaDevice();
      if (dev == null) { _p(OtaPhase.error, 'หาเกจในโหมดอัปเดตไม่เจอ (ลองใหม่/ขยับเข้าใกล้)'); return false; }

      // 2) ต่อ + ค้น characteristic OTA
      _p(OtaPhase.connecting, 'กำลังเชื่อมต่อ...');
      await dev.connect(timeout: const Duration(seconds: 15), autoConnect: false);
      try { await dev.requestMtu(185); } catch (_) {}
      final services = await dev.discoverServices();
      BluetoothCharacteristic? ctrl, data;
      for (final s in services) {
        if (s.uuid != kOtaSvc) continue;
        for (final ch in s.characteristics) {
          if (ch.uuid == kOtaCtrl) ctrl = ch;
          if (ch.uuid == kOtaData) data = ch;
        }
      }
      if (ctrl == null || data == null) {
        _p(OtaPhase.error, 'เกจตัวนี้ยังไม่รองรับ OTA (ต้องแฟลชตัวรับ OTA ด้วยสายก่อน)');
        await dev.disconnect();
        return false;
      }

      // ติดตามหลุดการเชื่อมต่อ (ช่วงรีบูตจะหลุดเอง = ปกติ)
      bool rebooting = false;
      connSub = dev.connectionState.listen((s) {
        if (s == BluetoothConnectionState.disconnected && !rebooting && !result.isCompleted) {
          result.complete(-100); // หลุดกลางคัน
        }
      });

      // 3) รับ notify สถานะ
      int acked = 0;
      await ctrl.setNotifyValue(true);
      notifSub = ctrl.onValueReceived.listen((v) {
        if (v.isEmpty) return;
        final st = v[0];
        if (st == _stAck && v.length >= 5) {
          acked = v[1] | (v[2] << 8) | (v[3] << 16) | (v[4] << 24);
        } else if (st == _stOk) {
          rebooting = true;
          if (!result.isCompleted) result.complete(0);
        } else if (st == _stErr) {
          if (!result.isCompleted) result.complete(v.length >= 2 ? v[1] : 99);
        } else if (st == _stReady) {
          // เริ่มสตรีมได้ (เราตั้งธงด้านล่าง)
        }
      });

      // 4) START
      final size = fw.length;
      final startFrame = <int>[
        _ctlStart,
        size & 255, (size >> 8) & 255, (size >> 16) & 255, (size >> 24) & 255,
        expectCrc & 255, (expectCrc >> 8) & 255, (expectCrc >> 16) & 255, (expectCrc >> 24) & 255,
      ];
      await ctrl.write(startFrame, withoutResponse: false);
      // รอ READY (notify) สั้นๆ
      await Future.delayed(const Duration(milliseconds: 400));

      // 5) สตรีมข้อมูล + flow control (ไม่ส่งล้ำ ACK เกิน window)
      final chunk = (dev.mtuNow - 4).clamp(20, 200).toInt();
      const window = 16 * 1024; // ส่งนำ ACK ได้ไม่เกิน 16KB
      int sent = 0;
      final canNoResp = data.properties.writeWithoutResponse;
      final tStart = DateTime.now();
      while (sent < size) {
        if (_cancel) { try { await ctrl.write([_ctlAbort]); } catch (_) {} _p(OtaPhase.error, 'ยกเลิกแล้ว'); await dev.disconnect(); return false; }
        if (result.isCompleted) break; // error/disconnect
        // รอถ้าส่งนำเกิน window
        int guard = 0;
        while (sent - acked > window && !result.isCompleted) {
          await Future.delayed(const Duration(milliseconds: 8));
          if (++guard > 1500) { // ~12s ไม่มี ACK = ค้าง
            _p(OtaPhase.error, 'เกจไม่ตอบสนอง (ค้างระหว่างเขียน)');
            try { await ctrl.write([_ctlAbort]); } catch (_) {}
            await dev.disconnect();
            return false;
          }
        }
        final end = (sent + chunk > size) ? size : sent + chunk;
        await data.write(fw.sublist(sent, end), withoutResponse: canNoResp);
        sent = end;
        final pct = sent / size;
        final secs = DateTime.now().difference(tStart).inMilliseconds / 1000.0;
        final kbps = secs > 0 ? (sent / 1024 / secs) : 0;
        _p(OtaPhase.uploading, 'กำลังส่งเฟิร์มแวร์  ${(pct * 100).toStringAsFixed(0)}%  (${kbps.toStringAsFixed(0)} KB/s)', pct);
      }

      if (!result.isCompleted) {
        // 6) END -> รอผลตรวจ
        _p(OtaPhase.verifying, 'ส่งครบแล้ว กำลังตรวจไฟล์...', 1);
        await ctrl.write([_ctlEnd], withoutResponse: false);
      }

      final code = await result.future.timeout(const Duration(seconds: 30), onTimeout: () => 98);
      if (code == 0) {
        _p(OtaPhase.rebooting, 'อัปเดตสำเร็จ! เกจกำลังรีสตาร์ท...', 1);
        try { await dev.disconnect(); } catch (_) {}
        await Future.delayed(const Duration(seconds: 2));
        _p(OtaPhase.done, 'อัปเดตเกจเรียบร้อย ✓');
        return true;
      } else if (code == -100) {
        _p(OtaPhase.error, 'การเชื่อมต่อหลุดระหว่างอัปเดต');
      } else if (code == 98) {
        _p(OtaPhase.error, 'หมดเวลารอผลตรวจไฟล์');
      } else {
        _p(OtaPhase.error, otaErrText(code));
      }
      try { await dev.disconnect(); } catch (_) {}
      return false;
    } catch (e) {
      _p(OtaPhase.error, 'ผิดพลาด: $e');
      try { await dev?.disconnect(); } catch (_) {}
      return false;
    } finally {
      await scanSub?.cancel();
      await notifSub?.cancel();
      await connSub?.cancel();
    }
  }

  // สแกนหาเกจที่โฆษณาเซอร์วิส OTA (จับคู่ด้วยชื่อถ้ามี)
  Future<BluetoothDevice?> _findOtaDevice() async {
    final done = Completer<BluetoothDevice?>();
    StreamSubscription? sub;
    try {
      sub = FlutterBluePlus.scanResults.listen((results) {
        for (final r in results) {
          final sameId = idHint != null && idHint!.isNotEmpty && r.device.remoteId.str == idHint;
          final nm = r.advertisementData.advName.isNotEmpty ? r.advertisementData.advName : r.device.platformName;
          final looksLikeGauge = nm.toUpperCase().contains('TIWSHOP');
          if ((sameId || looksLikeGauge) && !done.isCompleted) {
            done.complete(r.device);
          }
        }
      });
      await FlutterBluePlus.startScan(
        withServices: [kOtaSvc],
        timeout: const Duration(seconds: 12),
      );
      final dev = await done.future.timeout(const Duration(seconds: 13), onTimeout: () => null);
      return dev;
    } catch (_) {
      return null;
    } finally {
      await sub?.cancel();
      try { await FlutterBluePlus.stopScan(); } catch (_) {}
    }
  }
}

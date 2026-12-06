import 'dart:typed_data';

import 'package:adb_tool/models/android_crash.dart';
import 'package:adb_tool/services/api_client.dart';
import 'package:dio/dio.dart';

mixin AndroidCrashApi on ApiBase {
  Future<AndroidCrashListResult> listAndroidCrashes({String? serial}) async {
    final query = <String, dynamic>{};
    if (serial != null && serial.isNotEmpty) {
      // Use `deviceSerial` instead of `serial` so ApiBase's online-device
      // interceptor does not block viewing persisted crash logs while offline.
      query['deviceSerial'] = serial;
    }
    final resp = await dio.get('/api/android/crashes', queryParameters: query);
    if (!isOk(resp)) {
      throw Exception(errorMessage(resp));
    }
    final data = responseMap(resp);
    final rawList = data['crashes'] as List? ?? const [];
    final crashes = rawList
        .whereType<Map>()
        .map((m) => AndroidCrashRecord.fromJson(Map<String, dynamic>.from(m)))
        .toList();
    final watching = (data['watching'] as List? ?? const [])
        .map((e) => e.toString())
        .toList();
    return AndroidCrashListResult(
      crashes: crashes,
      enabled: data['enabled'] != false,
      watching: watching,
      storageDir: data['storageDir']?.toString() ?? '',
    );
  }

  Future<AndroidCrashDetail> getAndroidCrashDetail(String id) async {
    final resp =
        await dio.get('/api/android/crash', queryParameters: {'id': id});
    if (!isOk(resp)) {
      throw Exception(errorMessage(resp));
    }
    final data = responseMap(resp);
    final rawCrash = data['crash'] as Map? ?? const {};
    return AndroidCrashDetail(
      crash: AndroidCrashRecord.fromJson(Map<String, dynamic>.from(rawCrash)),
      content: data['content']?.toString() ?? '',
      logPath: data['logPath']?.toString() ?? '',
    );
  }

  Future<Uint8List> downloadAndroidCrashLog(String id) async {
    final resp = await dio.get<List<int>>(
      '/api/android/crash/download',
      queryParameters: {'id': id},
      options: Options(responseType: ResponseType.bytes),
    );
    return Uint8List.fromList(resp.data ?? const []);
  }

  Future<void> deleteAndroidCrash(String id) async {
    final resp =
        await dio.delete('/api/android/crash', queryParameters: {'id': id});
    if (!isOk(resp)) {
      throw Exception(errorMessage(resp));
    }
  }

  Future<int> clearAndroidCrashes({String? serial}) async {
    final query = <String, dynamic>{};
    if (serial != null && serial.isNotEmpty) {
      query['deviceSerial'] = serial;
    }
    final resp =
        await dio.post('/api/android/crashes/clear', queryParameters: query);
    if (!isOk(resp)) {
      throw Exception(errorMessage(resp));
    }
    final data = responseMap(resp);
    return (data['removed'] as num?)?.toInt() ?? 0;
  }

  Future<bool> setAndroidCrashWatcherEnabled(bool enabled) async {
    final resp = await dio.post(
      '/api/android/crash-watcher/toggle',
      data: {'enabled': enabled},
    );
    if (!isOk(resp)) {
      throw Exception(errorMessage(resp));
    }
    final data = responseMap(resp);
    return data['enabled'] == true;
  }
}

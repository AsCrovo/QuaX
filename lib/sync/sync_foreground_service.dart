import 'dart:io';

import 'package:flutter/services.dart';

/// Thin Dart bridge to `SyncForegroundService` on Android. No-ops gracefully on non-Android platforms.
class SyncForegroundServiceBridge {
  static const MethodChannel _channel = MethodChannel('com.ascrovo.quax/sync_service');

  static bool _handlerInstalled = false;
  static void Function()? _onNetworkAvailable;

  const SyncForegroundServiceBridge();

  bool get _supported => Platform.isAndroid;

  /// Registers a callback fired by Android's `ConnectivityManager.NetworkCallback` when the
  /// default network becomes available again.
  void setOnNetworkAvailable(void Function()? callback) {
    if (!_supported) return;
    _onNetworkAvailable = callback;
    if (callback != null && !_handlerInstalled) {
      _handlerInstalled = true;
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'onNetworkAvailable') {
          _onNetworkAvailable?.call();
        }
      });
    }
  }

  Future<bool> startService({
    required String title,
    required String text,
    bool autoStart = true,
  }) async {
    if (!_supported) return false;
    final result = await _channel.invokeMethod<bool>('startService', {
      'title': title,
      'text': text,
      'autoStart': autoStart,
    });
    return result ?? false;
  }

  Future<void> stopService() async {
    if (!_supported) return;
    await _channel.invokeMethod<void>('stopService');
  }

  Future<void> updateNotification({required String title, required String text}) async {
    if (!_supported) return;
    await _channel.invokeMethod<void>('updateNotification', {'title': title, 'text': text});
  }

  Future<void> acquireWakeLock({Duration timeout = const Duration(minutes: 5)}) async {
    if (!_supported) return;
    await _channel.invokeMethod<void>('acquireWakeLock', {'timeoutMs': timeout.inMilliseconds});
  }

  Future<void> releaseWakeLock() async {
    if (!_supported) return;
    await _channel.invokeMethod<void>('releaseWakeLock');
  }

  Future<bool> isIgnoringBatteryOptimizations() async {
    if (!_supported) return true;
    return await _channel.invokeMethod<bool>('isIgnoringBatteryOptimizations') ?? false;
  }

  Future<void> requestIgnoreBatteryOptimizations() async {
    if (!_supported) return;
    await _channel.invokeMethod<void>('requestIgnoreBatteryOptimizations');
  }

  Future<bool> isServiceRunning() async {
    if (!_supported) return false;
    return await _channel.invokeMethod<bool>('isServiceRunning') ?? false;
  }

  Future<void> setAutoStart(bool enabled) async {
    if (!_supported) return;
    await _channel.invokeMethod<void>('setAutoStart', {'enabled': enabled});
  }
}

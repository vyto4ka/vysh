import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../domain/ports/background_sessions.dart';

/// Android: foreground-сервис с уведомлением держит процесс, пока есть
/// живые сессии (wake lock сервис берёт сам). На остальных платформах - ничего.
class AndroidBackgroundSessions implements BackgroundSessions {
  const AndroidBackgroundSessions({@visibleForTesting bool? debugIsAndroid})
    : _debugIsAndroid = debugIsAndroid;

  final bool? _debugIsAndroid;

  static const _channel = MethodChannel('uwu.vyto4ka.vysh/wakelock');

  bool get _android {
    final override = _debugIsAndroid;
    if (override != null) return override;
    if (kIsWeb) return false;
    try {
      return Platform.isAndroid;
    } catch (_) {
      return false;
    }
  }

  @override
  void active(String title) {
    if (!_android) return;
    _channel
        .invokeMethod<bool>('acquire', {'title': title})
        .catchError((_) => false);
  }

  @override
  void idle() {
    if (!_android) return;
    _channel.invokeMethod<bool>('release').catchError((_) => false);
  }

  @override
  void setDisconnectHandler(void Function()? onDisconnect) {
    if (!_android) return;
    if (onDisconnect == null) {
      _channel.setMethodCallHandler(null);
      return;
    }
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'disconnect') {
        onDisconnect();
      }
    });
  }
}

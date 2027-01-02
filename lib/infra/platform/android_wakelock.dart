import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../domain/ports/background_sessions.dart';

/// Android: foreground-сервис с уведомлением держит процесс, пока есть
/// живые сессии (wake lock сервис берёт сам).
/// iOS: при уходе в фон запрашивает `beginBackgroundTask` (~30 с), чтобы
/// переключение в менеджер паролей/2FA не обрывало активные SSH-сессии.
/// На остальных платформах - ничего.
class AndroidBackgroundSessions implements BackgroundSessions {
  const AndroidBackgroundSessions({
    @visibleForTesting bool? debugIsAndroid,
    @visibleForTesting bool? debugIsIOS,
  }) : _debugIsAndroid = debugIsAndroid,
       _debugIsIOS = debugIsIOS;

  final bool? _debugIsAndroid;
  final bool? _debugIsIOS;

  static const _channel = MethodChannel('uwu.vyto4ka.vysh/wakelock');

  bool get _mobile {
    final androidOverride = _debugIsAndroid;
    final iosOverride = _debugIsIOS;
    if (androidOverride != null || iosOverride != null) {
      return (androidOverride ?? false) || (iosOverride ?? false);
    }
    if (kIsWeb) return false;
    try {
      return Platform.isAndroid || Platform.isIOS;
    } catch (_) {
      return false;
    }
  }

  @override
  void active(String title) {
    if (!_mobile) return;
    _channel
        .invokeMethod<bool>('acquire', {'title': title})
        .catchError((_) => false);
  }

  @override
  void idle() {
    if (!_mobile) return;
    _channel.invokeMethod<bool>('release').catchError((_) => false);
  }

  @override
  void setDisconnectHandler(void Function()? onDisconnect) {
    if (!_mobile) return;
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

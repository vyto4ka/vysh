import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vysh/app/controllers/tabs_controller.dart';
import 'package:vysh/app/controllers/transfer_queue.dart';
import 'package:vysh/app/dependencies.dart';
import 'package:vysh/domain/models/host.dart';
import 'package:vysh/domain/models/session_tab.dart';
import 'package:vysh/domain/ports/background_sessions.dart';
import 'package:vysh/domain/ports/document_store.dart';
import 'package:vysh/domain/ports/secret_store.dart';
import 'package:vysh/domain/ports/session_prompts.dart';
import 'package:vysh/domain/ports/sftp.dart';
import 'package:vysh/domain/ports/ssh_transport.dart';
import 'package:vysh/infra/platform/android_wakelock.dart';

class _MemDoc implements DocumentStore {
  Object? _data;
  @override
  Object? readSync() => _data;
  @override
  Future<bool> write(Object? data) async {
    _data = data;
    return true;
  }
}

class _Secrets implements SecretStore {
  @override
  Future<String?> read(String key) async => 'pw';
  @override
  Future<void> write(String key, String value) async {}
  @override
  Future<void> delete(String key) async {}
}

class _Prompts implements SessionPrompts {
  @override
  Future<bool> confirmHostKey(
    Host host, {
    required String type,
    required String fingerprint,
    String? previous,
  }) async => true;

  @override
  Future<SecretAnswer?> askPassword(
    Host host, {
    bool retry = false,
    bool canRemember = true,
  }) async => null;

  @override
  Future<SecretAnswer?> askPassphrase(
    Host host,
    String keyLabel, {
    bool retry = false,
  }) async => null;

  @override
  Future<List<String>?> askInteractive(
    Host host,
    String name,
    String instruction,
    List<SshPrompt> prompts,
  ) async => null;
}

class _FakeBackgroundSessions implements BackgroundSessions {
  final events = <String>[];
  void Function()? onDisconnect;

  @override
  void active(String title) => events.add('active:$title');

  @override
  void idle() => events.add('idle');

  @override
  void setDisconnectHandler(void Function()? handler) {
    onDisconnect = handler;
  }

  void triggerNotificationDisconnect() => onDisconnect?.call();
}

class _FakeShell implements SshShell {
  bool closed = false;
  final _out = StreamController<Uint8List>.broadcast();
  final _done = Completer<void>();

  void emit(String text) => _out.add(Uint8List.fromList(utf8.encode(text)));

  @override
  Stream<Uint8List> get output => _out.stream;

  @override
  Future<void> get done => _done.future;

  @override
  void close() {
    if (closed) return;
    closed = true;
    if (!_done.isCompleted) _done.complete();
    _out.close();
  }

  @override
  void resize(int columns, int rows) {}

  @override
  void write(Uint8List data) {}
}

class _FakeTransport implements SshTransport {
  _FakeTransport(this.shell);
  final _FakeShell shell;
  bool closed = false;
  final _done = Completer<void>();

  @override
  Future<SshShell> openShell({required int columns, required int rows}) async =>
      shell;

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Future<void> get done => _done.future;

  @override
  String? get serverVersion => 'OpenSSH_test';

  @override
  Future<String> exec(
    String command, {
    Duration timeout = const Duration(seconds: 10),
  }) async => '';

  @override
  Future<SftpSession> openSftp() async => throw UnimplementedError();
}

class _RoutingConnector implements SshConnector {
  _RoutingConnector(this.handler);
  final Future<SshTransport> Function(SshConnectRequest req) handler;

  @override
  Future<SshTransport> connect(SshConnectRequest request) => handler(request);

  @override
  bool isKeyEncrypted(String pem) => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AndroidBackgroundSessions MethodChannel', () {
    const channel = MethodChannel('uwu.vyto4ka.vysh/wakelock');
    final calls = <MethodCall>[];

    setUp(() {
      calls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return true;
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('acquire, release и входящий disconnect по каналу', () async {
      const bg = AndroidBackgroundSessions(debugIsAndroid: true);
      var disconnected = 0;
      bg.setDisconnectHandler(() => disconnected++);

      bg.active('root@10.0.0.1');
      bg.idle();
      await Future<void>.delayed(Duration.zero);

      expect(calls.map((c) => c.method), ['acquire', 'release']);
      expect(calls.first.arguments, {'title': 'root@10.0.0.1'});

      final codec = const StandardMethodCodec();
      final data = codec.encodeMethodCall(const MethodCall('disconnect'));
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(channel.name, data, (_) {});

      expect(disconnected, 1);

      bg.setDisconnectHandler(null);
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(channel.name, data, (_) {});
      expect(disconnected, 1);
    });
  });

  group('Отключение по кнопке из уведомления', () {
    test(
      'разрывает живую сессию, отменяет SFTP-передачи, оставляет вкладку и позволяет переподключиться',
      () async {
        final bg = _FakeBackgroundSessions();
        final shells = <_FakeShell>[];
        final transports = <_FakeTransport>[];
        final connector = _RoutingConnector((_) async {
          final shell = _FakeShell();
          final transport = _FakeTransport(shell);
          shells.add(shell);
          transports.add(transport);
          return transport;
        });

        final container = ProviderContainer(
          overrides: [
            backgroundSessionsProvider.overrideWithValue(bg),
            sshConnectorProvider.overrideWithValue(connector),
            secretStoreProvider.overrideWithValue(_Secrets()),
            sessionPromptsProvider.overrideWithValue(_Prompts()),
            documentStoreProvider.overrideWith((ref, name) => _MemDoc()),
          ],
        );
        addTearDown(container.dispose);

        final ctrl = container.read(tabsProvider.notifier);
        const host = Host(
          id: 'h1',
          label: 'Prod',
          address: '10.0.0.5',
          username: 'root',
        );
        ctrl.openHost(host);
        await Future<void>.delayed(const Duration(milliseconds: 80));

        final tab = container.read(tabsProvider).tabs.single;
        expect(tab.status, SessionStatus.ready);
        expect(bg.events.last, 'active:root@10.0.0.5');

        final session = ctrl.sessionOf(tab.id)!;
        shells.single.emit('hello from server\r\n');
        await Future<void>.delayed(const Duration(milliseconds: 10));

        final transferCompleter = Completer<void>();
        var transferCancelled = false;
        container
            .read(transferQueueProvider.notifier)
            .enqueue(
              tabId: tab.id,
              direction: TransferDirection.download,
              name: 'dump.sql',
              localPath: '/tmp/dump.sql',
              remotePath: '/root/dump.sql',
              total: 100,
              run: (cancel, _) {
                cancel.onCancel(() {
                  transferCancelled = true;
                  if (!transferCompleter.isCompleted) {
                    transferCompleter.completeError(const TransferCancelled());
                  }
                });
                return transferCompleter.future;
              },
            );
        await Future<void>.delayed(const Duration(milliseconds: 10));

        // Имитируем нажатие кнопки «Отключиться» в шторке уведомлений Android.
        bg.triggerNotificationDisconnect();
        await Future<void>.delayed(const Duration(milliseconds: 10));

        final afterTab = container.read(tabsProvider).tabs.single;
        expect(afterTab.status, SessionStatus.closed);
        expect(transports.single.closed, isTrue);
        expect(shells.single.closed, isTrue);
        expect(transferCancelled, isTrue);
        expect(session.lastFailure, isNull);
        expect(session.droppedAfterReady, isFalse);
        expect(
          session.terminal.buffer.getText(),
          contains('hello from server'),
        );
        expect(bg.events.last, 'idle');

        // Переподключение на оставшейся вкладке работает штатно.
        ctrl.reconnect(tab.id);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(
          container.read(tabsProvider).tabs.single.status,
          SessionStatus.ready,
        );
        expect(transports, hasLength(2));
        expect(bg.events.last, 'active:root@10.0.0.5');
      },
    );

    test(
      'прерывает зависшее подключение, не ломает последующий reconnect и не трогает вкладки в lost',
      () async {
        final bg = _FakeBackgroundSessions();
        var pendingCancelled = false;
        var allowConnect = false;

        final connector = _RoutingConnector((req) async {
          if (req.address == 'broken.example') {
            throw const SshFailure(SshError.dnsFailed, {
              'host': 'broken.example',
            });
          }
          if (!allowConnect) {
            final hang = Completer<SshTransport>();
            req.cancelled?.then((_) {
              pendingCancelled = true;
              if (!hang.isCompleted) {
                hang.completeError(const SshFailure(SshError.cancelled));
              }
            });
            return hang.future;
          }
          return _FakeTransport(_FakeShell());
        });

        final container = ProviderContainer(
          overrides: [
            backgroundSessionsProvider.overrideWithValue(bg),
            sshConnectorProvider.overrideWithValue(connector),
            secretStoreProvider.overrideWithValue(_Secrets()),
            sessionPromptsProvider.overrideWithValue(_Prompts()),
            documentStoreProvider.overrideWith((ref, name) => _MemDoc()),
          ],
        );
        addTearDown(container.dispose);

        final ctrl = container.read(tabsProvider.notifier);
        ctrl.openHost(
          const Host(id: 'bad', label: '', address: 'broken.example'),
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));
        final lostTab = container.read(tabsProvider).tabs.first;
        expect(lostTab.status, SessionStatus.lost);
        expect(
          ctrl.sessionOf(lostTab.id)!.lastFailure?.error,
          SshError.dnsFailed,
        );

        ctrl.openHost(
          const Host(id: 'slow', label: '', address: 'slow.example'),
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));
        final slowTab = container.read(tabsProvider).tabs.last;
        expect(slowTab.status, SessionStatus.connecting);

        bg.triggerNotificationDisconnect();
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(pendingCancelled, isTrue);
        final tabs = container.read(tabsProvider).tabs;
        expect(tabs[0].status, SessionStatus.lost);
        expect(
          ctrl.sessionOf(tabs[0].id)!.lastFailure?.error,
          SshError.dnsFailed,
        );
        expect(tabs[1].status, SessionStatus.closed);
        expect(bg.events.last, 'idle');

        allowConnect = true;
        ctrl.reconnect(slowTab.id);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(
          container.read(tabsProvider).tabs[1].status,
          SessionStatus.ready,
        );
      },
    );

    test(
      'закрытие первой из двух подключённых вкладок обновляет заголовок уведомления на вторую',
      () async {
        final bg = _FakeBackgroundSessions();
        final connector = _RoutingConnector(
          (_) async => _FakeTransport(_FakeShell()),
        );

        final container = ProviderContainer(
          overrides: [
            backgroundSessionsProvider.overrideWithValue(bg),
            sshConnectorProvider.overrideWithValue(connector),
            secretStoreProvider.overrideWithValue(_Secrets()),
            sessionPromptsProvider.overrideWithValue(_Prompts()),
            documentStoreProvider.overrideWith((ref, name) => _MemDoc()),
          ],
        );
        addTearDown(container.dispose);

        final ctrl = container.read(tabsProvider.notifier);
        ctrl.openHost(
          const Host(
            id: 'h1',
            label: '',
            address: 'first.example',
            username: 'u1',
          ),
        );
        ctrl.openHost(
          const Host(
            id: 'h2',
            label: '',
            address: 'second.example',
            username: 'u2',
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 90));

        final tabs = container.read(tabsProvider).tabs;
        expect(tabs.every((t) => t.status == SessionStatus.ready), isTrue);

        ctrl.close(tabs.first.id);
        expect(bg.events.last, 'active:u2@second.example');

        ctrl.close(tabs.last.id);
        expect(bg.events.last, 'idle');
      },
    );

    test(
      'мгновенное отключение до 50 мс и при пакетном openHosts отменяет отложенный старт',
      () async {
        final bg = _FakeBackgroundSessions();
        var connectCalls = 0;
        final connector = _RoutingConnector((_) async {
          connectCalls++;
          return _FakeTransport(_FakeShell());
        });

        final container = ProviderContainer(
          overrides: [
            backgroundSessionsProvider.overrideWithValue(bg),
            sshConnectorProvider.overrideWithValue(connector),
            secretStoreProvider.overrideWithValue(_Secrets()),
            sessionPromptsProvider.overrideWithValue(_Prompts()),
            documentStoreProvider.overrideWith((ref, name) => _MemDoc()),
          ],
        );
        addTearDown(container.dispose);

        final ctrl = container.read(tabsProvider.notifier);
        ctrl.openHosts(const [
          Host(id: 'b1', label: '', address: 'one.example'),
          Host(id: 'b2', label: '', address: 'two.example'),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 10));

        // Первая вкладка уже создана, но 50 мс ещё не вышли; вторая ещё в очереди openHosts.
        expect(container.read(tabsProvider).tabs, hasLength(1));
        bg.triggerNotificationDisconnect();

        await Future<void>.delayed(const Duration(milliseconds: 220));
        expect(connectCalls, 0);
        expect(container.read(tabsProvider).tabs, hasLength(1));
        expect(
          container.read(tabsProvider).tabs.single.status,
          SessionStatus.closed,
        );
        expect(bg.events.last, 'idle');
      },
    );
  });
}

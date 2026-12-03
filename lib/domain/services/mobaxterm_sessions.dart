library;

import 'dart:convert';
import 'dart:typed_data';

import '../models/host.dart';

/// Разбор и генерация файлов сессий MobaXterm (`.mxtsessions`, `.moba`,
/// секции `[Bookmarks*]` из `MobaXterm.ini`).
///
/// Формат основан на INI с разделителями строк CRLF (`\r\n`). Значение каждой
/// записи состоит из блоков через `#`:
/// `<reconn>#<icon>#<typeSettings%>#<termSettings%>#<startMode>#<comment>#<tabColor>`.

/// Максимальный размер импортируемого файла сессий (16 МБ).
const int mxtMaxFileBytes = 16 * 1024 * 1024;

/// Цвет карточки хоста в vysh по умолчанию.
const int _defaultHostColor = 0xFF6750A4;

/// Delphi `clNone` (`0x1FFFFFFF`) — значение «цвет вкладки по умолчанию» в MobaXterm.
const int _mxtClNone = 0x1FFFFFFF;

enum MxtImportError { tooLarge, invalidFormat, noSshSessions }

class MxtImportException implements Exception {
  const MxtImportException(this.error, {this.skippedNonSsh = 0});

  final MxtImportError error;
  final int skippedNonSsh;

  @override
  String toString() =>
      'MxtImportException(${error.name}, skippedNonSsh: $skippedNonSsh)';
}

/// Известные типы сессий MobaXterm (индекс 0 первой `%`-группы).
enum MxtSessionType {
  ssh('0', 109),
  telnet('1', 98),
  rsh('2', 100),
  xdmcp('3', 88),
  rdp('4', 91),
  vnc('5', 128),
  ftp('6', 130),
  sftp('7', 140),
  serial('8', 131),
  file('9', 84),
  shell('10', 97),
  browser('11', 313),
  mosh('12', 145),
  s3('13', 343),
  wsl('14', 151),
  other('', 109);

  const MxtSessionType(this.code, this.defaultIcon);

  final String code;
  final int defaultIcon;

  static MxtSessionType fromCode(String code) {
    for (final v in values) {
      if (v != other && v.code == code) return v;
    }
    return other;
  }
}

/// Режим открытия сессии (5-й `#`-блок).
enum MxtStartMode {
  normalTab(0),
  detachedTab(1),
  maximizedDetachedTab(2),
  fullscreen(3);

  const MxtStartMode(this.code);
  final int code;

  static MxtStartMode fromCode(String raw) {
    final parsed = int.tryParse(raw.trim());
    for (final mode in values) {
      if (mode.code == parsed) return mode;
    }
    return normalTab;
  }
}

/// Полный набор полей SSH-сессии MobaXterm (индексы `0..38` первой `%`-группы).
class MxtSshSettings {
  const MxtSshSettings({
    required this.remoteHost,
    this.port = 22,
    this.username = '',
    this.x11Forwarding = true,
    this.compression = true,
    this.executeCommand = '',
    this.gatewayHosts = const [],
    this.gatewayPorts = const [],
    this.gatewayUsers = const [],
    this.stayConnectedAfterCmd = false,
    this.specifyUsername = false,
    this.remoteEnvironment = 0,
    this.privateKeyPath = '',
    this.gatewayPrivateKeys = const [],
    this.sshBrowserEnabled = true,
    this.followSshPath = true,
    this.proxyType = 0,
    this.proxyHost = '',
    this.proxyPort = 1080,
    this.proxyLogin = '',
    this.adaptLocales = false,
    this.scpOverSftp = false,
    this.fileBrowserProtocol = 1,
    this.proxyCommand = '',
    this.sshProtocolVersion = 0,
    this.kexAlgorithms = '',
    this.hostKeyTypes = '',
    this.ciphers = '',
    this.disconnectIfTrivialAuth = false,
    this.preferKnownHostKeys = true,
    this.attemptSshAgent = true,
    this.allowAgentForwarding = false,
    this.certificatePath = '',
    this.hostCertificatePath = '',
    this.chokesOnFullKexInit = false,
  });

  final String remoteHost;
  final int port;
  final String username;
  final bool x11Forwarding;
  final bool compression;
  final String executeCommand;
  final List<String> gatewayHosts;
  final List<int> gatewayPorts;
  final List<String> gatewayUsers;
  final bool stayConnectedAfterCmd;
  final bool specifyUsername;
  final int remoteEnvironment;
  final String privateKeyPath;
  final List<String> gatewayPrivateKeys;
  final bool sshBrowserEnabled;
  final bool followSshPath;
  final int proxyType;
  final String proxyHost;
  final int proxyPort;
  final String proxyLogin;
  final bool adaptLocales;
  final bool scpOverSftp;
  final int fileBrowserProtocol;
  final String proxyCommand;
  final int sshProtocolVersion;
  final String kexAlgorithms;
  final String hostKeyTypes;
  final String ciphers;
  final bool disconnectIfTrivialAuth;
  final bool preferKnownHostKeys;
  final bool attemptSshAgent;
  final bool allowAgentForwarding;
  final String certificatePath;
  final String hostCertificatePath;
  final bool chokesOnFullKexInit;

  static MxtSshSettings? tryParse(List<String> f) {
    if (f.isEmpty || f[0].trim() != '0') return null;
    String at(int i, [String def = '']) => i < f.length ? f[i] : def;

    final host = _cleanAddress(at(1));
    if (host.isEmpty) return null;

    final parsedPort = int.tryParse(at(2, '22').trim());
    final port = parsedPort != null && parsedPort >= 1 && parsedPort <= 65535
        ? parsedPort
        : 22;

    final rawUser = at(3).trim();
    final username = rawUser == '<default>' ? '' : rawUser;

    final gwHosts = _splitPipe(at(8)).where((s) => s.isNotEmpty).toList();
    final gwPorts = _splitPipe(
      at(9),
    ).where((s) => s.isNotEmpty).map((s) => int.tryParse(s) ?? 22).toList();
    final gwUsers = _splitPipe(at(10)).where((s) => s.isNotEmpty).toList();
    final gwKeys = f.length > 15 && at(15).isNotEmpty
        ? _splitPipe(at(15)).map(_decodeMxtPath).toList()
        : const <String>[];

    final pType = int.tryParse(at(19, '0')) ?? 0;
    final defaultProxyPort = (pType == 6 || pType == 7) ? 22 : 1080;

    return MxtSshSettings(
      remoteHost: host,
      port: port,
      username: username,
      x11Forwarding: _mxtBool(at(5), defaultValue: true),
      compression: _mxtBool(at(6), defaultValue: true),
      executeCommand: _unescapeCommand(at(7)),
      gatewayHosts: gwHosts,
      gatewayPorts: gwPorts,
      gatewayUsers: gwUsers,
      stayConnectedAfterCmd: _mxtBool(at(11), defaultValue: false),
      specifyUsername: _mxtBool(at(12), defaultValue: username.isNotEmpty),
      remoteEnvironment: int.tryParse(at(13, '0')) ?? 0,
      privateKeyPath: _decodeMxtPath(at(14).trim()),
      gatewayPrivateKeys: gwKeys,
      sshBrowserEnabled: _mxtBool(at(16), defaultValue: true),
      followSshPath: _mxtBool(at(17), defaultValue: true),
      proxyType: pType,
      proxyHost: at(20).trim(),
      proxyPort: int.tryParse(at(21)) ?? defaultProxyPort,
      proxyLogin: at(22).trim(),
      adaptLocales: _mxtBool(at(23), defaultValue: false),
      scpOverSftp: _mxtBool(at(24), defaultValue: false),
      fileBrowserProtocol: int.tryParse(at(25, '1')) ?? 1,
      proxyCommand: _unescapeProxyCommand(at(26)),
      sshProtocolVersion: int.tryParse(at(27, '0')) ?? 0,
      kexAlgorithms: at(28),
      hostKeyTypes: at(29),
      ciphers: at(30),
      disconnectIfTrivialAuth: _mxtBool(at(31), defaultValue: false),
      preferKnownHostKeys: _mxtBool(at(32), defaultValue: true),
      attemptSshAgent: _mxtBool(at(33), defaultValue: true),
      allowAgentForwarding: _mxtBool(at(34), defaultValue: false),
      certificatePath: _decodeMxtPath(at(35).trim()),
      hostCertificatePath: _decodeMxtPath(at(36).trim()),
      chokesOnFullKexInit: _mxtBool(at(37), defaultValue: false),
    );
  }

  /// Сериализовать в первую `%`-группу формата MobaXterm (38 полей `0..37`).
  String encode() {
    final user = _sanitizeField(username.trim());
    final hasUser = user.isNotEmpty;
    final fields = <String>[
      '0', // 0: SSH
      _sanitizeField(remoteHost.trim()), // 1: Remote host
      '$port', // 2: Port
      user, // 3: Username
      '', // 4: Reserved
      _encodeBool(x11Forwarding), // 5: X11-Forwarding
      _encodeBool(compression), // 6: Compression
      _escapeCommand(executeCommand), // 7: Execute command
      gatewayHosts.map(_sanitizeField).join('__PIPE__'), // 8: Gateway hosts
      gatewayPorts.map((p) => '$p').join('__PIPE__'), // 9: Gateway ports
      gatewayUsers.map(_sanitizeField).join('__PIPE__'), // 10: Gateway users
      _encodeBool(stayConnectedAfterCmd), // 11: Stay connected after command
      _encodeBool(hasUser || specifyUsername), // 12: Specify username
      '$remoteEnvironment', // 13: Remote environment
      _encodeMxtPath(_sanitizeField(privateKeyPath.trim())), // 14: Private key
      gatewayPrivateKeys
          .map((p) => _encodeMxtPath(_sanitizeField(p.trim())))
          .join('__PIPE__'), // 15: Gateway private keys
      _encodeBool(sshBrowserEnabled), // 16: SSH-browser
      _encodeBool(followSshPath), // 17: Follow SSH path
      '0', // 18: Reserved
      '$proxyType', // 19: Proxy type
      _sanitizeField(proxyHost), // 20: Proxy host
      '$proxyPort', // 21: Proxy port
      _sanitizeField(proxyLogin), // 22: Proxy login
      _encodeBool(adaptLocales), // 23: Adapt locales
      _encodeBool(scpOverSftp), // 24: SCP over SFTP
      '$fileBrowserProtocol', // 25: File browser protocol
      _escapeProxyCommand(proxyCommand), // 26: Local/SSH proxy command
      '$sshProtocolVersion', // 27: SSH protocol version
      _sanitizeField(kexAlgorithms), // 28: KEX algorithms
      _sanitizeField(hostKeyTypes), // 29: Host key types
      _sanitizeField(ciphers), // 30: Ciphers
      _encodeBool(disconnectIfTrivialAuth), // 31: Disconnect if trivial auth
      _encodeBool(preferKnownHostKeys), // 32: Prefer known hostkey algs
      _encodeBool(attemptSshAgent), // 33: Attempt SSH agent
      _encodeBool(allowAgentForwarding), // 34: Allow agent forwarding
      _encodeMxtPath(_sanitizeField(certificatePath.trim())), // 35: Cert
      _encodeMxtPath(
        _sanitizeField(hostCertificatePath.trim()),
      ), // 36: Host cert
      _encodeBool(chokesOnFullKexInit), // 37: Chokes on full KexInit
    ];
    return fields.join('%');
  }
}

/// Экспертные настройки терминала (подстрока индекса 28 второй `%`-группы, через `,`).
class MxtExpertTerminalSettings {
  const MxtExpertTerminalSettings({
    this.terminalFeatures = '10011111111100000000001',
    this.answerback = 'x2',
    this.autoCopySelection = true,
    this.addLeftDelimiters = '',
    this.addRightDelimiters = '',
    this.removeLeftDelimiters = '',
    this.removeRightDelimiters = '',
    this.reconnectKey = 'R',
    this.saveKey = 'S',
    this.exitKey = 'Any',
    this.bellType = 0,
    this.scrollbackLines,
  });

  final String terminalFeatures;
  final String answerback;
  final bool autoCopySelection;
  final String addLeftDelimiters;
  final String addRightDelimiters;
  final String removeLeftDelimiters;
  final String removeRightDelimiters;
  final String reconnectKey;
  final String saveKey;
  final String exitKey;
  final int bellType;
  final int? scrollbackLines;

  /// Проверить один из 23 булевых флагов (`0..22`) в [terminalFeatures].
  bool featureEnabled(int index) =>
      index >= 0 &&
      index < terminalFeatures.length &&
      terminalFeatures[index] == '1';

  static MxtExpertTerminalSettings? tryParse(String raw) {
    if (raw.trim().isEmpty) return null;
    final parts = raw.split(',');
    String at(int i, [String def = '']) => i < parts.length ? parts[i] : def;
    final sb = at(11).trim();
    return MxtExpertTerminalSettings(
      terminalFeatures: at(0, '10011111111100000000001'),
      answerback: at(1, 'x2'),
      autoCopySelection: at(2, '1') != '0',
      addLeftDelimiters: at(3),
      addRightDelimiters: at(4),
      removeLeftDelimiters: at(5),
      removeRightDelimiters: at(6),
      reconnectKey: at(7, 'R'),
      saveKey: at(8, 'S'),
      exitKey: at(9, 'Any'),
      bellType: int.tryParse(at(10, '0')) ?? 0,
      scrollbackLines: sb.isEmpty ? null : int.tryParse(sb),
    );
  }
}

/// Настройки терминала MobaXterm (вторая `%`-группа).
///
/// Если вместо `_Std_Colors_0_` в индексе 16 задана собственная 16-цветная
/// палитра, индекс 16 разворачивается в 16 `R,G,B`-полей, сдвигая хвост на +15.
class MxtTerminalSettings {
  const MxtTerminalSettings({
    this.fontName = 'MobaFont',
    this.fontSize = 10,
    this.fontBold = false,
    this.appendWindowsPath = true,
    this.charset = 15,
    this.foregroundRgb = '236,236,236',
    this.backgroundRgb = '30,30,30',
    this.cursorRgb = '180,180,192',
    this.cursorType = 0,
    this.backspaceSendsCtrlH = true,
    this.logOutput = false,
    this.logFolderPath = '',
    this.terminalType = 'xterm',
    this.lockTerminalTitle = true,
    this.colorScheme = '_Std_Colors_0_',
    this.customPalette = const [],
    this.columns = 80,
    this.rows = 24,
    this.forceFixedSize = false,
    this.syntaxHighlighting = 1,
    this.boldAsBright = true,
    this.customMacroType = '<none>',
    this.customMacroText = '',
    this.pasteDelay = 0,
    this.fontCharset = 0,
    this.fontAntialiasing = true,
    this.fontLigatures = false,
    this.expert,
  });

  final String fontName;
  final int fontSize;
  final bool fontBold;
  final bool appendWindowsPath;
  final int charset;
  final String foregroundRgb;
  final String backgroundRgb;
  final String cursorRgb;
  final int cursorType;
  final bool backspaceSendsCtrlH;
  final bool logOutput;
  final String logFolderPath;
  final String terminalType;
  final bool lockTerminalTitle;
  final String colorScheme;
  final List<String> customPalette;
  final int columns;
  final int rows;
  final bool forceFixedSize;
  final int syntaxHighlighting;
  final bool boldAsBright;
  final String customMacroType;
  final String customMacroText;
  final int pasteDelay;
  final int fontCharset;
  final bool fontAntialiasing;
  final bool fontLigatures;
  final MxtExpertTerminalSettings? expert;

  static MxtTerminalSettings parse(String raw) {
    if (raw.isEmpty) return const MxtTerminalSettings();
    final f = raw.split('%');
    String at(int i, [String def = '']) => i < f.length ? f[i] : def;

    final schemeField = at(16, '_Std_Colors_0_');
    final hasCustomPalette =
        _looksRgbTriplet(schemeField) && f.length >= 16 + 16;
    final shift = hasCustomPalette ? 15 : 0;
    final palette = hasCustomPalette ? f.sublist(16, 32) : const <String>[];

    return MxtTerminalSettings(
      fontName: at(0, 'MobaFont'),
      fontSize: int.tryParse(at(1, '10')) ?? 10,
      fontBold: _mxtBool(at(2), defaultValue: false),
      appendWindowsPath: _mxtBool(at(4), defaultValue: true),
      charset: int.tryParse(at(5, '15')) ?? 15,
      foregroundRgb: at(6, '236,236,236'),
      backgroundRgb: at(7, '30,30,30'),
      cursorRgb: at(8, '180,180,192'),
      cursorType: int.tryParse(at(9, '0')) ?? 0,
      backspaceSendsCtrlH: _mxtBool(at(10), defaultValue: true),
      logOutput: _mxtBool(at(11), defaultValue: false),
      logFolderPath: _decodeMxtPath(at(12)),
      terminalType: at(13, 'xterm'),
      lockTerminalTitle: _mxtBool(at(14), defaultValue: true),
      colorScheme: hasCustomPalette ? 'custom' : schemeField,
      customPalette: palette,
      columns: int.tryParse(at(17 + shift, '80')) ?? 80,
      rows: int.tryParse(at(18 + shift, '24')) ?? 24,
      forceFixedSize: _mxtBool(at(19 + shift), defaultValue: false),
      syntaxHighlighting: int.tryParse(at(20 + shift, '1')) ?? 1,
      boldAsBright: _mxtBool(at(21 + shift), defaultValue: true),
      customMacroType: at(22 + shift, '<none>'),
      customMacroText: at(23 + shift),
      pasteDelay: int.tryParse(at(24 + shift, '0')) ?? 0,
      fontCharset: int.tryParse(at(25 + shift, '0')) ?? 0,
      fontAntialiasing: _mxtBool(at(26 + shift), defaultValue: true),
      fontLigatures: _mxtBool(at(27 + shift), defaultValue: false),
      expert: MxtExpertTerminalSettings.tryParse(at(28 + shift)),
    );
  }

  /// Стандартная строка терминальных настроек MobaXterm (29 полей `0..28`).
  String encode() {
    final fields = <String>[
      _sanitizeField(fontName),
      '$fontSize',
      _encodeBool(fontBold),
      '0',
      _encodeBool(appendWindowsPath),
      '$charset',
      foregroundRgb,
      backgroundRgb,
      cursorRgb,
      '$cursorType',
      _encodeBool(backspaceSendsCtrlH),
      _encodeBool(logOutput),
      _encodeMxtPath(_sanitizeField(logFolderPath)),
      _sanitizeField(terminalType),
      _encodeBool(lockTerminalTitle),
      '0',
      if (customPalette.length == 16) ...customPalette else '_Std_Colors_0_',
      '$columns',
      '$rows',
      _encodeBool(forceFixedSize),
      '$syntaxHighlighting',
      _encodeBool(boldAsBright),
      customMacroType,
      customMacroText,
      '$pasteDelay',
      '$fontCharset',
      _encodeBool(fontAntialiasing),
      _encodeBool(fontLigatures),
      '',
    ];
    return fields.join('%');
  }
}

/// Разобранная строка сессии из `[Bookmarks*]`.
class MxtSessionRecord {
  const MxtSessionRecord({
    required this.name,
    required this.subRep,
    required this.displayReconnectMessage,
    required this.iconNum,
    required this.sessionType,
    required this.sessionTypeCode,
    required this.typeFields,
    required this.ssh,
    required this.terminal,
    required this.startMode,
    required this.comment,
    required this.customTabColor,
  });

  final String name;
  final String subRep;
  final bool displayReconnectMessage;
  final int iconNum;
  final MxtSessionType sessionType;
  final String sessionTypeCode;
  final List<String> typeFields;
  final MxtSshSettings? ssh;
  final MxtTerminalSettings terminal;
  final MxtStartMode startMode;
  final String comment;

  /// Пользовательский цвет вкладки в ARGB (`0xFFRRGGBB`), либо `null`, если не задан.
  final int? customTabColor;

  /// Преобразовать SSH-запись в доменную модель [Host].
  Host toHost({required String group}) {
    final s = ssh!;
    final hasKey = s.privateKeyPath.isNotEmpty;
    return Host(
      id: newId(),
      label: name.trim(),
      address: s.remoteHost,
      port: s.port,
      username: s.username.isEmpty ? 'root' : s.username,
      auth: hasKey ? AuthMethod.key : AuthMethod.password,
      keyPath: hasKey ? s.privateKeyPath : null,
      group: group.trim(),
      color: customTabColor ?? _defaultHostColor,
    );
  }
}

/// Папка закладок `[Bookmarks]` / `[Bookmarks_N]`.
class MxtBookmarkFolder {
  const MxtBookmarkFolder({
    required this.sectionName,
    required this.subRep,
    required this.imgNum,
    required this.sessions,
  });

  final String sectionName;
  final String subRep;
  final int imgNum;
  final List<MxtSessionRecord> sessions;
}

/// Результат разбора файла `.mxtsessions` / `.moba` / `MobaXterm.ini`.
class MxtParsedFile {
  const MxtParsedFile({
    required this.folders,
    required this.sshSessions,
    required this.skippedNonSsh,
  });

  final List<MxtBookmarkFolder> folders;
  final List<MxtSessionRecord> sshSessions;
  final int skippedNonSsh;

  /// Уникальные непустые пути папок `SubRep` среди найденных SSH-сессий.
  List<String> get distinctSubfolders {
    final seen = <String>{};
    final result = <String>[];
    for (final s in sshSessions) {
      final clean = normalizeMxtFolder(s.subRep);
      if (clean.isNotEmpty && seen.add(clean)) {
        result.add(clean);
      }
    }
    return result;
  }

  /// Предложить имя группы по умолчанию для диалога импорта:
  /// 1) `SubRep` корневой секции `[Bookmarks]`, если он задан;
  /// 2) единственная папка `SubRep`, если все SSH-сессии лежат в ней;
  /// 3) имя файла без расширения (например, `MobaXterm_Sessions`).
  String suggestedGroup(String fileName) {
    if (folders.isNotEmpty) {
      final root = normalizeMxtFolder(folders.first.subRep);
      if (root.isNotEmpty) return root;
    }
    final subs = distinctSubfolders;
    if (subs.length == 1 &&
        sshSessions.every((s) => s.subRep.trim().isNotEmpty)) {
      return subs.first;
    }
    return _stemOf(fileName);
  }

  /// Собрать список [Host] для добавления в профиль.
  ///
  /// [targetGroup] — выбранная пользователем группа.
  /// [preserveSubfolders] — раскладывать ли по `SubRep` из файла (если в файле
  /// несколько подпапок).
  /// [skipDuplicates] — пропускать ли повторы с тем же `user@address:port`
  /// (среди импортируемых и уже существующих [existingHosts]).
  List<Host> buildHosts({
    required String targetGroup,
    bool preserveSubfolders = false,
    bool skipDuplicates = false,
    Iterable<Host> existingHosts = const [],
  }) {
    final baseGroup = targetGroup.trim();
    final seenTargets = <String>{
      if (skipDuplicates)
        for (final h in existingHosts)
          _hostTargetKey(h.username, h.address, h.port),
    };

    final result = <Host>[];
    for (final rec in sshSessions) {
      final s = rec.ssh!;
      final user = s.username.isEmpty ? 'root' : s.username;
      final key = _hostTargetKey(user, s.remoteHost, s.port);
      if (skipDuplicates && !seenTargets.add(key)) continue;

      String resolvedGroup = baseGroup;
      if (preserveSubfolders) {
        final folder = normalizeMxtFolder(rec.subRep);
        if (folder.isNotEmpty) {
          resolvedGroup =
              baseGroup.isEmpty ||
                  folder.toLowerCase() == baseGroup.toLowerCase() ||
                  folder.toLowerCase().startsWith('${baseGroup.toLowerCase()}/')
              ? folder
              : '$baseGroup/$folder';
        }
      }
      result.add(rec.toHost(group: resolvedGroup));
    }
    return result;
  }
}

String _hostTargetKey(String user, String address, int port) =>
    '${user.trim().toLowerCase()}@${address.trim().toLowerCase()}:$port';

/// Разобрать байты файла `.mxtsessions` / `.moba` / `MobaXterm.ini`.
MxtParsedFile parseMxtSessionsBytes(Uint8List bytes) {
  if (bytes.length > mxtMaxFileBytes) {
    throw const MxtImportException(MxtImportError.tooLarge);
  }
  if (_looksBinary(bytes)) {
    throw const MxtImportException(MxtImportError.invalidFormat);
  }
  return parseMxtSessions(decodeMxtText(bytes));
}

/// Разобрать текст файла `.mxtsessions` / `.moba` / `MobaXterm.ini`.
MxtParsedFile parseMxtSessions(String content) {
  final lines = const LineSplitter().convert(content);
  final sectionHeaderRe = RegExp(r'^\[([^\]]+)\]$');
  final bookmarkSectionRe = RegExp(
    r'^bookmarks(?:_\d+)?$',
    caseSensitive: false,
  );

  final hasAnySections = lines.any((l) => sectionHeaderRe.hasMatch(l.trim()));

  final folders = <MxtBookmarkFolder>[];
  String? currentSection;
  var currentIsBookmarks = !hasAnySections;
  var currentSubRep = '';
  var currentImgNum = 42;
  var currentSessions = <MxtSessionRecord>[];
  var sawBookmarkSection = false;
  var sawAnySessionLine = false;

  void flushSection() {
    if (currentSection != null && currentIsBookmarks) {
      folders.add(
        MxtBookmarkFolder(
          sectionName: currentSection,
          subRep: currentSubRep,
          imgNum: currentImgNum,
          sessions: currentSessions,
        ),
      );
    }
    currentSessions = <MxtSessionRecord>[];
  }

  for (final rawLine in lines) {
    final trimmed = rawLine.trim();
    if (trimmed.isEmpty || trimmed.startsWith(';')) continue;

    final headerMatch = sectionHeaderRe.firstMatch(trimmed);
    if (headerMatch != null) {
      flushSection();
      final name = headerMatch.group(1)!.trim();
      currentSection = name;
      currentIsBookmarks = bookmarkSectionRe.hasMatch(name);
      if (currentIsBookmarks) sawBookmarkSection = true;
      currentSubRep = '';
      currentImgNum = name.toLowerCase() == 'bookmarks' ? 42 : 41;
      continue;
    }

    if (!currentIsBookmarks) continue;

    final eq = rawLine.indexOf('=');
    if (eq <= 0) continue;

    final firstKey = rawLine.substring(0, eq).trim();
    final firstKeyLower = firstKey.toLowerCase();

    if (firstKeyLower == 'subrep') {
      currentSubRep = rawLine.substring(eq + 1).trim();
      continue;
    }
    if (firstKeyLower == 'imgnum') {
      currentImgNum =
          int.tryParse(rawLine.substring(eq + 1).trim()) ?? currentImgNum;
      continue;
    }

    final sessionMatch = RegExp(
      r'^(.+?)=(\s*(?:;\s*logout\s*)?#\d+#.*)$',
      caseSensitive: false,
    ).firstMatch(rawLine);
    if (sessionMatch != null) {
      final record = _tryParseSessionLine(
        sessionMatch.group(1)!.trim(),
        sessionMatch.group(2)!,
        currentSubRep,
      );
      if (record != null) {
        sawAnySessionLine = true;
        currentSessions.add(record);
      }
    }
  }

  if (hasAnySections) {
    flushSection();
  } else if (currentSessions.isNotEmpty) {
    folders.add(
      MxtBookmarkFolder(
        sectionName: 'Bookmarks',
        subRep: '',
        imgNum: 42,
        sessions: currentSessions,
      ),
    );
  }

  if (!sawBookmarkSection && !sawAnySessionLine) {
    throw const MxtImportException(MxtImportError.invalidFormat);
  }

  final sshSessions = <MxtSessionRecord>[];
  var skippedNonSsh = 0;
  for (final folder in folders) {
    for (final rec in folder.sessions) {
      if (rec.ssh != null) {
        sshSessions.add(rec);
      } else {
        skippedNonSsh++;
      }
    }
  }

  if (sshSessions.isEmpty) {
    throw MxtImportException(
      MxtImportError.noSshSessions,
      skippedNonSsh: skippedNonSsh,
    );
  }

  return MxtParsedFile(
    folders: folders,
    sshSessions: sshSessions,
    skippedNonSsh: skippedNonSsh,
  );
}

MxtSessionRecord? _tryParseSessionLine(
  String name,
  String rawValue,
  String subRep,
) {
  final parts = rawValue.split('#');
  if (parts.length < 3) return null;

  final iconNum = int.tryParse(parts[1].trim());
  if (iconNum == null) return null;

  final typeFields = parts[2].split('%');
  if (typeFields.length < 2) return null;

  final typeCode = typeFields[0].trim();
  if (typeCode.isEmpty || int.tryParse(typeCode) == null) return null;

  final reconnTrimmed = parts[0].trim().toLowerCase();
  final displayReconnect = reconnTrimmed != '; logout';
  final sessionType = MxtSessionType.fromCode(typeCode);
  final ssh = typeCode == '0' ? MxtSshSettings.tryParse(typeFields) : null;
  // Запись типа SSH с пустым адресом пропускаем как битую строку.
  if (typeCode == '0' && ssh == null) return null;

  final terminal = parts.length > 3
      ? MxtTerminalSettings.parse(parts[3])
      : const MxtTerminalSettings();
  final startMode = parts.length > 4
      ? MxtStartMode.fromCode(parts[4])
      : MxtStartMode.normalTab;
  final comment = parts.length > 5 ? _unescapeComment(parts[5]) : '';
  final tabColor = parts.length > 6 ? decodeMxtTabColor(parts[6]) : null;

  return MxtSessionRecord(
    name: name,
    subRep: subRep,
    displayReconnectMessage: displayReconnect,
    iconNum: iconNum,
    sessionType: sessionType,
    sessionTypeCode: typeCode,
    typeFields: typeFields,
    ssh: ssh,
    terminal: terminal,
    startMode: startMode,
    comment: comment,
    customTabColor: tabColor,
  );
}

/// Экспортировать группу хостов в строку формата `.mxtsessions` (с CRLF `\r\n`).
///
/// При непустом [groupName] создаётся частичный экспорт папки (`SubRep=<group>`,
/// `ImgNum=41`), который MobaXterm при импорте сразу помещает в одноимённую
/// папку, а vysh — обратно в эту же группу.
String encodeMxtGroup(String groupName, Iterable<Host> hosts) {
  final cleanGroup = _sanitizeIniLine(groupName.trim());
  final imgNum = cleanGroup.isEmpty ? 42 : 41;
  final out = StringBuffer()
    ..write('[Bookmarks]\r\n')
    ..write('SubRep=$cleanGroup\r\n')
    ..write('ImgNum=$imgNum\r\n');

  final usedNames = <String>{};
  for (final host in hosts) {
    if (host.address.trim().isEmpty) continue;
    final sessionName = _uniqueSessionName(
      _sanitizeSessionName(host.title),
      usedNames,
    );
    final keyPath =
        host.auth == AuthMethod.key &&
            (host.keyPath?.trim().isNotEmpty ?? false)
        ? host.keyPath!.trim()
        : '';
    final ssh = MxtSshSettings(
      remoteHost: host.address,
      port: host.port,
      username: host.username,
      specifyUsername: host.username.trim().isNotEmpty,
      privateKeyPath: keyPath,
    );
    const term = MxtTerminalSettings();
    final colorField = encodeMxtTabColor(host.color);
    out.write(
      '$sessionName=#109#${ssh.encode()}#${term.encode()}#0# #$colorField\r\n',
    );
  }
  out.write('\r\n');
  return out.toString();
}

/// Собрать байты `.mxtsessions` (UTF-8 без BOM + CRLF).
Uint8List encodeMxtGroupBytes(String groupName, Iterable<Host> hosts) =>
    Uint8List.fromList(utf8.encode(encodeMxtGroup(groupName, hosts)));

/// Предложить безопасное имя файла `.mxtsessions` для экспорта группы.
String suggestedMxtFileName(String groupName) {
  final trimmed = groupName.trim();
  if (trimmed.isEmpty) return 'vysh_sessions.mxtsessions';
  var safe = trimmed
      .replaceAll(RegExp(r'[\x00-\x1f\x7f/\\<>:"|?*]'), '_')
      .replaceAll(RegExp(r'[. ]+$'), '');
  if (safe.isEmpty) safe = 'vysh_sessions';
  return '$safe.mxtsessions';
}

/// Нормализовать путь папки `SubRep` из MobaXterm (`Folder1\Folder2` → `Folder1/Folder2`).
String normalizeMxtFolder(String subRep) => subRep
    .split(r'\')
    .map((part) => part.trim())
    .where((part) => part.isNotEmpty)
    .join('/');

/// Преобразовать цвет вкладки MobaXterm (Delphi `TColor` / Win32 `COLORREF`
/// `0x00BBGGRR` в десятичном виде) в ARGB `0xFFRRGGBB`.
int? decodeMxtTabColor(String raw) {
  final v = int.tryParse(raw.trim());
  if (v == null || v < 0 || v == _mxtClNone || v > 0xFFFFFF) return null;
  final r = v & 0xFF;
  final g = (v >> 8) & 0xFF;
  final b = (v >> 16) & 0xFF;
  return 0xFF000000 | (r << 16) | (g << 8) | b;
}

/// Преобразовать ARGB цвет карточки `Host.color` в десятичный `COLORREF`
/// `0x00BBGGRR` для MobaXterm (`-1` для дефолтного цвета).
String encodeMxtTabColor(int argb) {
  final rgb = argb & 0xFFFFFF;
  if (rgb == (_defaultHostColor & 0xFFFFFF)) return '-1';
  final r = (rgb >> 16) & 0xFF;
  final g = (rgb >> 8) & 0xFF;
  final b = rgb & 0xFF;
  return '${(b << 16) | (g << 8) | r}';
}

/// Декодировать байты `.mxtsessions`:
/// 1) UTF-8 / UTF-16LE / UTF-16BE с BOM;
/// 2) строгий UTF-8 без BOM;
/// 3) однобайтовая кодовая страница Windows: CP1251 (при наличии кириллицы) или CP1252.
String decodeMxtText(Uint8List bytes) {
  if (bytes.isEmpty) return '';

  // UTF-8 BOM
  if (bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF) {
    return utf8.decode(bytes.sublist(3), allowMalformed: true);
  }
  // UTF-16LE BOM (например, PowerShell 5 `Out-File`)
  if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
    return _decodeUtf16(bytes.sublist(2), littleEndian: true);
  }
  // UTF-16BE BOM
  if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
    return _decodeUtf16(bytes.sublist(2), littleEndian: false);
  }

  try {
    return utf8.decode(bytes, allowMalformed: false);
  } on FormatException {
    final table = _looksLikeCp1251(bytes) ? _cp1251High : _cp1252High;
    final codes = Uint16List(bytes.length);
    for (var i = 0; i < bytes.length; i++) {
      final b = bytes[i];
      codes[i] = b < 0x80 ? b : table[b - 0x80];
    }
    return String.fromCharCodes(codes);
  }
}

bool _looksBinary(Uint8List bytes) {
  if (bytes.length >= 2 &&
      ((bytes[0] == 0xFF && bytes[1] == 0xFE) ||
          (bytes[0] == 0xFE && bytes[1] == 0xFF))) {
    return false;
  }
  final checkLen = bytes.length < 4096 ? bytes.length : 4096;
  for (var i = 0; i < checkLen; i++) {
    if (bytes[i] == 0) return true;
  }
  return false;
}

String _decodeUtf16(Uint8List bytes, {required bool littleEndian}) {
  final units = Uint16List(bytes.length ~/ 2);
  for (var i = 0; i < units.length; i++) {
    final b0 = bytes[i * 2];
    final b1 = bytes[i * 2 + 1];
    units[i] = littleEndian ? (b0 | (b1 << 8)) : ((b0 << 8) | b1);
  }
  return String.fromCharCodes(units);
}

/// Эвристика CP1251 vs CP1252: в русской Windows буквы `А..я` лежат в `0xC0..0xFF`
/// (плюс `Ё`/`ё` в `0xA8`/`0xB8`). Если не-ASCII байты преимущественно из этого
/// диапазона, декодируем как Windows-1251.
bool _looksLikeCp1251(Uint8List bytes) {
  var cyrRange = 0;
  var otherHigh = 0;
  for (final b in bytes) {
    if (b < 0x80) continue;
    if (b >= 0xC0 || b == 0xA8 || b == 0xB8 || b == 0xB9) {
      cyrRange++;
    } else if (b >= 0xA0) {
      otherHigh++;
    }
  }
  return cyrRange > 0 && cyrRange >= otherHigh;
}

bool _mxtBool(String raw, {required bool defaultValue}) => switch (raw.trim()) {
  '-1' => true,
  '0' => false,
  _ => defaultValue,
};

String _encodeBool(bool value) => value ? '-1' : '0';

String _cleanAddress(String raw) {
  final t = raw.trim();
  if (t.startsWith('[') && t.endsWith(']') && t.length > 2) {
    return t.substring(1, t.length - 1);
  }
  return t;
}

List<String> _splitPipe(String raw) =>
    raw.isEmpty ? const [] : raw.split('__PIPE__');

String _decodeMxtPath(String raw) {
  if (raw.isEmpty) return '';
  var s = raw;
  if (s.startsWith(r'_CurrentDrive_:\') || s.startsWith('_CurrentDrive_:/')) {
    s = 'C:${s.substring('_CurrentDrive_:'.length)}';
  } else if (s.startsWith(r'_CurrentDrive_\') ||
      s.startsWith('_CurrentDrive_/')) {
    s = 'C:${s.substring('_CurrentDrive_'.length)}';
  } else if (s == '_CurrentDrive_:') {
    s = 'C:';
  }
  if (s.startsWith(r'_ProfileDir_\')) {
    s = '~/${s.substring(r'_ProfileDir_\'.length).replaceAll(r'\', '/')}';
  } else if (s.startsWith('_ProfileDir_/')) {
    s = '~/${s.substring('_ProfileDir_/'.length)}';
  } else if (s == '_ProfileDir_') {
    s = '~';
  }
  // Отбрасываем сетевые UNC-пути (\\server\share или //server/share), чтобы
  // импорт чужого .mxtsessions не инициировал исходящие SMB-подключения.
  final trimmed = s.trimLeft();
  if (trimmed.startsWith(r'\\') || trimmed.startsWith('//')) return '';
  return s;
}

String _encodeMxtPath(String path) {
  if (path.isEmpty) return '';
  if (RegExp(r'^[Cc]:[\\/]').hasMatch(path)) {
    return '_CurrentDrive_:${path.substring(2)}';
  }
  return path;
}

String _unescapeCommand(String raw) => raw
    .replaceAll('__PTVIRG__', ';')
    .replaceAll('__DBLQUO__', '"')
    .replaceAll('__PIPE__', '|');

String _escapeCommand(String raw) => _sanitizeField(
  raw
      .replaceAll(';', '__PTVIRG__')
      .replaceAll('"', '__DBLQUO__')
      .replaceAll('|', '__PIPE__'),
);

String _unescapeProxyCommand(String raw) =>
    raw.replaceAll('__PERCENT__', '%').replaceAll('__PIPE__', '|');

String _escapeProxyCommand(String raw) => raw
    .replaceAll('\r', '')
    .replaceAll('\n', '')
    .replaceAll('#', '')
    .replaceAll('%', '__PERCENT__')
    .replaceAll('|', '__PIPE__');

String _unescapeComment(String raw) {
  final decoded = raw.replaceAll('__DIEZE__', '#');
  return decoded.trim().isEmpty ? '' : decoded;
}

bool _looksRgbTriplet(String s) =>
    RegExp(r'^\d{1,3},\d{1,3},\d{1,3}$').hasMatch(s.trim());

String _sanitizeIniLine(String s) =>
    s.replaceAll('\r', ' ').replaceAll('\n', ' ').trim();

String _sanitizeSessionName(String s) {
  final cleaned = _sanitizeIniLine(s).replaceAll('=', '-').replaceAll('#', '');
  return cleaned.isEmpty ? 'ssh' : cleaned;
}

String _sanitizeField(String s) => s
    .replaceAll('\r', '')
    .replaceAll('\n', '')
    .replaceAll('#', '')
    .replaceAll('%', '');

String _uniqueSessionName(String base, Set<String> usedLower) {
  if (usedLower.add(base.toLowerCase())) return base;
  for (var i = 1; ; i++) {
    final candidate = '$base ($i)';
    if (usedLower.add(candidate.toLowerCase())) return candidate;
  }
}

String _stemOf(String fileName) {
  final base = fileName.split(RegExp(r'[\\/]')).last.trim();
  final dot = base.lastIndexOf('.');
  final stem = (dot > 0 ? base.substring(0, dot) : base).trim();
  return stem;
}

/// Таблица Windows-1251 для байтов `0x80..0xFF`.
const List<int> _cp1251High = [
  0x0402, 0x0403, 0x201A, 0x0453, 0x201E, 0x2026, 0x2020, 0x2021, // 80..87
  0x20AC, 0x2030, 0x0409, 0x2039, 0x040A, 0x040C, 0x040B, 0x040F, // 88..8F
  0x0452, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, // 90..97
  0xFFFD, 0x2122, 0x0459, 0x203A, 0x045A, 0x045C, 0x045B, 0x045F, // 98..9F
  0x00A0, 0x040E, 0x045E, 0x0408, 0x00A4, 0x0490, 0x00A6, 0x00A7, // A0..A7
  0x0401, 0x00A9, 0x0404, 0x00AB, 0x00AC, 0x00AD, 0x00AE, 0x0407, // A8..AF
  0x00B0, 0x00B1, 0x0406, 0x0456, 0x0491, 0x00B5, 0x00B6, 0x00B7, // B0..B7
  0x0451, 0x2116, 0x0454, 0x00BB, 0x0458, 0x0405, 0x0455, 0x0457, // B8..BF
  0x0410, 0x0411, 0x0412, 0x0413, 0x0414, 0x0415, 0x0416, 0x0417, // C0..C7
  0x0418, 0x0419, 0x041A, 0x041B, 0x041C, 0x041D, 0x041E, 0x041F, // C8..CF
  0x0420, 0x0421, 0x0422, 0x0423, 0x0424, 0x0425, 0x0426, 0x0427, // D0..D7
  0x0428, 0x0429, 0x042A, 0x042B, 0x042C, 0x042D, 0x042E, 0x042F, // D8..DF
  0x0430, 0x0431, 0x0432, 0x0433, 0x0434, 0x0435, 0x0436, 0x0437, // E0..E7
  0x0438, 0x0439, 0x043A, 0x043B, 0x043C, 0x043D, 0x043E, 0x043F, // E8..EF
  0x0440, 0x0441, 0x0442, 0x0443, 0x0444, 0x0445, 0x0446, 0x0447, // F0..F7
  0x0448, 0x0449, 0x044A, 0x044B, 0x044C, 0x044D, 0x044E, 0x044F, // F8..FF
];

/// Таблица Windows-1252 для байтов `0x80..0xFF`.
const List<int> _cp1252High = [
  0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, // 80..87
  0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F, // 88..8F
  0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, // 90..97
  0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178, // 98..9F
  0x00A0, 0x00A1, 0x00A2, 0x00A3, 0x00A4, 0x00A5, 0x00A6, 0x00A7, // A0..A7
  0x00A8, 0x00A9, 0x00AA, 0x00AB, 0x00AC, 0x00AD, 0x00AE, 0x00AF, // A8..AF
  0x00B0, 0x00B1, 0x00B2, 0x00B3, 0x00B4, 0x00B5, 0x00B6, 0x00B7, // B0..B7
  0x00B8, 0x00B9, 0x00BA, 0x00BB, 0x00BC, 0x00BD, 0x00BE, 0x00BF, // B8..BF
  0x00C0, 0x00C1, 0x00C2, 0x00C3, 0x00C4, 0x00C5, 0x00C6, 0x00C7, // C0..C7
  0x00C8, 0x00C9, 0x00CA, 0x00CB, 0x00CC, 0x00CD, 0x00CE, 0x00CF, // C8..CF
  0x00D0, 0x00D1, 0x00D2, 0x00D3, 0x00D4, 0x00D5, 0x00D6, 0x00D7, // D0..D7
  0x00D8, 0x00D9, 0x00DA, 0x00DB, 0x00DC, 0x00DD, 0x00DE, 0x00DF, // D8..DF
  0x00E0, 0x00E1, 0x00E2, 0x00E3, 0x00E4, 0x00E5, 0x00E6, 0x00E7, // E0..E7
  0x00E8, 0x00E9, 0x00EA, 0x00EB, 0x00EC, 0x00ED, 0x00EE, 0x00EF, // E8..EF
  0x00F0, 0x00F1, 0x00F2, 0x00F3, 0x00F4, 0x00F5, 0x00F6, 0x00F7, // F0..F7
  0x00F8, 0x00F9, 0x00FA, 0x00FB, 0x00FC, 0x00FD, 0x00FE, 0x00FF, // F8..FF
];

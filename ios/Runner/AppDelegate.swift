import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, UIDocumentPickerDelegate {
  private let filesChannelName = "uwu.vyto4ka.vysh/local_files"
  private let wakelockChannelName = "uwu.vyto4ka.vysh/wakelock"

  private var pendingSaveResult: FlutterResult?
  private var pendingSaveTempDir: URL?

  private var hasActiveSessions = false
  private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
  private var lifecycleRegistered = false

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    registerLifecycleObservers()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    registerLifecycleObservers()

    let messenger = engineBridge.applicationRegistrar.messenger()

    let filesChannel = FlutterMethodChannel(
      name: filesChannelName,
      binaryMessenger: messenger
    )
    filesChannel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterError(code: "UNAVAILABLE", message: "AppDelegate deallocated", details: nil))
        return
      }
      self.handleFilesCall(call, result: result)
    }

    let wakelockChannel = FlutterMethodChannel(
      name: wakelockChannelName,
      binaryMessenger: messenger
    )
    wakelockChannel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(false)
        return
      }
      switch call.method {
      case "acquire":
        self.hasActiveSessions = true
        result(true)
      case "release":
        self.hasActiveSessions = false
        self.endBackgroundSessionTask()
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  // MARK: - Фоновая задача для живых SSH-сессий (~30с при переключении в другое приложение)

  private func registerLifecycleObservers() {
    guard !lifecycleRegistered else { return }
    lifecycleRegistered = true
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleDidEnterBackground),
      name: UIApplication.didEnterBackgroundNotification,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleWillEnterForeground),
      name: UIApplication.willEnterForegroundNotification,
      object: nil
    )
  }

  @objc private func handleDidEnterBackground() {
    guard hasActiveSessions, backgroundTask == .invalid else { return }
    backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "vysh-ssh") { [weak self] in
      self?.endBackgroundSessionTask()
    }
  }

  @objc private func handleWillEnterForeground() {
    endBackgroundSessionTask()
  }

  private func endBackgroundSessionTask() {
    guard backgroundTask != .invalid else { return }
    let taskId = backgroundTask
    backgroundTask = .invalid
    UIApplication.shared.endBackgroundTask(taskId)
  }

  // MARK: - Канал работы с файлами и ссылками

  private func handleFilesCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "saveDocument":
      guard let typedData = args?["bytes"] as? FlutterStandardTypedData else {
        result(FlutterError(code: "INVALID_ARGS", message: "Missing bytes", details: nil))
        return
      }
      let rawName = (args?["suggestedName"] as? String) ?? "vysh-export"
      saveDocument(bytes: typedData.data, suggestedName: rawName, result: result)

    case "shareText":
      let text = (args?["text"] as? String) ?? ""
      guard !text.isEmpty else {
        result(false)
        return
      }
      presentActivitySheet(items: [text], result: result)

    case "openUrl":
      guard let raw = args?["url"] as? String,
            let url = URL(string: raw),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https" else {
        result(FlutterError(code: "INVALID_URL", message: "Unsupported URL", details: nil))
        return
      }
      UIApplication.shared.open(url, options: [:]) { opened in
        if opened {
          result(true)
        } else {
          result(FlutterError(code: "OPEN_ERROR", message: "Failed to open URL", details: nil))
        }
      }

    case "openFile", "revealPath":
      guard let path = args?["path"] as? String, !path.isEmpty else {
        result(FlutterError(code: "OPEN_ERROR", message: "Missing path", details: nil))
        return
      }
      guard FileManager.default.fileExists(atPath: path) else {
        result(FlutterError(code: "OPEN_ERROR", message: "File not found: \(path)", details: nil))
        return
      }
      presentActivitySheet(items: [URL(fileURLWithPath: path)], result: result)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func saveDocument(bytes: Data, suggestedName: String, result: @escaping FlutterResult) {
    finishPendingSave(with: FlutterError(code: "CANCELLED", message: "Superseded", details: nil))

    guard let presenter = topViewController() else {
      result(FlutterError(code: "NO_PRESENTER", message: "No active view controller", details: nil))
      return
    }

    let safeName = sanitizeFileName(suggestedName)
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("vysh-export-\(UUID().uuidString)", isDirectory: true)
    let tempFile = tempDir.appendingPathComponent(safeName)

    do {
      try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
      try bytes.write(to: tempFile, options: .atomic)
    } catch {
      try? FileManager.default.removeItem(at: tempDir)
      result(FlutterError(code: "SAVE_ERROR", message: error.localizedDescription, details: nil))
      return
    }

    pendingSaveResult = result
    pendingSaveTempDir = tempDir

    let picker = UIDocumentPickerViewController(forExporting: [tempFile], asCopy: true)
    picker.delegate = self
    picker.modalPresentationStyle = .formSheet
    presenter.present(picker, animated: true)
  }

  private func presentActivitySheet(items: [Any], result: @escaping FlutterResult) {
    guard let presenter = topViewController() else {
      result(false)
      return
    }
    let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
    if let popover = controller.popoverPresentationController {
      popover.sourceView = presenter.view
      popover.sourceRect = CGRect(
        x: presenter.view.bounds.midX,
        y: presenter.view.bounds.midY,
        width: 1,
        height: 1
      )
      popover.permittedArrowDirections = []
    }
    presenter.present(controller, animated: true) {
      result(true)
    }
  }

  // MARK: - UIDocumentPickerDelegate

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    let chosen = urls.first?.path ?? urls.first?.absoluteString
    finishPendingSave(with: chosen)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    finishPendingSave(with: nil)
  }

  private func finishPendingSave(with value: Any?) {
    let callback = pendingSaveResult
    pendingSaveResult = nil
    if let dir = pendingSaveTempDir {
      pendingSaveTempDir = nil
      try? FileManager.default.removeItem(at: dir)
    }
    callback?(value)
  }

  // MARK: - Вспомогательные методы

  private func sanitizeFileName(_ raw: String) -> String {
    let cleaned = raw
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "\\", with: "_")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
      return "vysh-export"
    }
    return cleaned
  }

  private func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
    let window = scenes
      .first(where: { $0.activationState == .foregroundActive })?
      .windows.first(where: { $0.isKeyWindow })
      ?? scenes.flatMap(\.windows).first(where: { $0.isKeyWindow })
      ?? scenes.flatMap(\.windows).first
    var current = window?.rootViewController
    while let presented = current?.presentedViewController {
      current = presented
    }
    return current
  }
}

import Cocoa
import CryptoKit
import FlutterMacOS

// Stream originals off the UI thread, without loading a full RAW into RAM.
func photoDigest(_ path: String) throws -> String {
  let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
  defer { try? file.close() }
  var hasher = SHA256()
  while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty {
    hasher.update(data: data)
  }
  return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

class MainFlutterWindow: NSWindow, NSWindowDelegate {
  private var scopedURLs: [String: URL] = [:]
  private var lifecycle: FlutterMethodChannel?
  private var settings: FlutterMethodChannel?
  private var recycleChannel: FlutterMethodChannel?
  private var smartChannel: FlutterMethodChannel?
  private var mayClose = false
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(NSRect(x: windowFrame.origin.x, y: windowFrame.origin.y,
                         width: 1400, height: 900), display: true)
    self.minSize = NSSize(width: 980, height: 760)
    self.center()

    RegisterGeneratedPlugins(registry: flutterViewController)

    let folders = FlutterMethodChannel(name: "shipian/folders", binaryMessenger: flutterViewController.engine.binaryMessenger)
    folders.setMethodCallHandler { [weak self] call, result in
      guard let self = self, let args = call.arguments as? [String: String] else {
        result(FlutterError(code: "arguments", message: "目录参数无效", details: nil)); return
      }
      do {
        switch call.method {
        case "remember":
          guard let path = args["path"] else { throw CocoaError(.fileReadInvalidFileName) }
          let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
          let data = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
          result(data.base64EncodedString())
        case "restore":
          guard let value = args["bookmark"], let data = Data(base64Encoded: value) else { throw CocoaError(.fileReadCorruptFile) }
          var stale = false
          let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
          if self.scopedURLs[url.path] == nil {
            guard url.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
            self.scopedURLs[url.path] = url
          }
          result(url.path)
        default: result(FlutterMethodNotImplemented)
        }
      } catch { result(FlutterError(code: "folderAccess", message: error.localizedDescription, details: nil)) }
    }
    lifecycle = FlutterMethodChannel(name: "shipian/lifecycle", binaryMessenger: flutterViewController.engine.binaryMessenger)
    settings = FlutterMethodChannel(name: "shipian/settings", binaryMessenger: flutterViewController.engine.binaryMessenger)
    settings?.setMethodCallHandler { [weak self] call, result in
      guard call.method == "setAppearance", let mode = call.arguments as? String else {
        result(FlutterMethodNotImplemented)
        return
      }
      switch mode {
      case "dark": self?.appearance = NSAppearance(named: .darkAqua)
      case "light": self?.appearance = NSAppearance(named: .aqua)
      default: self?.appearance = nil
      }
      result(nil)
    }
    let digestQueue = DispatchQueue(label: "shipian.digest", qos: .userInitiated)
    let digest = FlutterMethodChannel(name: "shipian/digest", binaryMessenger: flutterViewController.engine.binaryMessenger)
    digest.setMethodCallHandler { call, result in
      guard call.method == "sha256", let path = call.arguments as? String else {
        result(FlutterMethodNotImplemented)
        return
      }
      digestQueue.async {
        do {
          let value = try photoDigest(path)
          DispatchQueue.main.async { result(value) }
        } catch {
          DispatchQueue.main.async { result(FlutterError(code: "digest", message: error.localizedDescription, details: nil)) }
        }
      }
    }
    let queue = DispatchQueue(label: "shipian.analysis", qos: .utility)
    smartChannel = FlutterMethodChannel(name: "shipian/smart", binaryMessenger: flutterViewController.engine.binaryMessenger)
    smartChannel?.setMethodCallHandler { call, result in
      guard call.method == "measure", let path = call.arguments as? String else {
        result(FlutterMethodNotImplemented)
        return
      }
      queue.async {
        autoreleasepool {
          do {
            var values = try SmartAnalysis.analyze(path)
            if let data = values["grid"] as? Data {
              values["grid"] = FlutterStandardTypedData(bytes: data)
            }
            DispatchQueue.main.async { result(values) }
          } catch {
            DispatchQueue.main.async { result(FlutterError(code: "preview", message: error.localizedDescription, details: nil)) }
          }
        }
      }
    }
    let recycle = FlutterMethodChannel(name: "shipian/recycle", binaryMessenger: flutterViewController.engine.binaryMessenger)
    recycle.setMethodCallHandler { call, result in
      guard call.method == "recycleFile" else { result(FlutterMethodNotImplemented); return }
      guard let path = call.arguments as? String, path.hasPrefix("/") else {
        result(FlutterError(code: "arguments", message: "源文件路径无效", details: nil)); return
      }
      let source = URL(fileURLWithPath: path, isDirectory: false)
      DispatchQueue.global(qos: .userInitiated).async {
        let response: FlutterError?
        do {
          let attributes = try FileManager.default.attributesOfItem(atPath: path)
          guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw CocoaError(.fileWriteInvalidFileName)
          }
          try FileManager.default.trashItem(at: source, resultingItemURL: nil)
          response = nil
        } catch {
          response = FlutterError(code: "recycle", message: error.localizedDescription, details: nil)
        }
        DispatchQueue.main.async { result(response) }
      }
    }
    recycleChannel = recycle
    self.delegate = self

    super.awakeFromNib()
  }

  @IBAction func openSettings(_ sender: Any?) {
    settings?.invokeMethod("openSettings", arguments: nil)
  }

  func prepareToClose(_ completion: @escaping (Bool) -> Void) {
    guard let lifecycle = lifecycle else { completion(true); return }
    lifecycle.invokeMethod("prepareToClose", arguments: nil) { response in
      if let success = response as? Bool, success {
        completion(true)
      } else {
        let alert = NSAlert()
        alert.messageText = "任务未能保存"
        alert.informativeText = "请检查磁盘后重试。"
        alert.runModal()
        completion(false)
      }
    }
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if mayClose { return true }
    prepareToClose { [weak self] success in
      if success { self?.mayClose = true; self?.performClose(nil) }
    }
    return false
  }

  deinit { scopedURLs.values.forEach { $0.stopAccessingSecurityScopedResource() } }
}

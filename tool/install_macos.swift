import AppKit
import Darwin

let files = FileManager.default
let identifier = "com.shiguang.rawJpgPicker"
let source = URL(fileURLWithPath: "build/macos/Build/Products/Release/拾片.app")
let target = URL(fileURLWithPath: "/Applications/拾片.app")

func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data((reason + "\n").utf8))
    exit(1)
}

func version(_ url: URL) throws -> (String, Int) {
    guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
          let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
          info["CFBundleIdentifier"] as? String == identifier,
          let name = info["CFBundleShortVersionString"] as? String,
          let build = Int(info["CFBundleVersion"] as? String ?? "")
    else { fail("无法确认应用身份或版本，放弃替换 " + url.path) }
    return (name, build)
}

func verify(_ app: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    process.arguments = ["--verify", "--deep", "--strict", app.path]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { fail("签名校验失败，保留已安装版本") }
}

func install() throws {
    let next = try version(source)
    try verify(source)
    let replacing = files.fileExists(atPath: target.path)
    if replacing {
        let current = try version(target)
        let order = next.0.compare(current.0, options: .numeric)
        guard order == .orderedDescending || (order == .orderedSame && next.1 >= current.1)
        else { fail("已安装版本更新，停止降级") }
    }

    let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
        .filter { $0.bundleURL?.path == target.path || $0.bundleURL?.path == source.path }
    for app in running where !app.terminate() { fail("拾片未能正常退出，已停止安装") }
    let deadline = Date().addingTimeInterval(30)
    while running.contains(where: { !$0.isTerminated }) {
        guard Date() < deadline else { fail("等待保存超时，已停止安装") }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }

    // Atomic exchange keeps the original intact if permissions or volumes differ.
    let flags = replacing ? RENAME_SWAP : RENAME_EXCL
    guard renamex_np(source.path, target.path, UInt32(flags)) == 0 else {
        fail("无法原位安装，原应用保持不变。 " + String(cString: strerror(errno)))
    }
    if replacing { try files.trashItem(at: source, resultingItemURL: nil) }
    print("已安装拾片 " + next.0 + " · " + target.path)
    if !running.isEmpty { NSWorkspace.shared.open(target) }
}

do { try install() } catch { fail(error.localizedDescription) }

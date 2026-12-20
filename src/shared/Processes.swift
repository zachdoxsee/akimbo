// Shared by the Akimbo launcher and sign-in helper.

import AppKit
import Darwin

let claudeBundleID = "com.anthropic.claudefordesktop"

// MARK: - Process helpers

/// Full argv of a process, read with sysctl(KERN_PROCARGS2). Works for the
/// user's own processes without any extra permission.
func processArguments(pid: pid_t) -> [String]? {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
    guard size > MemoryLayout<Int32>.size else { return nil }
    let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
    var index = MemoryLayout<Int32>.size
    // Skip the executable path and the padding NULs after it.
    while index < size && buffer[index] != 0 { index += 1 }
    while index < size && buffer[index] == 0 { index += 1 }
    var args: [String] = []
    while args.count < argc && index < size {
        let start = index
        while index < size && buffer[index] != 0 { index += 1 }
        args.append(String(decoding: buffer[start..<index], as: UTF8.self))
        index += 1
    }
    return args
}

/// The running Claude instance whose --user-data-dir is `dataDir`, if any.
func runningInstance(dataDir: String) -> NSRunningApplication? {
    let wanted = URL(fileURLWithPath: dataDir).resolvingSymlinksInPath().path
    for app in NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID) {
        guard let args = processArguments(pid: app.processIdentifier) else { continue }
        for arg in args where arg.hasPrefix("--user-data-dir=") {
            let value = String(arg.dropFirst("--user-data-dir=".count))
            if URL(fileURLWithPath: value).resolvingSymlinksInPath().path == wanted { return app }
        }
    }
    return nil
}

/// The user's main Claude instance: the one started without --user-data-dir.
func mainInstance() -> NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID).first { app in
        guard let args = processArguments(pid: app.processIdentifier) else { return false }
        return !args.contains { $0.hasPrefix("--user-data-dir") }
    }
}

/// Start the invisible sign-in helper (it quits by itself when no extra Claude
/// is running). It lives next to the launchers in ~/Applications/Akimbo.
func startSignInHelper() {
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Applications/Akimbo/Akimbo Sign-in Helper.app")
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    let config = NSWorkspace.OpenConfiguration()
    config.activates = false
    config.addsToRecentItems = false
    NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
}

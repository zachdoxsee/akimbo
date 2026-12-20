// Akimbo sign-in helper (invisible: no Dock icon, not in Cmd-Tab).
//
// Why it exists: Claude only uses its in-app sign-in sheet (where the result goes
// straight back to the window that asked) when it is NOT the default claude://
// handler. It checks this each time you click "Continue with Google". Every
// profile runs the same Claude.app, so normally they all think they are the
// handler, use the browser, and the reply lands in whichever window macOS picks.
//
// So while any extra Claude (one started with --user-data-dir) is running, this
// helper quietly stays the claude:// handler. Every Claude window then signs in
// with its own in-app sheet; nothing to click in Akimbo. Claude takes claude://
// back each time it starts, so the helper re-claims it every couple of seconds.
// Any other claude:// link goes to the Claude window you used last. When the last
// extra Claude quits, the helper hands claude:// back to Claude and quits.

import AppKit

let scheme = "claude"

/// Appends to ~/Library/Logs/Akimbo/signin.log. Links are logged without their
/// query string, which can hold one-time sign-in codes.
func log(_ s: String) {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Akimbo")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("signin.log")
    let line = "\(ISO8601DateFormatter().string(from: Date())) [\(getpid())] \(s)\n"
    if let h = try? FileHandle(forWritingTo: file) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(to: file, atomically: true, encoding: .utf8)
    }
}

func redact(_ url: String) -> String {
    guard var c = URLComponents(string: url) else { return "(unparseable link)" }
    if c.query != nil { c.query = "…" }
    c.fragment = nil
    return c.string ?? "(link)"
}

func claudeAppURL() -> URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: claudeBundleID) }

func currentHandlerBundleID() -> String? {
    guard let url = URL(string: "\(scheme)://"),
          let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return nil }
    return Bundle(url: app)?.bundleIdentifier
}

func setHandler(_ appURL: URL, done: @escaping (Error?) -> Void) {
    NSWorkspace.shared.setDefaultApplication(at: appURL, toOpenURLsWithScheme: scheme) { error in
        DispatchQueue.main.async { done(error) }
    }
}

/// Deliver a URL to one specific process, the same event `open url` sends.
func sendURL(_ url: String, to pid: pid_t) -> Bool {
    let target = NSAppleEventDescriptor(processIdentifier: pid)
    let event = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass),
                                       eventID: AEEventID(kAEGetURL),
                                       targetDescriptor: target,
                                       returnID: AEReturnID(kAutoGenerateReturnID),
                                       transactionID: AETransactionID(kAnyTransactionID))
    event.setParam(NSAppleEventDescriptor(string: url), forKeyword: AEKeyword(keyDirectObject))
    do {
        _ = try event.sendEvent(options: [.noReply], timeout: 10)
        log("sent \(redact(url)) to pid \(pid)")
        return true
    } catch {
        log("sending link to pid \(pid) failed: \(error)")
        return false
    }
}

/// Claude processes started with --user-data-dir (Akimbo profiles or hand-made).
func extraInstances() -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID).filter { app in
        processArguments(pid: app.processIdentifier)?.contains { $0.hasPrefix("--user-data-dir") } ?? false
    }
}

final class HelperDelegate: NSObject, NSApplicationDelegate {
    var lastClaude: NSRunningApplication?
    var claimed = false
    var finishing = false
    var claiming = false
    let started = Date()

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Register before launch finishes so a link that launched us isn't missed.
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleURLEvent(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let me = NSRunningApplication.current
        if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .contains(where: { $0.processIdentifier != me.processIdentifier }) {
            NSApp.terminate(nil); return   // already running
        }
        if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == claudeBundleID {
            lastClaude = front
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.bundleIdentifier == claudeBundleID { self?.lastClaude = app }
        }
        tick()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
    }

    func tick() {
        guard !finishing else { return }
        if extraInstances().isEmpty {
            // Leave a moment for a link that launched us to arrive.
            if -started.timeIntervalSinceNow > 10 { finish() }
            return
        }
        if currentHandlerBundleID() != Bundle.main.bundleIdentifier, !claiming {
            claiming = true
            setHandler(Bundle.main.bundleURL) { error in
                self.claiming = false
                if let error { log("couldn't take claude://: \(error.localizedDescription)"); return }
                if !self.claimed { log("handling claude:// so each Claude signs in on its own") }
                self.claimed = true
            }
        }
    }

    @objc func handleURLEvent(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let url = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue else { return }
        log("got link \(redact(url))")
        var target = lastClaude
        if target?.isTerminated ?? true { target = mainInstance() }
        if let target, sendURL(url, to: target.processIdentifier) {
            target.activate()
        } else if let claude = claudeAppURL(), let link = URL(string: url) {
            NSWorkspace.shared.open([link], withApplicationAt: claude, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    func finish() {
        if finishing { return }
        finishing = true
        guard let claude = claudeAppURL(), claimed || currentHandlerBundleID() == Bundle.main.bundleIdentifier else {
            NSApp.terminate(nil); return
        }
        setHandler(claude) { error in
            if let error { log("couldn't hand claude:// back to Claude: \(error)") } else { log("handed claude:// back to Claude") }
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if finishing { return .terminateNow }
        finish()   // logout / kill -TERM via AppKit: hand claude:// back first
        return .terminateCancel
    }
}

let app = NSApplication.shared
let delegate = HelperDelegate()
app.delegate = delegate
app.setActivationPolicy(.prohibited)
app.run()

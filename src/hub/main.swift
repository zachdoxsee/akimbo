// Akimbo: one window that shows your Claude accounts side by side on matte black,
// with each one's usage and time left. Each card is a live view of that account's real Claude
// window; click one to jump into it and work as normal. Click Akimbo in the
// Dock to come back to the overview.
//
// Light by design: live views only run while this window is on screen (5 frames
// a second when Akimbo is in front, 1 when it's behind something), at thumbnail
// size, using macOS's own window capture. Hidden, minimised or closed: nothing
// runs. Frames are drawn and dropped, never saved.
//
// Account changes (add, rename, delete) go through the akimbo script, so the app
// and the command line always agree. "Personal" is your normal Claude.

import AppKit
import Carbon.HIToolbox
import CoreMedia
import ScreenCaptureKit
import SwiftUI

let info = Bundle.main.infoDictionary ?? [:]
let scriptPath = info["AkimboScript"] as? String ?? ""
let akimboHome = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Akimbo")
let mainConf = akimboHome.appendingPathComponent(".main.conf")

/// Name and colour of your normal Claude (the one without --user-data-dir).
func mainSettings() -> (name: String, color: String) {
    let conf = parseConf((try? String(contentsOf: mainConf, encoding: .utf8)) ?? "")
    return (conf["NAME"] ?? "Personal", conf["COLOR"] ?? "D97757")
}

func saveMainSettings(name: String, color: String) {
    try? "NAME='\(name)'\nCOLOR=\(color)\n".write(to: mainConf, atomically: true, encoding: .utf8)
}

// MARK: - Model

struct Usage: Equatable {
    var fiveHour: Double?
    var week: Double?
    var fiveResets: Date? = nil
    var weekResets: Date? = nil
    var savedAt: Date
    /// A window that has reset since the reading counts as empty.
    var fiveNow: Double? { (fiveResets.map { $0 < Date() } ?? false) ? 0 : fiveHour }
    var weekNow: Double? { (weekResets.map { $0 < Date() } ?? false) ? 0 : week }
}

struct Account: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let colorHex: String
    let isMain: Bool
    var dataDir: String = ""
    var pid: pid_t?
    var usage: Usage?
    /// When the task the account is on should be done (from ETA), if one is running.
    var etaEnd: Date?
    var running: Bool { pid != nil }
    var color: Color { hexColor(colorHex) }
    var cliDir: String { canonical(akimboHome.appendingPathComponent(".cli/\(name)").path) }
}

func parseConf(_ text: String) -> [String: String] {
    var out: [String: String] = [:]
    for line in text.split(separator: "\n") {
        guard let eq = line.firstIndex(of: "=") else { continue }
        let value = String(line[line.index(after: eq)...]).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        out[String(line[..<eq])] = value
    }
    return out
}

func hexColor(_ hex: String) -> Color {
    guard hex.count == 6, let v = UInt32(hex, radix: 16) else { return .white }
    return Color(red: Double((v >> 16) & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255,
                 blue: Double(v & 0xff) / 255)
}

func canonical(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path }

func readJSON(_ url: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
}

/// A date given as epoch seconds or ISO 8601.
func anyDate(_ v: Any?) -> Date? {
    if let n = v as? Double { return Date(timeIntervalSince1970: n > 1e12 ? n / 1000 : n) }
    guard let s = v as? String else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.date(from: s) ?? ISO8601DateFormatter().date(from: s)
}

/// The usage file the statusline writes for an Akimbo terminal profile.
func loadUsage(_ name: String) -> Usage? {
    let url = akimboHome.appendingPathComponent(".cli/\(name)/akimbo-usage.json")
    guard let json = readJSON(url), let limits = json["rate_limits"] as? [String: Any] else { return nil }
    func pct(_ key: String) -> Double? { (limits[key] as? [String: Any])?["used_percentage"] as? Double }
    func reset(_ key: String) -> Date? { anyDate((limits[key] as? [String: Any])?["resets_at"]) }
    let saved = (json["saved_at"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? .distantPast
    return Usage(fiveHour: pct("five_hour"), week: pct("seven_day"),
                 fiveResets: reset("five_hour"), weekResets: reset("seven_day"), savedAt: saved)
}

// MARK: - Live sessions (usage and time left)
//
// Each Claude Code session, desktop or terminal, writes .live/<pid>.json through the
// Akimbo plugin (its usage limits) and, when ETA gives an estimate, .live/<pid>.eta.json.
// The pid says which account it belongs to. Files of sessions that ended are removed.

let liveDir = akimboHome.appendingPathComponent(".live")
let mainDataDir = canonical(FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Claude").path)

/// The account folder a desktop Claude Code process runs from: its path up to /claude-code-fixed/.
func dataDirOf(pid: pid_t) -> String? {
    guard let exe = processArguments(pid: pid)?.first, let r = exe.range(of: "/claude-code-fixed/") else { return nil }
    return canonical(String(exe[..<r.lowerBound]))
}

struct Live { var usage: Usage?; var eta: Date?; var etaAt: Date = .distantPast }

func loadLive(_ accounts: [Account]) -> [String: Live] {
    var out: [String: Live] = [:]
    let fm = FileManager.default
    for file in (try? fm.contentsOfDirectory(atPath: liveDir.path)) ?? [] where file.hasSuffix(".json") {
        let url = liveDir.appendingPathComponent(file)
        guard let pid = pid_t(file.split(separator: ".").first ?? "") else { continue }
        if kill(pid, 0) != 0 && errno == ESRCH { try? fm.removeItem(at: url); continue }   // session ended
        guard let json = readJSON(url) else { continue }
        let configDir = (json["configDir"] as? String).map(canonical)
        let dir = configDir == nil ? dataDirOf(pid: pid) : nil
        guard let account = accounts.first(where: { configDir != nil ? configDir == $0.cliDir : dir == $0.dataDir })
        else { continue }
        let at = anyDate(json["at"]) ?? .distantPast
        var entry = out[account.name] ?? Live()
        if file.hasSuffix(".eta.json") {
            guard let minutes = (json["minutes"] as? NSNumber)?.doubleValue else { continue }
            let end = at.addingTimeInterval(minutes * 60)
            // Newest estimate wins; one more than 2 minutes past its end is stale.
            if end > Date().addingTimeInterval(-120), at > entry.etaAt { entry.eta = end; entry.etaAt = at }
        } else if let limits = json["rateLimits"] as? [[String: Any]], !limits.isEmpty,
                  at > (entry.usage?.savedAt ?? .distantPast) {
            func find(_ kind: String) -> [String: Any]? { limits.first { $0["kind"] as? String == kind } }
            entry.usage = Usage(fiveHour: (find("five_hour")?["percentUsed"] as? NSNumber)?.doubleValue,
                                week: (find("seven_day")?["percentUsed"] as? NSNumber)?.doubleValue,
                                fiveResets: anyDate(find("five_hour")?["resetsAt"]),
                                weekResets: anyDate(find("seven_day")?["resetsAt"]), savedAt: at)
        }
        out[account.name] = entry
    }
    return out
}

final class Store: ObservableObject {
    @Published var accounts: [Account] = []
    @Published var busy = false

    private var order: [String] {
        get { UserDefaults.standard.stringArray(forKey: "order") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "order") }
    }

    init() { refresh() }

    func refresh() {
        let main = mainSettings()
        var list = [Account(name: main.name, colorHex: main.color, isMain: true, dataDir: mainDataDir,
                            pid: mainInstance()?.processIdentifier)]
        let metaDir = akimboHome.appendingPathComponent(".profiles")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: metaDir.path)) ?? []
        for file in files.filter({ $0.hasSuffix(".conf") }).sorted() {
            let name = String(file.dropLast(5))
            let text = (try? String(contentsOf: metaDir.appendingPathComponent(file), encoding: .utf8)) ?? ""
            let conf = parseConf(text)
            let dataDir = conf["DATA_DIR"].map { $0.replacingOccurrences(of: "\\ ", with: " ") }
                ?? akimboHome.appendingPathComponent(name).path
            list.append(Account(name: name, colorHex: conf["COLOR"] ?? "", isMain: false, dataDir: canonical(dataDir),
                                pid: runningInstance(dataDir: dataDir)?.processIdentifier))
        }
        let live = loadLive(list)
        for i in list.indices {
            list[i].usage = live[list[i].name]?.usage ?? loadUsage(list[i].name)
            list[i].etaEnd = live[list[i].name]?.eta
        }
        let saved = order
        list.sort { (saved.firstIndex(of: $0.name) ?? Int.max) < (saved.firstIndex(of: $1.name) ?? Int.max) }
        if list != accounts { accounts = list }
    }

    /// Drag one window onto another: they trade places.
    func swap(_ name: String, with target: String) {
        guard name != target, let a = accounts.firstIndex(where: { $0.name == name }),
              let b = accounts.firstIndex(where: { $0.name == target }) else { return }
        accounts.swapAt(a, b)
        order = accounts.map(\.name)
    }

    /// "grid": 2 across (3 sit 2 on top, 1 below). "row": all side by side.
    @Published var layout = UserDefaults.standard.string(forKey: "layout") ?? "grid" {
        didSet { UserDefaults.standard.set(layout, forKey: "layout") }
    }

    /// Pass from one account: bring it forward with the ask ready to paste into its chat.
    func pass(from a: Account, to target: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("pass this to \(target)", forType: .string)
        open(a)
    }

    var onOpen: (() -> Void)?

    func open(_ a: Account) {
        onOpen?()
        if let pid = a.pid, let app = NSRunningApplication(processIdentifier: pid) {
            app.activate()
        } else if a.isMain {
            guard let claude = NSWorkspace.shared.urlForApplication(withBundleIdentifier: claudeBundleID) else { return }
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true   // don't just focus Work
            NSWorkspace.shared.openApplication(at: claude, configuration: config) { _, _ in }
        } else {
            run(["open", a.name])
        }
    }

    func quit(_ a: Account) {
        guard let pid = a.pid else { return }
        NSRunningApplication(processIdentifier: pid)?.terminate()
    }

    func add(_ name: String) {
        run(["add", name, "--dock", "--no-open"])
    }
    func rename(_ a: Account, to new: String) {
        guard a.isMain else { run(["rename", a.name, new]); return }
        guard new.range(of: "^[A-Za-z0-9][A-Za-z0-9 _-]{0,31}$", options: .regularExpression) != nil,
              !accounts.contains(where: { !$0.isMain && $0.name.caseInsensitiveCompare(new) == .orderedSame })
        else { alert("Can't use that name", "Use letters, digits, spaces, _ or -, and a name no other account has."); return }
        saveMainSettings(name: new, color: a.colorHex)
        order = order.map { $0 == a.name ? new : $0 }
        refresh()
    }
    func delete(_ a: Account) { run(["delete", a.name]) }

    /// Runs the akimbo script and shows its message if it fails.
    func run(_ args: [String]) {
        busy = true
        DispatchQueue.global().async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = [scriptPath] + args
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            proc.standardInput = FileHandle.nullDevice
            var output = ""
            do {
                try proc.run()
                output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                proc.waitUntilExit()
            } catch {
                output = error.localizedDescription
            }
            let ok = proc.terminationReason == .exit && proc.terminationStatus == 0
            DispatchQueue.main.async {
                self.busy = false
                self.refresh()
                if !ok {
                    alert("That didn't work", output.replacingOccurrences(of: "akimbo: ", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
        }
    }
}

// MARK: - Live views

/// One live view of one Claude window, drawn straight into a layer.
final class LivePreview: NSObject, SCStreamOutput, SCStreamDelegate {
    let layer = CALayer()
    let mirror = CALayer()   // the same frames, for the ⌥Tab switcher
    private var stream: SCStream?
    private var windowID: CGWindowID = 0
    private var fps = 0
    private var size = CGSize.zero
    private let queue = DispatchQueue(label: "akimbo.preview")

    override init() {
        super.init()
        for l in [layer, mirror] {
            l.contentsGravity = .resizeAspectFill
            l.backgroundColor = NSColor(white: 0.055, alpha: 1).cgColor
        }
    }

    func show(_ window: SCWindow, fps: Int) {
        // Thumbnail size: at most 840 px wide, about what a card shows. Smaller = cheaper per frame.
        let w = min(window.frame.width * 2, 840)
        let target = CGSize(width: w.rounded(), height: (w * window.frame.height / window.frame.width).rounded())
        if stream != nil, window.windowID == windowID, fps == self.fps,
           abs(target.width - size.width) < 40, abs(target.height - size.height) < 40 { return }
        let config = SCStreamConfiguration()
        config.width = Int(target.width)
        config.height = Int(target.height)
        // fps 0 means one frame every 2 s (Akimbo visible but behind other windows).
        config.minimumFrameInterval = fps > 0 ? CMTime(value: 1, timescale: CMTimeScale(fps)) : CMTime(value: 2, timescale: 1)
        config.queueDepth = 3
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.ignoreShadowsSingleWindow = true
        if let stream, window.windowID == windowID {
            stream.updateConfiguration(config) { _ in }   // same window: just retune
        } else {
            stop()
            let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: config, delegate: self)
            do {
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                s.startCapture { _ in }
                stream = s
            } catch { return }
        }
        windowID = window.windowID
        self.fps = fps
        size = target
    }

    func stop() {
        stream?.stopCapture { _ in }
        stream = nil
        windowID = 0
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = buffer.imageBuffer,
              let surface = CVPixelBufferGetIOSurface(pixels)?.takeUnretainedValue() else { return }
        DispatchQueue.main.async {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.layer.contents = surface
            self.mirror.contents = surface
            CATransaction.commit()
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { if self.stream === stream { self.stream = nil; self.windowID = 0 } }
    }
}

final class Capture: ObservableObject {
    @Published var allowed = CGPreflightScreenCaptureAccess()
    @Published var aspects: [pid_t: CGFloat] = [:]
    @Published var live: Set<pid_t> = []
    private var previews: [pid_t: LivePreview] = [:]
    private var looking = false
    private var lastLook = Date.distantPast
    private var lastKey = ""

    func preview(_ pid: pid_t) -> LivePreview {
        if let p = previews[pid] { return p }
        let p = LivePreview()
        previews[pid] = p
        return p
    }

    /// Called every couple of seconds and whenever the window's visibility changes.
    func update(pids: [pid_t], visible: Bool, front: Bool) {
        if !allowed { allowed = CGPreflightScreenCaptureAccess() }
        guard visible, allowed, !pids.isEmpty else { stopAll(); lastKey = ""; return }
        // Only re-scan for windows when something changed, or every 10 s (window resized/moved).
        let key = "\(pids.sorted())-\(front)"
        if looking || (key == lastKey && -lastLook.timeIntervalSinceNow < 10 && !live.isEmpty) { return }
        looking = true
        lastKey = key
        lastLook = Date()
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { content, _ in
            DispatchQueue.main.async {
                self.looking = false
                guard let content else { return }
                var nowLive: Set<pid_t> = []
                for pid in pids {
                    let candidates = content.windows.filter {
                        $0.owningApplication?.processID == pid && $0.windowLayer == 0
                            && $0.frame.width >= 300 && $0.frame.height >= 200
                    }
                    guard let window = candidates.max(by: { a, b in
                        (a.isOnScreen ? 1 : 0, a.frame.width * a.frame.height)
                            < (b.isOnScreen ? 1 : 0, b.frame.width * b.frame.height)
                    }) else { continue }
                    self.preview(pid).show(window, fps: front ? 2 : 0)
                    let aspect = window.frame.width / window.frame.height
                    if abs((self.aspects[pid] ?? 0) - aspect) > 0.01 { self.aspects[pid] = aspect }
                    nowLive.insert(pid)
                }
                for (pid, p) in self.previews where !nowLive.contains(pid) {
                    p.stop()
                    if !pids.contains(pid) { self.previews[pid] = nil }
                }
                if nowLive != self.live { self.live = nowLive }
            }
        }
    }

    func stopAll() {
        previews.values.forEach { $0.stop() }
        if !live.isEmpty { live = [] }
    }
}

/// Hosts a LivePreview's layer, with the card's rounded corners.
final class PreviewNSView: NSView {
    var mirror = false
    var preview: LivePreview? {
        didSet {
            (mirror ? oldValue?.mirror : oldValue?.layer)?.removeFromSuperlayer()
            if let shown { layer?.addSublayer(shown); needsLayout = true }
        }
    }
    var shown: CALayer? { mirror ? preview?.mirror : preview?.layer }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shown?.frame = bounds
        CATransaction.commit()
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // let SwiftUI get the clicks
}

struct PreviewView: NSViewRepresentable {
    let preview: LivePreview
    var mirror = false
    func makeNSView(context: Context) -> PreviewNSView {
        let v = PreviewNSView()
        v.mirror = mirror
        v.preview = preview
        return v
    }
    func updateNSView(_ v: PreviewNSView, context: Context) {
        if v.preview !== preview { v.preview = preview }
    }
}

// MARK: - Look

/// Frosted glass: the Mac's own blur of what's behind the window, tinted a bit darker.
struct Glass: NSViewRepresentable {
    var radius: CGFloat = 0
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.appearance = NSAppearance(named: .darkAqua)
        if radius > 0 {
            v.wantsLayer = true
            v.layer?.cornerRadius = radius
            v.layer?.cornerCurve = .continuous
            v.layer?.masksToBounds = true
        }
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// Glass plus the darker tint, filling its space.
struct DarkGlass: View {
    var radius: CGFloat = 0
    var body: some View {
        ZStack {
            Glass(radius: radius)
            RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Color(white: 0.04).opacity(0.62))
        }
    }
}

/// A small key label, like Raycast's.
struct KeyCap: View {
    let text: String
    var body: some View {
        Text(text).monospacedDigit()
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(.white.opacity(0.08)))
    }
}

let metaFont = Font.system(size: 11)

// MARK: - Overview

func ask(title: String, message: String, initial: String = "", button: String) -> String? {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.addButton(withTitle: button)
    alert.addButton(withTitle: "Cancel")
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
    field.stringValue = initial
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let value = field.stringValue.trimmingCharacters(in: .whitespaces)
    return value.isEmpty ? nil : value
}

func confirm(title: String, message: String, button: String) -> Bool {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.alertStyle = .warning
    alert.addButton(withTitle: button)
    alert.addButton(withTitle: "Cancel")
    return alert.runModal() == .alertFirstButtonReturn
}

func alert(_ title: String, _ message: String) {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = message
    a.runModal()
}

/// Drag state for rearranging: the card that's moving, how far, and where every card sits.
final class Drag: ObservableObject {
    @Published var name: String?
    @Published var offset: CGSize = .zero
    @Published var over: String?
    var frames: [String: CGRect] = [:]

    func target(at point: CGPoint) -> String? {
        frames.first { $0.key != name && $0.value.contains(point) }?.key
    }
}

struct FramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Small white usage bar: a 1.5 px line, filled white to the percent used.
struct Bar: View {
    let label: String
    let percent: Double
    var body: some View {
        HStack(spacing: 4) {
            Text(label)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.12))
                Capsule().fill(.white.opacity(percent >= 90 ? 0.95 : 0.7))
                    .frame(width: 28 * min(max(percent, 0), 100) / 100)
            }
            .frame(width: 28, height: 3)
        }
        .help("\(label == "5h" ? "5-hour" : "Weekly") limit: \(Int(percent.rounded()))% used")
    }
}

func timeLeft(_ end: Date) -> String {
    let m = Int((end.timeIntervalSinceNow / 60).rounded(.up))
    if m <= 0 { return "finishing" }
    if m < 60 { return "\(m)m left" }
    let h = m / 60, r = m % 60
    return r == 0 ? "\(h)h left" : "\(h)h \(r)m left"
}

struct Card: View {
    @ObservedObject var store: Store
    @ObservedObject var capture: Capture
    @ObservedObject var drag: Drag
    let account: Account
    let maxSize: CGSize
    @State private var hover = false
    @State private var passHover = false

    var aspect: CGFloat { account.pid.flatMap { capture.aspects[$0] } ?? 1.6 }
    /// The biggest window with the real window's shape that fits the space.
    var fitted: CGSize {
        let w = max(1, min(maxSize.width, maxSize.height * aspect))
        return CGSize(width: w.rounded(), height: (w / aspect).rounded())
    }
    var isLive: Bool { account.pid.map { capture.live.contains($0) } ?? false }
    var moving: Bool { drag.name == account.name }
    var lit: Bool { hover || moving || drag.over == account.name }
    let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let pid = account.pid, isLive {
                        PreviewView(preview: capture.preview(pid))
                    } else {
                        placeholder
                    }
                }
                .frame(width: fitted.width, height: fitted.height)
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(.white.opacity(lit ? 0.32 : 0.09), lineWidth: 1))
            .background(shape.fill(.white.opacity(0.03)))
            .animation(.easeOut(duration: 0.25), value: lit)
            .contentShape(shape)
            .onHover { hover = $0 }
            .onTapGesture { store.open(account) }
            .help(account.running ? "Work in \(account.name)" : "Open \(account.name)")
            .gesture(DragGesture(minimumDistance: 6, coordinateSpace: .named("hub"))
                .onChanged { v in
                    drag.name = account.name
                    drag.offset = v.translation
                    let over = drag.target(at: v.location)
                    if over != drag.over { drag.over = over }
                }
                .onEnded { v in
                    let target = drag.target(at: v.location)
                    withAnimation(.spring(duration: 0.35, bounce: 0)) {
                        if let target { store.swap(account.name, with: target) }
                        drag.name = nil
                        drag.over = nil
                        drag.offset = .zero
                    }
                })
            .background(GeometryReader { g in
                Color.clear.preference(key: FramesKey.self, value: [account.name: g.frame(in: .named("hub"))])
            })

            meta.frame(width: fitted.width, alignment: .leading)
        }
        .offset(moving ? drag.offset : .zero)
        .zIndex(moving ? 1 : 0)
        .contextMenu { menu }
    }

    /// One tiny line: name in the account's colour, time left, usage, Pass.
    var meta: some View {
        HStack(spacing: 11) {
            Circle().fill(account.color.opacity(account.running ? 0.9 : 0.4)).frame(width: 6, height: 6)
                .padding(.trailing, -4)
            Text(account.name).foregroundStyle(.white.opacity(account.running ? 0.92 : 0.5))
                .fontWeight(.medium).lineLimit(1)
            if !account.running {
                Text("not open")
            } else {
                if let end = account.etaEnd {
                    TimelineView(.periodic(from: .now, by: 20)) { _ in Text(timeLeft(end)).monospacedDigit() }
                }
                if let u = account.usage {
                    if let h = u.fiveNow { Bar(label: "5h", percent: h) }
                    if let w = u.weekNow { Bar(label: "wk", percent: w) }
                }
            }
            Spacer(minLength: 6)
            if account.running && store.accounts.count > 1 { passMenu }
        }
        .font(metaFont)
        .foregroundStyle(.white.opacity(0.5))
        .padding(.horizontal, 2)
    }

    var passMenu: some View {
        Menu {
            Section("Pass from \(account.name) to") {
                ForEach(store.accounts.filter { $0.name != account.name }) { other in
                    Button("Your \(other.name)") { store.pass(from: account, to: other.name) }
                }
            }
        } label: {
            Text("Pass →").font(metaFont)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(.white.opacity(passHover ? 0.92 : 0.5))
        .onHover { passHover = $0 }
        .animation(.easeOut(duration: 0.15), value: passHover)
        .help("Pass work from \(account.name) to another account")
    }

    var placeholder: some View {
        ZStack {
            Color.white.opacity(0.03)
            Text(!account.running ? "Click to open" : capture.allowed ? "Open" : "Open · click to work in it")
                .font(metaFont).foregroundStyle(.white.opacity(0.35))
        }
    }

    @ViewBuilder var menu: some View {
        Button(account.running ? "Show" : "Open") { store.open(account) }
        if account.running { Button("Quit") { store.quit(account) } }
        Divider()
        Button("Rename…") {
            if let new = ask(title: "Rename \(account.name)", message: "New name:", initial: account.name, button: "Rename") {
                store.rename(account, to: new)
            }
        }.disabled(account.running && !account.isMain)
        if !account.isMain {
            Button("Delete…") {
                if confirm(title: "Delete \(account.name)?",
                           message: "Its Dock icon goes away and its data moves to the Trash.",
                           button: "Delete") { store.delete(account) }
            }.disabled(account.running)
        }
    }
}

/// The Akimbo mark: two thin white rings.
struct Mark: View {
    var size: CGFloat = 18
    var body: some View {
        ZStack {
            Circle().strokeBorder(.white, lineWidth: 1.1).frame(width: size * 0.6, height: size * 0.6).offset(x: -size * 0.165)
            Circle().strokeBorder(.white, lineWidth: 1.1).frame(width: size * 0.6, height: size * 0.6).offset(x: size * 0.165)
        }
        .frame(width: size, height: size * 0.6)
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 10, weight: .regular))
                .foregroundStyle(.white.opacity(hover ? 0.9 : 0.4))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
                .animation(.easeOut(duration: 0.15), value: hover)
                .onHover { hover = $0 }
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

struct HubView: View {
    @ObservedObject var store: Store
    @ObservedObject var capture: Capture
    @StateObject private var drag = Drag()

    /// Rows of accounts: 2 across in the grid (3 sit 2 on top, 1 below), or all in one row.
    var rows: [[Account]] {
        let all = store.accounts
        let cols = store.layout == "row" || all.count <= 2 ? max(all.count, 1) : 2
        return stride(from: 0, to: all.count, by: cols).map { Array(all[$0..<min($0 + cols, all.count)]) }
    }

    static let gap: CGFloat = 22, side: CGFloat = 28, top: CGFloat = 46, bottom: CGFloat = 24, meta: CGFloat = 22

    /// The space each window gets: big, with room under it for its one line.
    func cellSize(_ space: CGSize, rows: [[Account]]) -> CGSize {
        let cols = CGFloat(rows.map(\.count).max() ?? 1)
        let n = CGFloat(max(rows.count, 1))
        let width = (space.width - Self.side * 2 - Self.gap * (cols - 1)) / cols
        let height = (space.height - Self.top - Self.bottom - Self.meta * n - Self.gap * (n - 1)) / n
        return CGSize(width: width, height: height)
    }

    var body: some View {
        ZStack(alignment: .top) {
            DarkGlass().ignoresSafeArea()
            GeometryReader { geo in
                let rows = self.rows
                let size = cellSize(geo.size, rows: rows)
                VStack(spacing: Self.gap) {
                    ForEach(rows.indices, id: \.self) { r in
                        HStack(alignment: .top, spacing: Self.gap) {
                            ForEach(rows[r]) { a in
                                Card(store: store, capture: capture, drag: drag, account: a, maxSize: size)
                            }
                        }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height - Self.top - Self.bottom)
                .offset(y: Self.top)
            }
            .coordinateSpace(name: "hub")
            .onPreferenceChange(FramesKey.self) { drag.frames = $0 }

            // Title bar: the mark and wordmark beside the window buttons, a few quiet controls at the right.
            HStack(spacing: 8) {
                Mark()
                Text("akimbo").font(.system(size: 12.5, weight: .medium)).tracking(0.3).foregroundStyle(.white)
                Spacer()
                if store.busy { ProgressView().controlSize(.mini) }
                if store.accounts.count > 2 {
                    IconButton(symbol: store.layout == "row" ? "square.grid.2x2" : "rectangle.split.3x1",
                               help: store.layout == "row" ? "Two across" : "All in one row") {
                        withAnimation(.spring(duration: 0.35, bounce: 0)) { store.layout = store.layout == "row" ? "grid" : "row" }
                    }
                }
                IconButton(symbol: "plus", help: "Add an account") {
                    if let name = ask(title: "Add an account",
                                      message: "Name it something like Work. It gets its own Dock icon and its own sign-in.",
                                      button: "Add") { store.add(name) }
                }
            }
            .padding(.leading, 82).padding(.trailing, 12).frame(height: 30)

            if !capture.allowed && store.accounts.contains(where: \.running) {
                VStack {
                    Spacer()
                    Button { CGRequestScreenCaptureAccess() } label: {
                        Text("Show live windows · needs Screen Recording")
                            .font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.6))
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 6)
                }
            }
        }
        .frame(minWidth: 640, minHeight: 420)
    }
}

// MARK: - Switcher (hold ⌥Tab)

/// What the switcher shows: every account, in the overview's order and layout, and which one is picked.
final class Switcher: ObservableObject {
    @Published var accounts: [Account] = []
    @Published var selected = 0
    @Published var cell = CGSize(width: 320, height: 200)
    @Published var cols = 2
    var mouseAtOpen = NSPoint.zero
    var rows: [[Int]] {
        stride(from: 0, to: accounts.count, by: max(cols, 1)).map { Array($0..<min($0 + max(cols, 1), accounts.count)) }
    }
    static let pad: CGFloat = 22, gap: CGFloat = 20, meta: CGFloat = 22

    /// Window space per account and the panel size, so it fits the screen.
    func fit(on screen: CGRect) -> CGSize {
        let c = CGFloat(max(cols, 1)), n = CGFloat(max(rows.count, 1))
        var w = min(400, (screen.width * 0.8 - Self.pad * 2 - Self.gap * (c - 1)) / c)
        var h = w / 1.6
        let tallest = screen.height * 0.8
        if n * (h + Self.meta) + Self.gap * (n - 1) + Self.pad * 2 > tallest {
            h = (tallest - Self.pad * 2 - Self.gap * (n - 1)) / n - Self.meta
            w = h * 1.6
        }
        cell = CGSize(width: w.rounded(), height: h.rounded())
        return CGSize(width: c * cell.width + Self.gap * (c - 1) + Self.pad * 2,
                      height: n * (cell.height + Self.meta) + Self.gap * (n - 1) + Self.pad * 2)
    }
}

/// Borderless panels can't take keys unless they say so.
final class SwitcherPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

struct SwitcherView: View {
    @ObservedObject var sw: Switcher
    @ObservedObject var capture: Capture
    let pick: (Int) -> Void
    let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)

    var body: some View {
        VStack(spacing: Switcher.gap) {
            ForEach(sw.rows.indices, id: \.self) { r in
                HStack(alignment: .top, spacing: Switcher.gap) {
                    ForEach(sw.rows[r], id: \.self) { i in
                        if i < sw.accounts.count { SwitchCard(sw: sw, capture: capture, index: i, pick: pick) }
                    }
                }
            }
        }
        .padding(Switcher.pad)
        .background(DarkGlass(radius: 20))
        .overlay(shape.strokeBorder(.white.opacity(0.13), lineWidth: 0.5))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SwitchCard: View {
    @ObservedObject var sw: Switcher
    @ObservedObject var capture: Capture
    let index: Int
    let pick: (Int) -> Void
    let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

    var account: Account { sw.accounts[index] }
    var lit: Bool { sw.selected == index }
    var fitted: CGSize {
        let aspect = account.pid.flatMap { capture.aspects[$0] } ?? 1.6
        let w = max(1, min(sw.cell.width, sw.cell.height * aspect)).rounded()
        return CGSize(width: w, height: (w / aspect).rounded())
    }

    var body: some View {
        VStack(spacing: 7) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let pid = account.pid, capture.live.contains(pid) {
                        PreviewView(preview: capture.preview(pid), mirror: true)
                    } else {
                        ZStack {
                            Color.white.opacity(0.03)
                            if !account.running {
                                Text("Open").font(metaFont).foregroundStyle(.white.opacity(0.35))
                            }
                        }
                    }
                }
                .frame(width: fitted.width, height: fitted.height)
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(.white.opacity(0.08), lineWidth: 0.5))
            .opacity(account.running ? 1 : 0.5)
            .frame(width: sw.cell.width, height: sw.cell.height)

            HStack(spacing: 10) {
                Circle().fill(account.color.opacity(account.running ? 0.9 : 0.4)).frame(width: 6, height: 6)
                    .padding(.trailing, -3)
                Text(account.name).foregroundStyle(.white.opacity(lit ? 0.95 : account.running ? 0.8 : 0.5))
                    .fontWeight(.medium).lineLimit(1)
                if !account.running {
                    Text("not open")
                } else {
                    if let end = account.etaEnd { Text(timeLeft(end)).monospacedDigit() }
                    if let u = account.usage {
                        if let h = u.fiveNow { Bar(label: "5h", percent: h) }
                        if let w = u.weekNow { Bar(label: "wk", percent: w) }
                    }
                }
                Spacer(minLength: 6)
                if index < 9 { KeyCap(text: "\(index + 1)") }
            }
            .font(metaFont)
            .foregroundStyle(.white.opacity(lit ? 0.6 : 0.45))
            .frame(width: fitted.width, height: 15)
        }
        .frame(width: sw.cell.width)
        // The pick: a soft filled highlight around the whole tile, no glow.
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(.white.opacity(lit ? 0.09 : 0))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.white.opacity(lit ? 0.16 : 0), lineWidth: 0.5))
            .padding(-7))
        .contentShape(Rectangle())
        .animation(.easeOut(duration: 0.12), value: lit)
        // Hover picks, but only once the mouse moves, so the panel opening under it changes nothing.
        .onContinuousHover { phase in
            guard case .active = phase, sw.selected != index else { return }
            let m = NSEvent.mouseLocation
            if abs(m.x - sw.mouseAtOpen.x) + abs(m.y - sw.mouseAtOpen.y) > 3 { sw.selected = index }
        }
        .onTapGesture { pick(index) }
    }
}

// MARK: - App

/// Esc hides the overview.
final class OverviewWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) { (NSApp.delegate as? AppDelegate)?.hideOverview() }
}

// Hotkeys (Carbon: no permissions, nothing runs until the keys are pressed):
//   ⌥Tab  tap: flip between your Claude accounts. Hold ⌥: the switcher, like Cmd-Tab
//   ⌥⇧Tab the same, moving backwards
//   ⌥Esc  show or hide the Akimbo overview (closes the switcher if it's up)
func installHotKeys() {
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
        var id = EventHotKeyID()
        GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                          nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
        DispatchQueue.main.async {
            switch id.id {
            case 2: delegate.hold == .idle ? delegate.toggleOverview() : delegate.cancelHold()
            case 3: delegate.optionTab(back: true)
            default: delegate.optionTab(back: false)
            }
        }
        return noErr
    }, 1, &spec, nil, nil)
    for (key, mods, n) in [(kVK_Tab, optionKey, UInt32(1)), (kVK_Escape, optionKey, UInt32(2)),
                           (kVK_Tab, optionKey | shiftKey, UInt32(3))] {
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(key), UInt32(mods), EventHotKeyID(signature: 0x414B4D42, id: n),
                                         GetApplicationEventTarget(), 0, &ref)
        if status != noErr { log("couldn't register hotkey \(n): \(status) (another app may own it)") }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = Store()
    let capture = Capture()
    var window: NSWindow!
    var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = OverviewWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 720),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.title = "Akimbo"
        window.collectionBehavior.insert(.moveToActiveSpace)   // always opens on the Space you're on
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.appearance = NSAppearance(named: .darkAqua)   // dark popovers and alerts to match
        window.contentView = NSHostingView(rootView: HubView(store: store, capture: capture))
        if !window.setFrameUsingName("AkimboOverview") { window.center() }
        window.setFrameAutosaveName("AkimboOverview")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        buildMenu()

        let nc = NotificationCenter.default
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification] {
            nc.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in self?.tick(refresh: false) }
        }
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                     NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.tick(refresh: false) }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tick(refresh: true) }
        tick(refresh: false)

        // Picking an account hides the overview, so there's only ever one window in your way.
        store.onOpen = { [weak self] in self?.window.orderOut(nil) }
        // Remember which Claude you used last, for ⌥Tab.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == claudeBundleID else { return }
            self?.recent.removeAll { $0 == app.processIdentifier }
            self?.recent.insert(app.processIdentifier, at: 0)
            self?.showWindowIfNone(app)
        }
        setUpSwitcher()
        installHotKeys()
    }

    var recent: [pid_t] = []

    /// The Claude ⌥Tab goes to: from a Claude, the account you used before it; anywhere else, the last one.
    func flipTarget(front: pid_t?) -> pid_t? {
        let pids = store.accounts.compactMap(\.pid)
        let ordered = recent.filter(pids.contains) + pids.filter { !recent.contains($0) }
        return pids.contains(front ?? -1) ? ordered.first { $0 != front } : ordered.first
    }

    /// A quick ⌥Tab. Returns false when there's nowhere to go.
    @discardableResult
    func flip(from front: pid_t? = NSWorkspace.shared.frontmostApplication?.processIdentifier) -> Bool {
        store.refresh()
        guard store.accounts.contains(where: \.running) else { showOverview(); return true }
        guard let target = flipTarget(front: front), let app = NSRunningApplication(processIdentifier: target)
        else { return false }
        window.orderOut(nil)
        bringForward(app)
        return true
    }

    // MARK: Switcher

    enum Hold { case idle, pending, open }
    var hold = Hold.idle
    var holdStart = Date()
    var holdTimer: Timer?
    var holdFrom: NSRunningApplication?
    let switcher = Switcher()
    var panel: SwitcherPanel!

    func setUpSwitcher() {
        panel = SwitcherPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = NSHostingView(rootView: SwitcherView(sw: switcher, capture: capture) { [weak self] i in
            self?.commit(i)
        })
        // Clicking into another app closes it, staying where you clicked.
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel,
                                               queue: .main) { [weak self] _ in
            if self?.hold == .open { self?.endHold() }
        }
        // Keys while it's up: arrows move, Return or a number picks, Esc cancels.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, self.hold == .open else { return e }
            let digits: [UInt16: Int] = [18: 0, 19: 1, 20: 2, 21: 3, 23: 4, 22: 5, 26: 6, 28: 7, 25: 8]
            switch e.keyCode {
            case 53: self.cancelHold()
            case 36, 76: self.commit(self.switcher.selected)
            case 123, 126: self.step(-1)
            case 124, 125: self.step(1)
            default:
                if let i = digits[e.keyCode], i < self.switcher.accounts.count { self.commit(i) }
            }
            return nil
        }
    }

    var optionHeld: Bool { NSEvent.modifierFlags.contains(.option) }

    /// ⌥Tab pressed. A quick tap flips like before; holding ⌥ brings up the switcher.
    func optionTab(back: Bool) {
        switch hold {
        case .open:
            step(back ? -1 : 1)
        case .pending:   // a second Tab before the panel showed: show it now and move on
            openSwitcher()
            step(back ? -1 : 1)
        case .idle:
            store.refresh()
            guard optionHeld, store.accounts.count > 1, store.accounts.contains(where: \.running) else {
                log("hotkey ⌥Tab")
                flip()
                return
            }
            let front = NSWorkspace.shared.frontmostApplication
            holdFrom = front == NSRunningApplication.current ? nil : front
            hold = .pending
            holdStart = Date()
            capture.update(pids: store.accounts.compactMap(\.pid), visible: true, front: true)   // warm the previews
            if window.isVisible && !window.isOnActiveSpace { window.orderOut(nil) }
            // Take focus now, while the key press allows it, so letting go can hand it straight on.
            NSApp.activate(ignoringOtherApps: true)
            holdTimer?.invalidate()
            holdTimer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.watchHold() }
            RunLoop.main.add(holdTimer!, forMode: .common)
        }
    }

    /// Runs 60 times a second, only while ⌥ is held after a ⌥Tab.
    func watchHold() {
        if !optionHeld {
            if hold == .open { commit(switcher.selected); return }
            let from = holdFrom
            endHold()
            log("hotkey ⌥Tab")
            if !flip(from: from?.processIdentifier), let from, !from.isTerminated { bringForward(from) }
            return
        }
        if hold == .pending && -holdStart.timeIntervalSinceNow > 0.16 { openSwitcher() }
    }

    func openSwitcher() {
        guard hold == .pending else { return }
        hold = .open
        let all = store.accounts
        switcher.accounts = all
        switcher.cols = store.layout == "row" || all.count <= 2 ? all.count : 2
        let target = flipTarget(front: holdFrom?.processIdentifier)
        switcher.selected = all.firstIndex { $0.pid != nil && $0.pid == target } ?? 0
        let screen = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let size = switcher.fit(on: screen)
        panel.setFrame(NSRect(x: (screen.midX - size.width / 2).rounded(), y: (screen.midY - size.height / 2).rounded(),
                              width: size.width, height: size.height), display: false)
        switcher.mouseAtOpen = NSEvent.mouseLocation
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { $0.duration = 0.12; panel.animator().alphaValue = 1 }
        log("switcher open (\(all.count) accounts)")
    }

    func step(_ by: Int) {
        let n = switcher.accounts.count
        guard n > 0 else { return }
        switcher.selected = ((switcher.selected + by) % n + n) % n
    }

    func endHold() {
        hold = .idle
        holdTimer?.invalidate()
        holdTimer = nil
        panel.orderOut(nil)
        tick(refresh: false)
    }

    /// Go to the account picked in the switcher.
    func commit(_ i: Int) {
        guard hold != .idle, i < switcher.accounts.count else { return }
        let a = switcher.accounts[i]
        endHold()
        window.orderOut(nil)
        log("switcher pick \(a.name)")
        if let pid = a.pid, let app = NSRunningApplication(processIdentifier: pid) { bringForward(app) } else { store.open(a) }
    }

    /// Close the switcher and go back to where you were.
    func cancelHold() {
        guard hold != .idle else { return }
        endHold()
        if let holdFrom, !holdFrom.isTerminated { bringForward(holdFrom) }
    }

    /// Bring a Claude to the front with a window showing. macOS refuses a switch asked for from
    /// the background, so Akimbo takes focus for a moment (the hotkey press allows that) and hands it on.
    func bringForward(_ app: NSRunningApplication) {
        NSApp.activate()
        NSApp.yieldActivation(to: app)
        app.activate(from: NSRunningApplication.current, options: [])
        log("switch to \(app.processIdentifier)")
    }

    /// A Claude came to the front with no window on screen (minimized or closed): ask it to show one,
    /// the same as clicking its Dock icon. Fixes landing on an "invisible" app from ⌥Tab or Cmd-Tab.
    func showWindowIfNone(_ app: NSRunningApplication) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard app.isActive, !hasVisibleWindow(app.processIdentifier) else { return }
            log("no window on screen for \(app.processIdentifier); reopening")
            let target = NSAppleEventDescriptor(processIdentifier: app.processIdentifier)
            let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
                eventID: AEEventID(kAEReopenApplication), targetDescriptor: target,
                returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            _ = try? event.sendEvent(options: [.noReply], timeout: 2)
        }
    }

    /// The app you were in before the overview came up, to go back to.
    var previous: NSRunningApplication?

    func showOverview() {
        log("show overview (was visible: \(window.isVisible), on this Space: \(window.isOnActiveSpace))")
        if let front = NSWorkspace.shared.frontmostApplication, front != NSRunningApplication.current {
            previous = front
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func hideOverview() {
        window.orderOut(nil)
        if let previous, !previous.isTerminated { bringForward(previous) }
    }

    func toggleOverview() {
        if window.isVisible && NSApp.isActive { hideOverview() } else { showOverview() }
    }

    var windowVisible: Bool {
        window.isVisible && !window.isMiniaturized && !NSApp.isHidden && window.occlusionState.contains(.visible)
    }

    func tick(refresh: Bool) {
        let visible = windowVisible || hold != .idle
        if refresh && visible { store.refresh() }   // nothing to keep fresh while hidden
        capture.update(pids: store.accounts.compactMap(\.pid), visible: visible, front: NSApp.isActive)
    }

    // Akimbo stays out of Cmd-Tab (it's an "accessory" app) and keeps running quietly
    // after you close the window, so ⌥Tab always works. Idle, it does nothing.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // Clicking the Dock icon brings the overview back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showOverview()
        return true
    }

    // Right-click in the Dock: jump straight to an account.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        store.refresh()
        let menu = NSMenu()
        for a in store.accounts {
            let item = NSMenuItem(title: (a.running ? "Show " : "Open ") + a.name,
                                  action: #selector(dockOpen(_:)), keyEquivalent: "")
            item.representedObject = a.name
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    @objc func dockOpen(_ item: NSMenuItem) {
        guard let name = item.representedObject as? String,
              let a = store.accounts.first(where: { $0.name == name }) else { return }
        store.open(a)
    }

    func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Hide Akimbo", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit Akimbo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.mainMenu = main
    }
}

/// True if the process has a normal-sized window on the current screen.
func hasVisibleWindow(_ pid: pid_t) -> Bool {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
    return list.contains {
        ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0
            && ((($0[kCGWindowBounds as String] as? [String: Any])?["Height"] as? Double) ?? 0) > 200
    }
}

func log(_ message: String) {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Akimbo")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("akimbo.log")
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
    else { try? line.write(to: url, atomically: true, encoding: .utf8) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // no Cmd-Tab entry; the Dock icon still opens it
app.run()

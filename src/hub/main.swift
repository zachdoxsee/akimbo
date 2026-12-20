// Akimbo: one window that shows your Claude accounts side by side, floating on
// a wallpaper you pick. Each card is a live view of that account's real Claude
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
    var savedAt: Date
}

struct Account: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let colorHex: String
    let isMain: Bool
    var pid: pid_t?
    var usage: Usage?
    var running: Bool { pid != nil }
    var color: Color { hexColor(colorHex) }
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
    guard hex.count == 6, let v = UInt32(hex, radix: 16) else { return .accentColor }
    return Color(red: Double((v >> 16) & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255,
                 blue: Double(v & 0xff) / 255)
}

func loadUsage(_ name: String) -> Usage? {
    let url = akimboHome.appendingPathComponent(".cli/\(name)/akimbo-usage.json")
    guard let data = try? Data(contentsOf: url),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let limits = json["rate_limits"] as? [String: Any] else { return nil }
    func pct(_ key: String) -> Double? { (limits[key] as? [String: Any])?["used_percentage"] as? Double }
    let saved = (json["saved_at"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? .distantPast
    return Usage(fiveHour: pct("five_hour"), week: pct("seven_day"), savedAt: saved)
}

func usageText(_ u: Usage) -> String {
    var parts: [String] = []
    if let h = u.fiveHour { parts.append("5h \(Int(h.rounded()))%") }
    if let w = u.week { parts.append("week \(Int(w.rounded()))%") }
    return parts.joined(separator: " · ")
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
        var list = [Account(name: main.name, colorHex: main.color, isMain: true,
                            pid: mainInstance()?.processIdentifier, usage: nil)]
        let metaDir = akimboHome.appendingPathComponent(".profiles")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: metaDir.path)) ?? []
        for file in files.filter({ $0.hasSuffix(".conf") }).sorted() {
            let name = String(file.dropLast(5))
            let text = (try? String(contentsOf: metaDir.appendingPathComponent(file), encoding: .utf8)) ?? ""
            let conf = parseConf(text)
            let dataDir = conf["DATA_DIR"].map { $0.replacingOccurrences(of: "\\ ", with: " ") }
                ?? akimboHome.appendingPathComponent(name).path
            list.append(Account(name: name, colorHex: conf["COLOR"] ?? "", isMain: false,
                                pid: runningInstance(dataDir: dataDir)?.processIdentifier,
                                usage: loadUsage(name)))
        }
        let saved = order
        list.sort { (saved.firstIndex(of: $0.name) ?? Int.max) < (saved.firstIndex(of: $1.name) ?? Int.max) }
        if list != accounts { accounts = list }
    }

    /// Drag-to-rearrange: put `name` where `target` is.
    func move(_ name: String, to target: String) {
        guard name != target, let from = accounts.firstIndex(where: { $0.name == name }),
              let to = accounts.firstIndex(where: { $0.name == target }) else { return }
        withAnimation(.spring(duration: 0.3)) { accounts.move(fromOffsets: [from], toOffset: to > from ? to + 1 : to) }
        order = accounts.map(\.name)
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
    private var stream: SCStream?
    private var windowID: CGWindowID = 0
    private var fps = 0
    private var size = CGSize.zero
    private let queue = DispatchQueue(label: "akimbo.preview")

    override init() {
        super.init()
        layer.contentsGravity = .resizeAspectFill
        layer.backgroundColor = NSColor(white: 0.1, alpha: 1).cgColor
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
    var preview: LivePreview? {
        didSet {
            oldValue?.layer.removeFromSuperlayer()
            if let preview { layer?.addSublayer(preview.layer); needsLayout = true }
        }
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preview?.layer.frame = bounds
        CATransaction.commit()
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // let SwiftUI get the clicks
}

struct PreviewView: NSViewRepresentable {
    let preview: LivePreview
    func makeNSView(context: Context) -> PreviewNSView {
        let v = PreviewNSView()
        v.preview = preview
        return v
    }
    func updateNSView(_ v: PreviewNSView, context: Context) {
        if v.preview !== preview { v.preview = preview }
    }
}

// MARK: - Wallpaper

struct Preset {
    let name: String
    let colors: [Color]
}

let presets: [Preset] = [
    Preset(name: "Dusk", colors: [Color(red: 0.16, green: 0.10, blue: 0.30), Color(red: 0.55, green: 0.25, blue: 0.35), Color(red: 0.85, green: 0.47, blue: 0.34)]),
    Preset(name: "Ocean", colors: [Color(red: 0.03, green: 0.09, blue: 0.22), Color(red: 0.05, green: 0.30, blue: 0.45), Color(red: 0.20, green: 0.62, blue: 0.68)]),
    Preset(name: "Forest", colors: [Color(red: 0.04, green: 0.12, blue: 0.09), Color(red: 0.12, green: 0.33, blue: 0.24), Color(red: 0.55, green: 0.65, blue: 0.42)]),
    Preset(name: "Graphite", colors: [Color(red: 0.07, green: 0.07, blue: 0.08), Color(red: 0.18, green: 0.18, blue: 0.20), Color(red: 0.32, green: 0.32, blue: 0.35)]),
    Preset(name: "Blush", colors: [Color(red: 0.30, green: 0.14, blue: 0.28), Color(red: 0.72, green: 0.42, blue: 0.55), Color(red: 0.96, green: 0.74, blue: 0.66)]),
]

final class Theme: ObservableObject {
    /// "black", "preset:<n>", "desktop", or "image:<path>"
    @Published var wallpaper: String {
        didSet { UserDefaults.standard.set(wallpaper, forKey: "wallpaper"); loadImage() }
    }
    @Published private(set) var image: NSImage?

    init() {
        // New look: everyone starts on black once; after that it's your pick.
        if !UserDefaults.standard.bool(forKey: "blackDefaultApplied") {
            UserDefaults.standard.set(true, forKey: "blackDefaultApplied")
            UserDefaults.standard.set("black", forKey: "wallpaper")
        }
        wallpaper = UserDefaults.standard.string(forKey: "wallpaper") ?? "black"
        loadImage()
    }

    private func loadImage() {
        if wallpaper == "desktop", let screen = NSScreen.main,
           let url = NSWorkspace.shared.desktopImageURL(for: screen) {
            image = NSImage(contentsOf: url)
        } else if wallpaper.hasPrefix("image:") {
            image = NSImage(contentsOfFile: String(wallpaper.dropFirst(6)))
        } else {
            image = nil
        }
    }

    var preset: Preset {
        let n = Int(wallpaper.dropFirst(7)) ?? 0
        return presets[wallpaper.hasPrefix("preset:") && n < presets.count ? n : 0]
    }

    var isBlack: Bool { wallpaper == "black" || (!wallpaper.hasPrefix("preset:") && image == nil) }

    /// Pick a photo. Akimbo keeps its own copy, so moving or deleting the original doesn't matter.
    func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = "Choose a photo for Akimbo's background"
        panel.prompt = "Use Photo"
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Akimbo")
        let ext = url.pathExtension.isEmpty ? "jpg" : url.pathExtension.lowercased()
        // A new name each time, so the image cache never shows the old photo.
        let copy = dir.appendingPathComponent("wallpaper-\(Int(Date().timeIntervalSince1970)).\(ext)")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for old in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
                where old.hasPrefix("wallpaper-") { try? FileManager.default.removeItem(at: dir.appendingPathComponent(old)) }
            try FileManager.default.copyItem(at: url, to: copy)
            wallpaper = "image:\(copy.path)"
        } catch {
            wallpaper = "image:\(url.path)"
        }
    }
}

struct WallpaperView: View {
    @ObservedObject var theme: Theme
    var body: some View {
        ZStack {
            Color.black
            if let image = theme.image {
                Image(nsImage: image).resizable().scaledToFill()
                    .overlay(Color.black.opacity(0.28))
            } else if theme.isBlack {
                // Jet black, a shade lifted at the top so it reads as deep rather than flat.
                LinearGradient(colors: [Color(white: 0.085), Color(white: 0.035), .black],
                               startPoint: .top, endPoint: .bottom)
                RadialGradient(colors: [.white.opacity(0.045), .clear],
                               center: UnitPoint(x: 0.5, y: -0.1), startRadius: 0, endRadius: 800)
            } else {
                LinearGradient(colors: theme.preset.colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            }
            // Soft vignette on every background: draws the eye to the cards.
            RadialGradient(colors: [.clear, .black.opacity(0.45)],
                           center: .center, startRadius: 300, endRadius: 1100)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

struct ThemePicker: View {
    @ObservedObject var theme: Theme
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Background").font(.system(size: 13, weight: .semibold))
            HStack(spacing: 10) {
                swatch(selected: theme.isBlack, help: "Black") {
                    LinearGradient(colors: [Color(white: 0.14), .black], startPoint: .top, endPoint: .bottom)
                } action: { theme.wallpaper = "black" }
                ForEach(presets.indices, id: \.self) { i in
                    swatch(selected: theme.wallpaper == "preset:\(i)", help: presets[i].name) {
                        LinearGradient(colors: presets[i].colors, startPoint: .topLeading, endPoint: .bottomTrailing)
                    } action: { theme.wallpaper = "preset:\(i)" }
                }
                swatch(selected: theme.wallpaper == "desktop", help: "Same as your desktop") {
                    Image(systemName: "desktopcomputer").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(.quaternary)
                } action: { theme.wallpaper = "desktop" }
            }
            Button { theme.chooseImage() } label: {
                HStack(spacing: 10) {
                    Group {
                        if theme.wallpaper.hasPrefix("image:"), let image = theme.image {
                            Image(nsImage: image).resizable().scaledToFill()
                        } else {
                            Image(systemName: "photo.badge.plus").font(.system(size: 15))
                                .frame(maxWidth: .infinity, maxHeight: .infinity).background(.white.opacity(0.06))
                        }
                    }
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(theme.wallpaper.hasPrefix("image:") ? Color.accentColor : .white.opacity(0.15),
                                      lineWidth: theme.wallpaper.hasPrefix("image:") ? 2 : 1))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(theme.wallpaper.hasPrefix("image:") ? "Change photo…" : "Upload a photo…")
                            .font(.system(size: 12, weight: .medium))
                        Text("Any image from your Mac").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .frame(width: 330)
    }

    func swatch<V: View>(selected: Bool, help: String, @ViewBuilder content: () -> V,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            content()
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor : .white.opacity(0.15), lineWidth: selected ? 2 : 1))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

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

struct Card: View {
    @ObservedObject var store: Store
    @ObservedObject var capture: Capture
    let account: Account
    let maxSize: CGSize
    @State private var hover = false

    var aspect: CGFloat { account.pid.flatMap { capture.aspects[$0] } ?? 1.6 }
    /// The biggest card with the window's shape that fits the space.
    var fitted: CGSize {
        let w = max(1, min(maxSize.width, maxSize.height * aspect))
        return CGSize(width: w.rounded(), height: (w / aspect).rounded())
    }
    var isLive: Bool { account.pid.map { capture.live.contains($0) } ?? false }

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                if let pid = account.pid, isLive {
                    PreviewView(preview: capture.preview(pid))
                } else {
                    placeholder
                }
            }
            .frame(width: fitted.width, height: fitted.height)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            // Hairline edge, a touch brighter along the top like light catching glass.
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(LinearGradient(colors: [.white.opacity(hover ? 0.32 : 0.16), .white.opacity(hover ? 0.12 : 0.05)],
                                             startPoint: .top, endPoint: .bottom), lineWidth: 1))
            // Shadow and the account-colour glow sit on a plain shape behind the live view,
            // so they're drawn once, not on every frame.
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.black)
                .shadow(color: .white.opacity(hover ? 0.13 : 0.07), radius: hover ? 70 : 55)
                .shadow(color: .black.opacity(0.7), radius: 30, y: 18))
            .scaleEffect(hover ? 1.01 : 1)
            .animation(.easeOut(duration: 0.22), value: hover)
            .contentShape(RoundedRectangle(cornerRadius: 16))
            .onHover { hover = $0 }
            .onTapGesture { store.open(account) }
            .help(account.running ? "Work in \(account.name)" : "Open \(account.name)")

            HStack(spacing: 8) {
                Circle().fill(account.color).frame(width: 6, height: 6)
                    .shadow(color: .white.opacity(account.running ? 0.5 : 0), radius: 4)
                    .opacity(account.running ? 1 : 0.45)
                Text(account.name).font(.system(size: 13, weight: .medium)).tracking(0.2)
                    .foregroundStyle(.white.opacity(0.92))
                if let status {
                    Text(status).font(.system(size: 12)).foregroundStyle(.white.opacity(0.45))
                }
            }
            .shadow(color: .black.opacity(0.5), radius: 6)
        }
        .onDrag { NSItemProvider(object: account.name as NSString) }
        .onDrop(of: [.text], isTargeted: nil) { items in
            items.first?.loadObject(ofClass: NSString.self) { obj, _ in
                guard let name = obj as? String else { return }
                DispatchQueue.main.async { store.move(name, to: account.name) }
            }
            return true
        }
        .contextMenu { menu }
    }

    var status: String? {
        if !account.running { return "Not open" }
        return account.usage.map(usageText)
    }

    var placeholder: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.09), Color(white: 0.04)], startPoint: .top, endPoint: .bottom)
            VStack(spacing: 10) {
                Circle().fill(account.color).frame(width: 34, height: 34)
                    .overlay(Text(String(account.name.prefix(1))).font(.system(size: 16, weight: .bold)).foregroundStyle(.white))
                if !account.running {
                    Text("Click to open").font(.system(size: 12)).foregroundStyle(.secondary)
                } else if !capture.allowed {
                    Text("Open · click to work in it").font(.system(size: 12)).foregroundStyle(.secondary)
                } else {
                    Text("Open").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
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

struct CircleButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(hover ? 0.95 : 0.7))
                .frame(width: 30, height: 30)
                .background(Circle().fill(.white.opacity(hover ? 0.12 : 0.06)))
                .overlay(Circle().strokeBorder(.white.opacity(hover ? 0.22 : 0.1), lineWidth: 1))
                .animation(.easeOut(duration: 0.15), value: hover)
                .onHover { hover = $0 }
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

struct HubView: View {
    @ObservedObject var store: Store
    @ObservedObject var theme: Theme
    @ObservedObject var capture: Capture
    @State private var showTheme = false

    var body: some View {
        ZStack {
            WallpaperView(theme: theme)
            GeometryReader { geo in
                let n = CGFloat(max(store.accounts.count, 1))
                let spacing: CGFloat = 36
                let size = CGSize(width: (geo.size.width - 96 - spacing * (n - 1)) / n,
                                  height: geo.size.height - 56 - 56 - 30)
                HStack(spacing: spacing) {
                    ForEach(store.accounts) { a in
                        Card(store: store, capture: capture, account: a, maxSize: size)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .padding(.top, 20)

            VStack {
                HStack(spacing: 8) {
                    Spacer()
                    if store.busy { ProgressView().controlSize(.small).padding(.trailing, 4) }
                    CircleButton(symbol: "plus", help: "Add an account") {
                        if let name = ask(title: "Add an account",
                                          message: "Name it something like Work. It gets its own Dock icon and its own sign-in.",
                                          button: "Add") { store.add(name) }
                    }
                    CircleButton(symbol: "photo", help: "Background") { showTheme.toggle() }
                        .popover(isPresented: $showTheme, arrowEdge: .bottom) { ThemePicker(theme: theme) }
                }
                .padding(.top, 10).padding(.trailing, 14)
                Spacer()
                if !capture.allowed && store.accounts.contains(where: \.running) {
                    Button {
                        CGRequestScreenCaptureAccess()
                    } label: {
                        Label("Show live views (needs Screen Recording)", systemImage: "eye")
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.8))
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(Capsule().fill(.white.opacity(0.06)))
                            .overlay(Capsule().strokeBorder(.white.opacity(0.1), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 18)
                }
            }
        }
        .frame(minWidth: 720, minHeight: 440)
    }
}

// MARK: - App

/// Esc hides the overview.
final class OverviewWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) { (NSApp.delegate as? AppDelegate)?.hideOverview() }
}

// Hotkeys (Carbon: no permissions, nothing runs until the keys are pressed):
//   ⌥Tab  flip between your Claude accounts
//   ⌥Esc  show or hide the Akimbo overview
func installHotKeys() {
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
        var id = EventHotKeyID()
        GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                          nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
        DispatchQueue.main.async {
            log("hotkey \(id.id == 2 ? "⌥Esc" : "⌥Tab")")
            id.id == 2 ? delegate.toggleOverview() : delegate.flip()
        }
        return noErr
    }, 1, &spec, nil, nil)
    for (key, n) in [(kVK_Tab, UInt32(1)), (kVK_Escape, UInt32(2))] {
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(key), UInt32(optionKey), EventHotKeyID(signature: 0x414B4D42, id: n),
                                         GetApplicationEventTarget(), 0, &ref)
        if status != noErr { log("couldn't register hotkey \(n): \(status) (another app may own it)") }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = Store()
    let theme = Theme()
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
        window.backgroundColor = .black
        window.appearance = NSAppearance(named: .darkAqua)   // dark popovers and alerts to match
        window.contentView = NSHostingView(rootView: HubView(store: store, theme: theme, capture: capture))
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
        installHotKeys()
    }

    var recent: [pid_t] = []

    /// ⌥Tab: in a Claude, go to the other account; anywhere else, back to the Claude you used last.
    func flip() {
        store.refresh()
        let pids = store.accounts.compactMap(\.pid)
        guard !pids.isEmpty else { showOverview(); return }
        let ordered = recent.filter(pids.contains) + pids.filter { !recent.contains($0) }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let target = pids.contains(front ?? -1) ? ordered.first { $0 != front } : ordered.first
        guard let target, let app = NSRunningApplication(processIdentifier: target) else { return }
        window.orderOut(nil)
        bringForward(app)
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
        let visible = windowVisible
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

// Akimbo launcher: one compiled binary, two jobs.
//
// 1. Inside a profile wrapper app (Info.plist has AkimboDataDir), it starts that
//    profile's Claude instance, or brings it forward if it is already running,
//    then quits.
// 2. From the command line, `AkimboLauncher make-icon <out.png> <hex> <letter>`
//    renders Claude's icon with a coloured badge, for the akimbo script.
//
// Claude.app itself is never modified.

import AppKit

// MARK: - Launcher app

final class LauncherDelegate: NSObject, NSApplicationDelegate {
    let dataDir: String
    let profileName: String

    init(dataDir: String, profileName: String) {
        self.dataDir = dataDir
        self.profileName = profileName
    }

    // Open (or bring forward) the profile, then quit, so each account is one
    // entry in Cmd-Tab rather than a launcher plus a Claude window.
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let existing = runningInstance(dataDir: dataDir) {
            existing.activate()
            startSignInHelper()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
            return
        }
        try? FileManager.default.createDirectory(atPath: dataDir, withIntermediateDirectories: true)
        guard let claudeURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: claudeBundleID) else {
            fail("Claude isn't installed. Install the Claude desktop app, then try again.")
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true   // same as `open -n`
        config.arguments = ["--user-data-dir=\(dataDir)"]
        config.activates = true
        NSWorkspace.shared.openApplication(at: claudeURL, configuration: config) { app, error in
            DispatchQueue.main.async {
                if app == nil {
                    self.fail("Couldn't start Claude for \(self.profileName): \(error?.localizedDescription ?? "unknown error")")
                } else {
                    startSignInHelper()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
                }
            }
        }
    }

    func fail(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Akimbo"
        alert.informativeText = message
        alert.runModal()
        NSApp.terminate(nil)
    }
}

// MARK: - Icon rendering

func color(fromHex hex: String) -> NSColor {
    var s = hex.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("#") { s.removeFirst() }
    guard s.count == 6, let v = UInt32(s, radix: 16) else { return .systemBlue }
    return NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255,
                   green: CGFloat((v >> 8) & 0xff) / 255,
                   blue: CGFloat(v & 0xff) / 255, alpha: 1)
}

/// Claude's icon with a coloured ring around it and a badge holding `letter`.
func makeIcon(outPath: String, hex: String, letter: String) -> Bool {
    guard let claudeURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: claudeBundleID) else {
        FileHandle.standardError.write("Claude.app not found\n".data(using: .utf8)!)
        return false
    }
    let base = NSWorkspace.shared.icon(forFile: claudeURL.path)
    let side = 1024
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return false }
    rep.size = NSSize(width: side, height: side)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let full = NSRect(x: 0, y: 0, width: side, height: side)
    let tint = color(fromHex: hex)

    base.draw(in: full, from: .zero, operation: .sourceOver, fraction: 1)

    // Badge, bottom right.
    let d: CGFloat = 440
    let badge = NSRect(x: CGFloat(side) - d - 24, y: 24, width: d, height: d)
    NSColor.white.setFill()
    NSBezierPath(ovalIn: badge).fill()
    tint.setFill()
    NSBezierPath(ovalIn: badge.insetBy(dx: 26, dy: 26)).fill()

    let text = String(letter.prefix(2)).uppercased() as NSString
    let font = NSFont.systemFont(ofSize: text.length > 1 ? 190 : 260, weight: .heavy)
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
    let size = text.size(withAttributes: attrs)
    text.draw(at: NSPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2 + font.descender / 2),
              withAttributes: attrs)
    NSGraphicsContext.restoreGraphicsState()

    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
    do { try png.write(to: URL(fileURLWithPath: outPath)) } catch { return false }
    return true
}

/// The Akimbo app's own icon: two thin white rings on matte black, a faint fill where they cross.
func makeHubIcon(outPath: String) -> Bool {
    let side = 1024
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return false }
    rep.size = NSSize(width: side, height: side)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // macOS icon grid: 824pt body centred in 1024.
    let body = NSRect(x: 100, y: 100, width: 824, height: 824)
    let shape = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
    // Matte black, the faintest lift at the top.
    NSGradient(starting: color(fromHex: "141414"), ending: color(fromHex: "070707"))!.draw(in: shape, angle: -90)
    NSColor.white.withAlphaComponent(0.10).setStroke()
    let edge = NSBezierPath(roundedRect: body.insetBy(dx: 1.5, dy: 1.5), xRadius: 184, yRadius: 184)
    edge.lineWidth = 3
    edge.stroke()
    let d: CGFloat = 380, shift: CGFloat = 105
    let left = NSRect(x: body.midX - d / 2 - shift, y: body.midY - d / 2, width: d, height: d)
    let right = NSRect(x: body.midX - d / 2 + shift, y: body.midY - d / 2, width: d, height: d)
    // Where the rings cross: a faint white fill.
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(ovalIn: left).addClip()
    NSColor.white.withAlphaComponent(0.12).setFill()
    NSBezierPath(ovalIn: right).fill()
    NSGraphicsContext.restoreGraphicsState()
    NSColor.white.setStroke()
    for r in [left, right] {
        let ring = NSBezierPath(ovalIn: r)
        ring.lineWidth = 22
        ring.stroke()
    }
    NSGraphicsContext.restoreGraphicsState()
    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
    return (try? png.write(to: URL(fileURLWithPath: outPath))) != nil
}

// MARK: - Entry point

let args = CommandLine.arguments
if args.count >= 2 && args[1] == "make-icon" {
    guard args.count == 5 else {
        print("usage: AkimboLauncher make-icon <out.png> <hex colour> <letter>")
        exit(2)
    }
    exit(makeIcon(outPath: args[2], hex: args[3], letter: args[4]) ? 0 : 1)
}

if args.count == 3 && args[1] == "make-hub-icon" {
    exit(makeHubIcon(outPath: args[2]) ? 0 : 1)
}

let info = Bundle.main.infoDictionary ?? [:]
guard let dataDir = info["AkimboDataDir"] as? String else {
    print("AkimboLauncher runs inside an Akimbo profile app. Use the akimbo script to make one.")
    exit(2)
}
let app = NSApplication.shared
let delegate = LauncherDelegate(dataDir: dataDir,
                                profileName: info["AkimboProfileName"] as? String ?? "this profile")
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()

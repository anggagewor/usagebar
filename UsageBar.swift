import AppKit
import SwiftUI

let home = FileManager.default.homeDirectoryForCurrentUser.path
let kiroCLI = home + "/.local/bin/kiro-cli"
let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
let claudeColor = Color(red: 0.85, green: 0.47, blue: 0.34)
let kiroColor = Color(red: 0.48, green: 0.38, blue: 1.0)

struct Meter { let name: String; let pct: Double; let note: String }
struct Usage {
    var label = "…"           // short text for the menu bar
    var plan: String? = nil
    var meters: [Meter] = []
    var error: String? = nil  // shown instead of meters
    var stale: String? = nil  // shown above meters when they're old data
    var retryAfter: Double? = nil // seconds, set on HTTP 429
}

// On a 429 keep the last good numbers (marked stale) instead of blanking the card to "?".
func keepOnRateLimit(old: Usage, new: Usage, since: Date) -> Usage {
    guard new.retryAfter != nil, !old.meters.isEmpty else { return new }
    if old.stale != nil { return old } // already stale, keep the original time
    let f = DateFormatter(); f.dateFormat = "HH:mm"
    var u = old
    u.label += "*"
    u.stale = "Rate-limited, showing data from " + f.string(from: since)
    return u
}

// Runs a CLI with a kill timer; returns combined output.
func run(_ path: String, _ args: [String], timeout: Double = 60) -> String {
    let p = Process(), out = Pipe()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
    p.standardOutput = out; p.standardError = out
    do { try p.run() } catch { return "\(path) failed: \(error.localizedDescription)" }
    let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit(); killer.cancel()
    return String(decoding: data, as: UTF8.self)
}

// Claude Code keeps its OAuth login in the Keychain; `security` is already on that item's ACL, so no prompt.
// Read-only: we never refresh the token (that would rotate it under Claude Code).
func claudeLogin() -> [String: Any]? {
    let raw = run("/usr/bin/security", ["find-generic-password", "-s", "Claude Code-credentials", "-w"], timeout: 10)
    let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
    return obj?["claudeAiOauth"] as? [String: Any]
}

// Parses the /api/oauth/usage response.
func parseClaude(_ data: Data) -> Usage {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let five = (obj["five_hour"] as? [String: Any])?["utilization"] as? Double
    else { return Usage(label: "?", error: "Unexpected response") }
    let iso = DateFormatter(); iso.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"; iso.timeZone = TimeZone(identifier: "UTC")
    let out = DateFormatter(); out.dateFormat = "EEE HH:mm"
    var u = Usage(label: "\(Int(five))%")
    for (key, name) in [("five_hour", "5-hour session"), ("seven_day", "Weekly")] {
        guard let w = obj[key] as? [String: Any], let pct = w["utilization"] as? Double else { continue }
        // resets_at has microseconds + "+00:00"; the first 19 chars (UTC) are enough.
        let reset = (w["resets_at"] as? String).flatMap { iso.date(from: String($0.prefix(19))) }
        u.meters.append(Meter(name: name, pct: pct, note: reset.map { "Resets " + out.string(from: $0) } ?? ""))
    }
    return u
}

func fetchClaude() -> Usage {
    guard let login = claudeLogin(), let token = login["accessToken"] as? String
    else { return Usage(label: "?", error: "Not logged in to Claude Code") }
    var req = URLRequest(url: usageURL, timeoutInterval: 20)
    req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
    var result = Usage(label: "?", error: "Request failed")
    let done = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: req) { data, resp, err in
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 200, let data = data { result = parseClaude(data) }
        else if code == 401 { result.error = "Login expired, open Claude Code once" }
        else if code == 429 {
            result.error = "Rate-limited (HTTP 429), retrying"
            result.retryAfter = Double((resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 300
        }
        else { result.error = err?.localizedDescription ?? "HTTP \(code)" }
        done.signal()
    }.resume()
    done.wait()
    result.plan = (login["subscriptionType"] as? String)?.uppercased()
    return result
}

// Parses `kiro-cli chat --no-interactive /usage` output, e.g.
// "Estimated Usage | resets on 2027-01-01 | KIRO PRO+" / "Credits (0.00 of 2000 covered in plan), 0.0%".
func parseKiro(_ text: String) -> Usage {
    let clean = text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[a-zA-Z]", with: "", options: .regularExpression)
    let lines = clean.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    guard let credits = lines.first(where: { $0.hasPrefix("Credits") }),
          let r = credits.range(of: "[0-9.]+(?=%)", options: .regularExpression), let pct = Double(credits[r])
    else { return Usage(label: "?", error: lines.last ?? "No output from kiro-cli") }
    let parts = lines.first(where: { $0.hasPrefix("Estimated") })?.components(separatedBy: " | ") ?? []
    let amount = credits.range(of: "[0-9.]+ of [0-9.]+", options: .regularExpression).map { String(credits[$0]) }
    let reset = parts.first(where: { $0.hasPrefix("resets on ") }).map { "Resets " + $0.dropFirst(10) }
    let note = [amount.map { $0 + " credits" }, reset].compactMap { $0 }.joined(separator: " · ")
    return Usage(label: "\(Int(pct.rounded()))%", plan: parts.count > 2 ? parts.last : nil,
                 meters: [Meter(name: "Credits", pct: pct, note: note)])
}

// MARK: - Menu panel (SwiftUI inside an NSMenuItem)

struct Bar: View {
    let pct: Double, tint: Color
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(pct >= 90 ? .red : pct >= 70 ? .orange : tint)
                    .frame(width: max(6, g.size.width * min(pct, 100) / 100))
            }
        }.frame(height: 6)
    }
}

struct Card: View {
    let title: String, tint: Color, usage: Usage
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Circle().fill(tint).frame(width: 8, height: 8)
                Text(title).font(.system(size: 13, weight: .semibold))
                Spacer()
                if let plan = usage.plan {
                    Text(plan).font(.system(size: 9, weight: .bold)).foregroundColor(tint)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(tint.opacity(0.15), in: Capsule())
                }
            }
            if let s = usage.stale {
                Label(s, systemImage: "clock").font(.system(size: 11))
            }
            if let err = usage.error {
                Label(err, systemImage: "exclamationmark.triangle").font(.system(size: 11)).foregroundColor(.secondary)
            } else if usage.meters.isEmpty {
                Text("Loading…").font(.system(size: 11)).foregroundColor(.secondary)
            }
            ForEach(usage.meters.indices, id: \.self) { i in
                let m = usage.meters[i]
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(m.name).font(.system(size: 11))
                        Spacer()
                        Text("\(Int(m.pct.rounded()))%").font(.system(size: 11, weight: .semibold).monospacedDigit())
                    }
                    Bar(pct: m.pct, tint: tint)
                    Text(m.note).font(.system(size: 10))
                }
            }
        }
        .padding(12)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct Panel: View {
    let claude: Usage, kiro: Usage, updated: Date
    var body: some View {
        VStack(spacing: 8) {
            Card(title: "Claude", tint: claudeColor, usage: claude)
            Card(title: "Kiro", tint: kiroColor, usage: kiro)
            Text("Updated \(updated.formatted(date: .omitted, time: .shortened))")
                .font(.system(size: 10)).foregroundColor(.secondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 6).frame(width: 290)
    }
}

// MARK: - Icons

// Gauge glyph shared by the menu bar icon and the app icon.
func drawGauge(_ r: NSRect, _ color: NSColor, _ w: CGFloat) {
    color.setStroke(); color.setFill()
    let c = NSPoint(x: r.midX, y: r.minY + r.height * 0.36), radius = r.width * 0.42
    let arc = NSBezierPath()
    arc.appendArc(withCenter: c, radius: radius, startAngle: 200, endAngle: -20, clockwise: true)
    let a = CGFloat.pi * 0.27
    arc.move(to: c); arc.line(to: NSPoint(x: c.x + cos(a) * radius * 0.78, y: c.y + sin(a) * radius * 0.78))
    arc.lineWidth = w; arc.lineCapStyle = .round; arc.stroke()
    NSBezierPath(ovalIn: NSRect(x: c.x - w, y: c.y - w, width: w * 2, height: w * 2)).fill()
}

func writeAppIcon(_ path: String) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let body = NSRect(x: 100, y: 100, width: 824, height: 824) // macOS icon grid margin
    NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185).addClip()
    NSGradient(starting: NSColor(claudeColor), ending: NSColor(kiroColor))!.draw(in: body, angle: -45)
    drawGauge(body.insetBy(dx: 150, dy: 150), .white, 64)
    NSGraphicsContext.current = nil
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

// MARK: - App

class App: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var claude = Usage(), kiro = Usage(), updated = Date()
    let host = NSHostingView(rootView: Panel(claude: Usage(), kiro: Usage(), updated: Date()))

    func applicationDidFinishLaunching(_ n: Notification) {
        let icon = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { r in
            drawGauge(r.insetBy(dx: 1, dy: 1), .black, 1.7); return true }
        icon.isTemplate = true // follows light/dark menu bar
        item.button?.image = icon
        item.button?.imagePosition = .imageLeft
        let menu = NSMenu(), panel = NSMenuItem()
        panel.view = host
        menu.addItem(panel)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Refresh", action: #selector(refresh), keyEquivalent: "r").target = self
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        refresh()
        Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in self.refresh() }
    }

    @objc func refresh() {
        refreshClaude()
        DispatchQueue.global().async {
            let k = parseKiro(run(kiroCLI, ["chat", "--no-interactive", "--v2", "--trust-tools=", "/usage"]))
            DispatchQueue.main.async { self.kiro = k; self.render() }
        }
        render()
    }

    func refreshClaude() {
        DispatchQueue.global().async {
            let c = fetchClaude()
            DispatchQueue.main.async {
                self.claude = keepOnRateLimit(old: self.claude, new: c, since: self.updated)
                if c.retryAfter == nil { self.updated = Date() }
                // retry sooner than the 5-min timer if the server allows it (never under 60 s)
                if let ra = c.retryAfter, ra < 300 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + max(ra, 60)) { self.refreshClaude() }
                }
                self.render()
            }
        }
    }

    func render() {
        item.button?.title = " C \(claude.label) · K \(kiro.label)"
        // read by the MTMR Touch Bar widget, so it doesn't fetch usage a second time
        let dir = NSHomeDirectory() + "/Library/Application Support/UsageBar"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? "C \(claude.label) · K \(kiro.label)".write(toFile: dir + "/touchbar.txt", atomically: true, encoding: .utf8)
        host.rootView = Panel(claude: claude, kiro: kiro, updated: updated)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
    }
}

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--icon"), i + 1 < args.count { writeAppIcon(args[i + 1]); exit(0) }
if let i = args.firstIndex(of: "--preview"), i + 1 < args.count { // renders the panel with live data to a PNG
    let k = parseKiro(run(kiroCLI, ["chat", "--no-interactive", "--v2", "--trust-tools=", "/usage"]))
    let c = fetchClaude()
    Task { @MainActor in
        let r = ImageRenderer(content: Panel(claude: c, kiro: k, updated: Date()).background(Color.white))
        r.scale = 2
        let rep = NSBitmapImageRep(cgImage: r.cgImage!)
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[i + 1]))
        exit(0)
    }
    RunLoop.main.run()
}
if args.contains("--selftest") {
    let c = parseClaude(Data(#"{"five_hour":{"utilization":4.0,"resets_at":"2026-12-06T15:39:59.747097+00:00"},"seven_day":{"utilization":29.0,"resets_at":"2026-12-08T10:59:59.7+00:00"}}"#.utf8))
    precondition(c.label == "4%" && c.meters.count == 2 && c.meters[1].pct == 29 && c.meters[1].note.hasPrefix("Resets "), "\(c)")
    precondition(parseClaude(Data(#"{"type":"error"}"#.utf8)).error != nil)
    let limited = Usage(label: "?", error: "429", retryAfter: 300)
    let kept = keepOnRateLimit(old: c, new: limited, since: Date())
    precondition(kept.label == "4%*" && kept.meters.count == 2 && kept.error == nil && kept.stale != nil, "\(kept)")
    precondition(keepOnRateLimit(old: kept, new: limited, since: Date()).label == "4%*") // no "4%**"
    precondition(keepOnRateLimit(old: Usage(), new: limited, since: Date()).error == "429") // nothing to keep
    precondition(keepOnRateLimit(old: kept, new: c, since: Date()).label == "4%") // fresh data wins
    let k = parseKiro("\u{1B}[1mEstimated Usage | resets on 2027-01-01 | KIRO PRO+\u{1B}[0m\nCredits (12.50 of 2000 covered in plan), 0.6%\nOverages: Disabled")
    precondition(k.label == "1%" && k.plan == "KIRO PRO+" && k.meters[0].pct == 0.6
                 && k.meters[0].note == "12.50 of 2000 credits · Resets 2027-01-01", "\(k)")
    let bad = parseKiro("error: not logged in")
    precondition(bad.label == "?" && bad.error == "error: not logged in")
    print("selftest ok"); exit(0)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory) // menu bar only, no Dock icon
app.run()

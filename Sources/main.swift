import Cocoa
import ServiceManagement
import WebKit

// MARK: - claude.ai bridge
//
// The Claude apps read plan limits from claude.ai's
// /api/organizations/{org}/usage endpoint, which needs a signed-in claude.ai
// session. We keep that session in a web view (you sign in once, by hand),
// park it on a tiny same-origin JSON page, and fetch the endpoint from there.

/// Without a Safari version token Google treats WKWebView as an embedded
/// browser and refuses "Continue with Google".
let safariToken = "Version/18.6 Safari/605.1.15"

let loginURL = URL(string: "https://claude.ai/login")!
/// Same origin as the API but no app code, so the parked web view costs a few
/// MB instead of the whole claude.ai app.
let parkURL = URL(string: "https://claude.ai/api/organizations")!
let usagePageURL = URL(string: "https://claude.ai/settings/usage")!

/// Runs in a claude.ai page. Returns a JSON string:
/// {"state":"ok","percent":54,"resetsAt":<epoch ms or null>}, {"state":"signin"}
/// or {"state":"error","detail":"…"}.
let usageScript = """
const get = async path => {
    const r = await fetch(path, { credentials: "include", headers: { accept: "application/json" } });
    let body = null;
    try { body = await r.json(); } catch (e) {}
    return { status: r.status, body };
};
const out = o => JSON.stringify(o);

let orgs;
try { orgs = await get("/api/organizations"); }
catch (e) { return out({ state: "error", detail: "offline" }); }
// 401, or a JSON 403 ("account_session_invalid"), means signed out. An HTML
// 403 is Cloudflare, not the session.
if (orgs.status === 401 || (orgs.status === 403 && orgs.body)) return out({ state: "signin" });
if (orgs.status !== 200 || !Array.isArray(orgs.body)) return out({ state: "error", detail: "HTTP " + orgs.status });

// Prefer the org the claude.ai UI last used, then any org that can chat.
const last = (document.cookie.match(/(?:^|; )lastActiveOrg=([^;]+)/) || [])[1];
const list = orgs.body
    .filter(o => !o.capabilities || o.capabilities.includes("chat"))
    .sort((a, b) => (b.uuid === last) - (a.uuid === last));
for (const org of list) {
    const u = await get(`/api/organizations/${org.uuid}/usage`);
    if (u.status !== 200 || !u.body || !("five_hour" in u.body)) continue;
    const w = u.body.five_hour || {};
    const at = w.resets_at ? Date.parse(String(w.resets_at).replace(/(\\.\\d{3})\\d+/, "$1")) : NaN;
    return out({ state: "ok", percent: Number(w.utilization) || 0, resetsAt: isNaN(at) ? null : at });
}
return out({ state: "error", detail: "no usage data" });
"""

enum PollResult {
    case ok(percent: Double, resetsAt: Date?)
    case signedOut
    case error(String)

    init(json: String?) {
        guard let data = json?.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            self = .error("unreadable reply"); return
        }
        switch obj["state"] as? String {
        case "ok":
            let percent = (obj["percent"] as? NSNumber)?.doubleValue ?? 0
            let resetsAt = (obj["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
            self = .ok(percent: percent, resetsAt: resetsAt)
        case "signin":
            self = .signedOut
        default:
            self = .error(obj["detail"] as? String ?? "unknown error")
        }
    }
}

struct Reading {
    var percent: Double
    var resetsAt: Date?
    var checkedAt: Date

    /// After the window resets the old number is meaningless; show an empty
    /// bar until the next poll lands.
    var current: Double {
        if let resetsAt, resetsAt <= Date() { return 0 }
        return percent
    }
}

func countdown(to date: Date) -> String {
    let minutes = Int((date.timeIntervalSinceNow / 60).rounded(.up))
    if minutes < 1 { return "<1m" }
    if minutes < 60 { return "\(minutes)m" }
    return "\(minutes / 60)h \(minutes % 60)m"
}

func ago(_ date: Date) -> String {
    let seconds = Int(-date.timeIntervalSinceNow)
    if seconds < 60 { return "just now" }
    if seconds < 3600 { return "\(seconds / 60) min ago" }
    return "\(seconds / 3600) h ago"
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate,
                         WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private var webView: WKWebView!
    private var window: NSWindow!
    private var popups: [NSWindow] = []
    private let usageView = UsageView()

    private var reading: Reading?
    private var signedOut = false
    private var lastError: String?

    private var isPolling = false
    private var signingIn = false
    private var offeredSignIn = false
    private var pollTimer: Timer?
    private var signInTimer: Timer?
    private var resetTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--enable-login") {
            do {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
                print("[login] status: \(SMAppService.mainApp.status == .enabled ? "enabled" : "\(SMAppService.mainApp.status.rawValue)")")
            } catch {
                print("[login] register failed: \(error.localizedDescription)")
            }
            NSApp.terminate(nil)
            return
        }
        if let dir = ProcessInfo.processInfo.environment["USAGEBAR_RENDER"] {
            renderPreview(to: dir)
            NSApp.terminate(nil)
            return
        }

        enableLoginOnFirstRun()
        installEditMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.imagePosition = .imageLeft
            button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()   // keeps the claude.ai sign-in across launches
        config.applicationNameForUserAgent = safariToken
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 720), configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self

        window = NSWindow(contentRect: webView.frame,
                          styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = "UsageBar · Sign in to Claude"
        window.contentView = webView
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()

        webView.load(URLRequest(url: parkURL))

        pollTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.poll() }
        pollTimer?.tolerance = 10
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(systemDidWake),
                                                          name: NSWorkspace.didWakeNotification, object: nil)

        if ProcessInfo.processInfo.environment["USAGEBAR_DEBUG"] == "1" { startDebugConsole() }
    }

    /// Opening at login is the point of a menu bar meter, so turn it on the
    /// first time. After that the menu checkbox is the user's call.
    private func enableLoginOnFirstRun() {
        let key = "loginItemConfigured"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        if SMAppService.mainApp.status != .enabled { try? SMAppService.mainApp.register() }
        UserDefaults.standard.set(true, forKey: key)
    }

    /// An accessory app has no menu bar of its own, so without this Cmd-V
    /// (pasting the sign-in code) does nothing in the sign-in page.
    private func installEditMenu() {
        let main = NSMenu()
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        NSApp.mainMenu = main
    }

    @objc private func systemDidWake() {
        guard !signingIn else { return }
        webView.load(URLRequest(url: parkURL))   // didFinish polls
    }

    // MARK: Polling

    private func poll() {
        guard !signingIn, !isPolling else { return }
        guard webView.url?.host == "claude.ai", !webView.isLoading else {
            if !webView.isLoading { webView.load(URLRequest(url: parkURL)) }
            return
        }
        isPolling = true
        fetchUsage { [weak self] result in
            self?.isPolling = false
            self?.apply(result)
        }
    }

    private func fetchUsage(_ done: @escaping (PollResult) -> Void) {
        webView.callAsyncJavaScript(usageScript, arguments: [:], in: nil, in: .page) { result in
            switch result {
            case .success(let value): done(PollResult(json: value as? String))
            case .failure(let error): done(.error(error.localizedDescription))
            }
        }
    }

    private func apply(_ result: PollResult) {
        switch result {
        case .ok(let percent, let resetsAt):
            reading = Reading(percent: percent, resetsAt: resetsAt, checkedAt: Date())
            signedOut = false
            lastError = nil
            scheduleResetPoll(resetsAt)
        case .signedOut:
            reading = nil
            signedOut = true
            lastError = nil
            // Ask once per launch; after that it waits in the menu.
            if !signingIn && !offeredSignIn {
                offeredSignIn = true
                startSignIn()
            }
        case .error(let detail):
            lastError = detail
        }
        updateIcon()
    }

    /// Poll right after the window rolls over so the bar empties on time.
    private func scheduleResetPoll(_ date: Date?) {
        resetTimer?.invalidate()
        guard let date, date > Date() else { return }
        resetTimer = Timer.scheduledTimer(withTimeInterval: date.timeIntervalSinceNow + 5, repeats: false) { [weak self] _ in
            self?.updateIcon()
            self?.poll()
        }
    }

    // MARK: Menu bar

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        let stale = lastError != nil
        if let reading {
            let percent = reading.current
            button.image = BarIcon.image(fraction: percent / 100)
            button.title = "\(Int(percent.rounded()))%"
            var tip = "Claude 5-hour limit: \(Int(percent.rounded()))% used"
            if let at = reading.resetsAt, at > Date() { tip += " · resets in \(countdown(to: at))" }
            if stale { tip += "\nCouldn't update (\(lastError!)), last checked \(ago(reading.checkedAt))" }
            button.toolTip = tip
        } else {
            button.image = BarIcon.image(fraction: nil)
            button.title = signedOut ? "?" : "…"
            button.toolTip = signedOut ? "Sign in to Claude to see your 5-hour limit"
                                       : (stale ? "Couldn't reach claude.ai (\(lastError!))" : "Checking your 5-hour limit…")
        }
        button.appearsDisabled = stale
        updateUsageView()
    }

    private func updateUsageView() {
        if let reading {
            let percent = reading.current
            usageView.fraction = percent / 100
            usageView.value = "\(Int(percent.rounded()))% used"
            if let at = reading.resetsAt, at > Date() {
                let clock = DateFormatter.localizedString(from: at, dateStyle: .none, timeStyle: .short)
                usageView.detail = "Resets in \(countdown(to: at)) · at \(clock)"
            } else {
                usageView.detail = "No messages in this window yet"
            }
            usageView.footnote = lastError.map { "Couldn't update (\($0)) · checked \(ago(reading.checkedAt))" }
                ?? "Updated \(ago(reading.checkedAt))"
        } else {
            usageView.fraction = nil
            usageView.value = signedOut ? "Signed out" : "—"
            usageView.detail = signedOut ? "Sign in below to see your usage" : "Checking claude.ai…"
            usageView.footnote = lastError.map { "Couldn't reach claude.ai (\($0))" } ?? ""
        }
        usageView.update()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let usageItem = NSMenuItem()
        usageItem.view = usageView
        menu.addItem(usageItem)
        updateUsageView()
        menu.addItem(.separator())

        menu.addItem(item("Refresh Now", #selector(refreshNow), key: "r"))
        menu.addItem(item("Open Usage on claude.ai", #selector(openUsagePage)))
        menu.addItem(.separator())

        if signedOut || reading == nil {
            menu.addItem(item("Sign in to Claude…", #selector(startSignIn)))
        } else {
            menu.addItem(item("Sign Out", #selector(signOut)))
        }
        let login = item("Open at Login", #selector(toggleLoginItem))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(item("Quit UsageBar", #selector(quit), key: "q"))
    }

    func menuWillOpen(_ menu: NSMenu) { poll() }   // the view updates in place when it lands

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func refreshNow() {
        if signingIn { return }
        webView.load(URLRequest(url: parkURL))   // also clears a stuck page; didFinish polls
    }

    @objc private func openUsagePage() { NSWorkspace.shared.open(usagePageURL) }

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSSound.beep()
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Sign in / out

    @objc private func startSignIn() {
        signingIn = true
        webView.load(URLRequest(url: loginURL))
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // claude.ai finishes sign-in with in-page navigation, which fires no
        // didFinish, so keep checking until the usage endpoint answers.
        signInTimer?.invalidate()
        signInTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.checkSignIn() }
    }

    private func checkSignIn() {
        guard signingIn, !isPolling, webView.url?.host == "claude.ai", !webView.isLoading else { return }
        isPolling = true
        fetchUsage { [weak self] result in
            guard let self else { return }
            self.isPolling = false
            guard self.signingIn, case .ok = result else { return }
            self.endSignIn()
            self.apply(result)
        }
    }

    private func endSignIn() {
        signingIn = false
        signInTimer?.invalidate()
        signInTimer = nil
        window.orderOut(nil)
        popups.forEach { $0.orderOut(nil) }
        popups.removeAll()
        webView.load(URLRequest(url: parkURL))
    }

    @objc private func signOut() {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.fetchDataRecords(ofTypes: types) { [weak self] records in
            let claude = records.filter { $0.displayName.contains("claude.ai") }
            store.removeData(ofTypes: types, for: claude) {
                guard let self else { return }
                self.reading = nil
                self.signedOut = true
                self.resetTimer?.invalidate()
                self.updateIcon()
                self.webView.load(URLRequest(url: parkURL))
            }
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === window {
            sender.orderOut(nil)   // the web view is our claude.ai connection; keep it
            if signingIn { endSignIn() }
            return false
        }
        popups.removeAll { $0 === sender }
        return true
    }

    // "Continue with Google" opens a popup window.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let popup = WKWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 640), configuration: configuration)
        popup.uiDelegate = self
        let popupWindow = NSWindow(contentRect: popup.frame, styleMask: [.titled, .closable, .resizable],
                                   backing: .buffered, defer: false)
        popupWindow.title = "Sign in"
        popupWindow.contentView = popup
        popupWindow.isReleasedWhenClosed = false
        popupWindow.delegate = self
        popupWindow.center()
        popupWindow.makeKeyAndOrderFront(nil)
        popups.append(popupWindow)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let popupWindow = popups.first(where: { $0.contentView === webView }) else { return }
        popupWindow.orderOut(nil)
        popups.removeAll { $0 === popupWindow }
    }

    // MARK: Page loads

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if signingIn { checkSignIn() } else { poll() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        // A load replaced by a newer one reports "cancelled"; that's not a failure.
        guard !signingIn, (error as NSError).code != NSURLErrorCancelled else { return }
        lastError = "offline"
        updateIcon()
    }

    /// The app runs for days; if WebKit's page process dies, start a fresh one.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.load(URLRequest(url: signingIn ? loginURL : parkURL))
    }

    // MARK: Debug console
    //
    // USAGEBAR_DEBUG=1 reads lines from stdin: "!poll" fetches and prints the
    // reading, "!icon" prints the menu bar title and tooltip, anything else
    // runs as a JavaScript function body in the parked claude.ai page.

    private func startDebugConsole() {
        Thread.detachNewThread { [weak self] in
            while let line = readLine() {
                DispatchQueue.main.async { self?.debugCommand(line) }
            }
        }
    }

    private func debugCommand(_ line: String) {
        switch line {
        case "!poll":
            fetchUsage { [weak self] result in
                print("<< \(result)")
                self?.apply(result)
                fflush(stdout)
            }
        case "!icon":
            print("<< title: \(statusItem.button?.title ?? "") | tip: \(statusItem.button?.toolTip ?? "")")
            fflush(stdout)
        default:
            webView.callAsyncJavaScript(line, arguments: [:], in: nil, in: .page) { result in
                switch result {
                case .success(let value): print("<< \(value)")
                case .failure(let error): print("!! \(error)")
                }
                fflush(stdout)
            }
        }
    }

    // MARK: Preview
    //
    // USAGEBAR_RENDER=<dir> writes bar-preview.png: the icon at a few levels on
    // a dark and a light menu bar, the way the system tints a template image.

    private func renderPreview(to dir: String) {
        let levels: [(Double?, String)] = [(nil, "?"), (0, "0%"), (0.12, "12%"), (0.54, "54%"), (0.89, "89%"), (1, "100%")]
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
        let cell = NSSize(width: 92, height: 24)
        let size = NSSize(width: cell.width * CGFloat(levels.count), height: cell.height * 2)
        let scale: CGFloat = 4
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale),
                                         pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        for (row, dark) in [true, false].enumerated() {
            let ink = dark ? NSColor.white : NSColor.black
            let y = size.height - cell.height * CGFloat(row + 1)
            (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
            NSRect(x: 0, y: y, width: size.width, height: cell.height).fill()
            for (i, (fraction, label)) in levels.enumerated() {
                let icon = BarIcon.image(fraction: fraction)
                let tinted = NSImage(size: icon.size, flipped: false) { r in
                    icon.draw(in: r)
                    ink.set()
                    r.fill(using: .sourceAtop)
                    return true
                }
                let x = CGFloat(i) * cell.width + 8
                tinted.draw(in: NSRect(x: x, y: y + (cell.height - icon.size.height) / 2,
                                       width: icon.size.width, height: icon.size.height))
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
                let textSize = (label as NSString).size(withAttributes: attrs)
                (label as NSString).draw(at: NSPoint(x: x + icon.size.width + 4, y: y + (cell.height - textSize.height) / 2),
                                         withAttributes: attrs)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        let path = (dir as NSString).appendingPathComponent("bar-preview.png")
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        print("wrote \(path)")
    }
}

// MARK: - Entry point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

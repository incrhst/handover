// Handover for macOS: a window around app/web/index.html, plus the parts a web
// page can't do reliably on its own: real files on disk, a clock that keeps
// running, the daily task sheet, reminders as notifications, the jobs in Apple Reminders, nightly backups
// and opening at login.
//
// Data folder (default ~/Documents/Handover, or $HANDOVER_DATA):
//   handovers/<id>.handover   the content of each handover, as loaded
//   progress/<id>.<reader>.json  each person's ticks, notes and first-seen date
//   daily/<id>-<date>.md      the task sheet, written each morning
//   backups/<date>/           a copy of handovers/ and progress/, last 30 days
//   backups/conflicts/        extra copies a cloud folder kept, once merged in
//
// The folder can be shared (iCloud Drive, Google Drive, Dropbox) between the people
// working on a handover. Content saves only replace what the page last read; if the
// file changed meanwhile, the page merges the two (core.js mergeHandover). Progress
// is per person, so nobody's ticks are overwritten.

import AppKit
import CryptoKit
import EventKit
import JavaScriptCore
import ServiceManagement
import UniformTypeIdentifiers
import UserNotifications
import WebKit

let handoverType = UTType(exportedAs: "io.github.incrhst.handover", conformingTo: .json)
let idPattern = try! NSRegularExpression(pattern: "^[a-z0-9][a-z0-9-]{0,63}$")
func validID(_ s: String) -> Bool { idPattern.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }

final class Store {
    let defaults = UserDefaults.standard
    var root: URL {
        if let env = ProcessInfo.processInfo.environment["HANDOVER_DATA"], !env.isEmpty { return URL(fileURLWithPath: env, isDirectory: true) }
        if let p = defaults.string(forKey: "dataFolder") { return URL(fileURLWithPath: p, isDirectory: true) }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Handover", isDirectory: true)
    }
    func dir(_ name: String) -> URL {
        let u = root.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    var last: String? {
        get { defaults.string(forKey: "lastHandover") }
        set {
            defaults.set(newValue, forKey: "lastHandover")
            // When each handover was last open on this Mac, for the recent lists (this Mac only, not in the shared folder)
            if let id = newValue { var m = used; m[id] = Date().timeIntervalSince1970 * 1000; defaults.set(m, forKey: "handoverUsed") }
        }
    }
    var used: [String: Double] { defaults.dictionary(forKey: "handoverUsed") as? [String: Double] ?? [:] }
    /// Whose progress this Mac keeps: the account's short name, so two people sharing a folder keep their own ticks.
    var reader: String {
        if let r = defaults.string(forKey: "reader"), validID(r) { return r }
        let raw = NSUserName().lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let r = validID(raw) ? raw : "me"
        defaults.set(r, forKey: "reader")
        return r
    }
    func sourceURL(_ id: String) -> URL { dir("handovers").appendingPathComponent("\(id).handover") }
    func stateURL(_ id: String) -> URL { dir("progress").appendingPathComponent("\(id).\(reader).json") }
    /// Reads and writes go through NSFileCoordinator, so iCloud Drive never hands over a half-synced file.
    func read(_ url: URL) -> Data? {
        var out: Data?, err: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &err) { u in out = try? Data(contentsOf: u) }
        return out
    }
    func source(_ id: String) -> String? {
        guard validID(id), let d = read(sourceURL(id)) else { return nil }
        return String(decoding: d, as: UTF8.self)
    }
    func state(_ id: String) -> Any? {
        guard validID(id) else { return nil }
        let fm = FileManager.default, mine = stateURL(id), legacy = dir("progress").appendingPathComponent("\(id).json")
        // Progress saved before it was kept per person becomes this person's.
        if !fm.fileExists(atPath: mine.path) && fm.fileExists(atPath: legacy.path) { try? fm.moveItem(at: legacy, to: mine) }
        guard let d = read(mine) else { return nil }
        return try? JSONSerialization.jsonObject(with: d)
    }
    /// Write a handover. Given base (the text the page last read), it writes only if the file still holds
    /// base; otherwise it writes nothing and returns what the file holds now, for the page to merge.
    func writeSource(_ id: String, _ text: String, base: String? = nil) throws -> String? {
        guard validID(id) else { throw CocoaError(.fileWriteInvalidFileName) }
        var current: String?, failure: Error?, err: NSError?
        NSFileCoordinator().coordinate(writingItemAt: sourceURL(id), options: .forMerging, error: &err) { u in
            if let base = base, let d = try? Data(contentsOf: u) {
                let now = String(decoding: d, as: UTF8.self)
                if now != base { current = now; return }
            }
            do { try Data(text.utf8).write(to: u, options: .atomic) } catch { failure = error }
        }
        if let e = err ?? failure { throw e }
        return current
    }
    func writeState(_ id: String, _ state: Any) throws {
        guard validID(id) else { throw CocoaError(.fileWriteInvalidFileName) }
        let d = try JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys])
        try d.write(to: stateURL(id), options: .atomic)
    }
    /// How many people keep progress on this handover here: more than one means the folder is shared.
    func readers(_ id: String) -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir("progress").path)) ?? []).filter { n in
            n.hasPrefix(id + ".") && n.hasSuffix(".json") && !n.dropFirst(id.count + 1).dropLast(5).contains(".")
        }.count
    }

    // MARK: Copies a cloud folder kept side by side (it couldn't tell which of two saves should win)

    func versionToken(_ v: NSFileVersion) -> String { "icloud:\(v.modificationDate?.timeIntervalSince1970 ?? 0):\(v.localizedNameOfSavingComputer ?? "")" }
    /// iCloud's conflict versions, and files like "role (David's conflicted copy).handover" or "role 2.handover"
    /// whose content is the same handover. Each comes with a token for resolveConflicts.
    func conflictCopies(_ id: String, withText: Bool = true) -> [(token: String, text: String)] {
        guard validID(id) else { return [] }
        var out: [(token: String, text: String)] = []
        for v in NSFileVersion.unresolvedConflictVersionsOfItem(at: sourceURL(id)) ?? [] {
            let text = withText ? (try? Data(contentsOf: v.url)).map { String(decoding: $0, as: UTF8.self) } : ""
            if let t = text { out.append((versionToken(v), t)) }
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir("handovers"), includingPropertiesForKeys: nil)) ?? []
        for f in files where f.pathExtension == "handover" {
            let stem = f.deletingPathExtension().lastPathComponent
            guard stem != id, stem.hasPrefix(id), !validID(stem), let d = read(f),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], o["id"] as? String == id else { continue }
            out.append(("file:" + f.lastPathComponent, withText ? String(decoding: d, as: UTF8.self) : ""))
        }
        return out
    }
    /// After the page merged them in: mark iCloud's versions resolved, and move extra files to backups/conflicts.
    func resolveConflicts(_ id: String, _ tokens: [String]) {
        guard validID(id) else { return }
        let url = sourceURL(id), want = Set(tokens)
        var err: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forMerging, error: &err) { u in
            let open = NSFileVersion.unresolvedConflictVersionsOfItem(at: u) ?? []
            for v in open where want.contains(versionToken(v)) { v.isResolved = true }
            if !open.isEmpty && open.allSatisfy({ $0.isResolved }) { try? NSFileVersion.removeOtherVersionsOfItem(at: u) }
        }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd-HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
        let into = dir("backups").appendingPathComponent("conflicts", isDirectory: true)
        try? FileManager.default.createDirectory(at: into, withIntermediateDirectories: true)
        for t in tokens where t.hasPrefix("file:") {
            let name = String(t.dropFirst(5))
            guard !name.contains("/"), name.hasSuffix(".handover") else { continue }
            try? FileManager.default.moveItem(at: dir("handovers").appendingPathComponent(name), to: into.appendingPathComponent(f.string(from: Date()) + "-" + name))
        }
    }

    /// The handovers in the data folder, most recently open on this Mac first, then by title.
    /// "used" is milliseconds since 1970 as a string, or "" if never opened here.
    func library() -> [[String: String]] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir("handovers"), includingPropertiesForKeys: nil)) ?? []
        let when = used
        return files.filter { $0.pathExtension == "handover" }.compactMap { u -> [String: String]? in
            let id = u.deletingPathExtension().lastPathComponent
            guard validID(id), let d = try? Data(contentsOf: u), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
            return ["id": id, "title": (o["title"] as? String) ?? id, "used": when[id].map { String(Int64($0)) } ?? ""]
        }.sorted { a, b in
            let x = Double(a["used"]!) ?? 0, y = Double(b["used"]!) ?? 0
            return x != y ? x > y : a["title"]!.localizedCaseInsensitiveCompare(b["title"]!) == .orderedAscending
        }
    }
    /// Once a day: copy handovers/ and progress/ into backups/<date>/, keeping the newest 30.
    func backupIfNeeded() {
        let fm = FileManager.default
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        let day = dir("backups").appendingPathComponent(f.string(from: Date()), isDirectory: true)
        guard !fm.fileExists(atPath: day.path) else { return }
        let sources = ["handovers", "progress"].map { dir($0) }
        guard sources.contains(where: { !((try? fm.contentsOfDirectory(atPath: $0.path)) ?? []).isEmpty }) else { return }
        do {
            try fm.createDirectory(at: day, withIntermediateDirectories: true)
            for s in sources { try fm.copyItem(at: s, to: day.appendingPathComponent(s.lastPathComponent)) }
        } catch { NSLog("Handover backup failed: \(error)") }
        let all = ((try? fm.contentsOfDirectory(atPath: dir("backups").path)) ?? []).filter { $0.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil }.sorted()
        for old in all.dropLast(30) { try? fm.removeItem(at: dir("backups").appendingPathComponent(old)) }
    }
    /// The handovers in another data folder, by id.
    func ids(in folder: URL) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("handovers").path)) ?? []
        return Set(names.filter { $0.hasSuffix(".handover") }.map { String($0.dropLast(9)) }.filter(validID))
    }
    /// Which handover a file in handovers/, progress/ or daily/ belongs to, if it's one of these.
    static func owner(_ file: String, of ids: Set<String>) -> Bool {
        ids.contains { id in
            file == id + ".handover"
                || (file.hasPrefix(id + ".") && file.hasSuffix(".json"))  // progress: <id>.json or <id>.<reader>.json (ids have no dots)
                || file.range(of: "^" + NSRegularExpression.escapedPattern(for: id) + #"-\d{4}-\d{2}-\d{2}(-[a-z0-9-]+)?\.md$"#, options: .regularExpression) != nil  // daily sheet
        }
    }
    /// Use a new folder, copying across the chosen handovers (with their progress and morning sheets)
    /// unless the new folder already has them. Nothing else comes along: everyone who can open the new
    /// folder sees what's in it. The old folder is left as it was.
    func moveTo(_ newRoot: URL, bringing ids: Set<String>) {
        let fm = FileManager.default
        for name in ["handovers", "progress", "daily"] {
            let from = dir(name), to = newRoot.appendingPathComponent(name, isDirectory: true)
            try? fm.createDirectory(at: to, withIntermediateDirectories: true)
            for item in (try? fm.contentsOfDirectory(atPath: from.path)) ?? [] where Store.owner(item, of: ids) {
                let dest = to.appendingPathComponent(item)
                if !fm.fileExists(atPath: dest.path) { try? fm.copyItem(at: from.appendingPathComponent(item), to: dest) }
            }
        }
        defaults.set(newRoot.path, forKey: "dataFolder")
        if let id = last, !fm.fileExists(atPath: sourceURL(id).path) { last = nil }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandlerWithReply, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate, NSMenuDelegate {
    let store = Store()
    let updater = Updater()
    let reminders = Reminders()
    let todo = TodoSync()
    let background = BackgroundAgent()
    let claude = ClaudeExtension()
    var window: NSWindow!
    var web: WKWebView!
    var ready = false
    var pendingOpens: [URL] = []
    var timer: Timer?
    var syncTimer: Timer?
    var seen: [String: Date] = [:]
    var offered: Set<String> = []
    var polls = 0
    var titleObs: NSKeyValueObservation?
    /// The file the page saved last: the only one it can then offer to the share menu.
    var lastSaved: URL?

    var webDir: URL { Bundle.main.resourceURL!.appendingPathComponent("web", isDirectory: true) }

    // Set before launch finishes, so a click on a reminder that opened the app isn't missed.
    func applicationWillFinishLaunching(_ n: Notification) { reminders.host = self; reminders.setUp(); todo.host = self; todo.setUp() }

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMenu()
        let config = WKWebViewConfiguration()
        config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "handover")
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.setValue(false, forKey: "drawsBackground")

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 860), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Handover"
        window.minSize = NSSize(width: 420, height: 480)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = web
        window.center()
        window.setFrameAutosaveName("HandoverMain")
        window.tabbingMode = .disallowed
        titleObs = web.observe(\.title, options: [.new]) { [weak self] w, _ in self?.window.title = (w.title?.isEmpty == false) ? w.title! : "Handover" }

        web.loadFileURL(webDir.appendingPathComponent("index.html"), allowingReadAccessTo: webDir)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        store.backupIfNeeded()
        _ = background.apply()
        updater.host = self
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.updater.reportLastUpdate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.updater.checkIfDue() }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.tick() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.tick() }
        syncTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.pollShared() }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.pollShared(scan: true) }
    }

    /// Every few seconds: did the open handover change on disk (saved on another Mac, in a shared folder)?
    /// The page fetches the new copy and ignores it if it's what it last saved. Every 30 seconds, also
    /// look for extra copies a cloud folder kept side by side.
    func pollShared(scan: Bool = false) {
        guard ready, let id = store.last, validID(id) else { return }
        let url = store.sourceURL(id)
        if let m = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, m != seen[id] {
            seen[id] = m
            callJS("handoverChanged", [id])
        }
        polls += 1
        guard scan || polls % 10 == 0 else { return }
        let fresh = Set(store.conflictCopies(id, withText: false).map { $0.token }).subtracting(offered)
        if !fresh.isEmpty { offered.formUnion(fresh); callJS("handoverConflicts", [id]) }
    }

    func tick() {
        store.backupIfNeeded()
        updater.checkIfDue()
        if ready { web.evaluateJavaScript("window.handoverTick && window.handoverTick()", completionHandler: nil) }
    }

    // Keep running with the window closed, so the daily sheet still gets written.
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool { showWindow(); return true }
    @objc func showWindow() { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }

    // Files opened from Finder, the Dock or "Open With"
    func application(_ application: NSApplication, open urls: [URL]) {
        if ready { urls.forEach(importFile) } else { pendingOpens += urls }
        if window != nil { showWindow() }
    }
    func importFile(_ url: URL) {
        guard let data = try? Data(contentsOf: url) else { alert("Couldn't read \(url.lastPathComponent)."); return }
        let text = String(decoding: data, as: UTF8.self)
        callJS("handoverImport", [text, url.lastPathComponent])
    }
    func callJS(_ fn: String, _ args: [Any]) {
        guard let json = try? JSONSerialization.data(withJSONObject: args), let list = String(data: json, encoding: .utf8) else { return }
        web.evaluateJavaScript("window.\(fn).apply(null, \(list))", completionHandler: nil)
    }
    func command(_ name: String) { showWindow(); callJS("handoverCommand", [name]) }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        ready = true
        pendingOpens.forEach(importFile); pendingOpens = []
        reminders.flush()
    }
    // Links: anything outside the app opens in the user's browser.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if url.isFileURL || url.scheme == "about" { decisionHandler(.allow); return }
        if ["http", "https", "mailto"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
        decisionHandler(.cancel)
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, ["http", "https", "mailto"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
        return nil
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        let a = NSAlert(); a.messageText = message; a.addButton(withTitle: "OK"); a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn) }
    }
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        let a = NSAlert(); a.messageText = message
        a.beginSheetModal(for: window) { _ in completionHandler() }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { ready = false; webView.reload() }

    func alert(_ text: String) { let a = NSAlert(); a.messageText = text; a.beginSheetModal(for: window, completionHandler: nil) }

    /// Before switching folders: which handovers to copy into the new one. Everyone who can open a shared
    /// folder sees every handover in it, so nothing is copied without a tick. If the new folder already
    /// has handovers (it's probably someone else's), none start ticked. nil: cancelled.
    func chooseHandoversToBring(to folder: URL, done: @escaping (Set<String>?) -> Void) {
        let there = store.ids(in: folder)
        let offer = store.library().filter { !there.contains($0["id"]!) }
        if offer.isEmpty { done([]); return }
        let boxes = offer.map { h -> NSButton in
            let b = NSButton(checkboxWithTitle: h["title"]!, target: nil, action: nil)
            b.identifier = NSUserInterfaceItemIdentifier(h["id"]!)
            b.state = there.isEmpty ? .on : .off
            b.lineBreakMode = .byTruncatingTail
            return b
        }
        let stack = NSStackView(views: boxes)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 2, bottom: 4, right: 2)
        let width: CGFloat = 340
        boxes.forEach { $0.widthAnchor.constraint(lessThanOrEqualToConstant: width - 8).isActive = true }
        stack.frame.size = NSSize(width: width, height: stack.fittingSize.height)
        let a = NSAlert()
        a.messageText = "Which handovers should come with you?"
        a.informativeText = (there.isEmpty ? "" : "“\(folder.lastPathComponent)” already has handovers in it, perhaps shared by someone else. ")
            + "Anyone who can open “\(folder.lastPathComponent)” will see every handover in it, so tick only the ones they may see. The rest stay in your current folder, which Handover stops using."
        if stack.frame.height > 240 {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width + 16, height: 240))
            scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder; scroll.documentView = stack
            a.accessoryView = scroll
        } else {
            a.accessoryView = stack
        }
        a.addButton(withTitle: "Use This Folder")
        a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window) { r in
            guard r == .alertFirstButtonReturn else { done(nil); return }
            done(Set(boxes.filter { $0.state == .on }.compactMap { $0.identifier?.rawValue }))
        }
    }

    // MARK: Bridge. The page calls window.webkit.messageHandlers.handover.postMessage({action, payload}).

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any], let action = body["action"] as? String else { replyHandler(nil, "bad message"); return }
        let payload = (body["payload"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8), options: [.fragmentsAllowed]) } as? [String: Any] ?? [:]
        func reply(_ obj: Any?) {
            guard let obj = obj, let d = try? JSONSerialization.data(withJSONObject: obj, options: [.fragmentsAllowed]) else { replyHandler(nil, nil); return }
            replyHandler(String(data: d, encoding: .utf8), nil)
        }
        func str(_ k: String) -> String { (payload[k] as? String) ?? "" }

        switch action {
        case "init":
            var r: [String: Any] = ["library": store.library(), "dataFolder": store.root.path, "loginItem": SMAppService.mainApp.status == .enabled, "version": updater.current, "autoUpdate": updater.auto, "reminders": reminders.prefs, "background": background.enabled, "todoSync": todo.enabled]
            if let id = store.last, let src = store.source(id) { r["source"] = src; r["state"] = store.state(id) ?? NSNull() }
            reply(r)
        case "adopt":
            // With base, a save that would overwrite someone else's change comes back as {current} instead.
            let id = str("id"), base = payload["force"] as? Bool == true ? nil : payload["base"] as? String
            do {
                if let current = try store.writeSource(id, str("text"), base: base) { reply(["current": current]); return }
                store.last = id; reply(["state": store.state(id) ?? NSNull()])
            }
            catch { alert("Couldn't save the handover: \(error.localizedDescription)"); reply(nil) }
        case "current":
            reply(["text": (store.source(str("id")) as Any?) ?? NSNull()])
        case "conflictCopies":
            reply(["copies": store.conflictCopies(str("id")).map { ["token": $0.token, "text": $0.text] }])
        case "conflictsDone":
            store.resolveConflicts(str("id"), payload["tokens"] as? [String] ?? []); reply(["ok": true])
        case "saveState":
            if let st = payload["state"] { do { try store.writeState(str("id"), st) } catch { NSLog("Handover: couldn't save progress: \(error)") } }
            reply(["ok": true])
        case "switchTo":
            let id = str("id")
            guard let src = store.source(id) else { reply(nil); return }
            store.last = id
            reply(["source": src, "state": store.state(id) ?? NSNull()])
        case "close":
            store.last = nil
            reply(["ok": true])
        case "open":
            let p = NSOpenPanel(); p.allowedContentTypes = [handoverType, .json]; p.allowsMultipleSelection = false
            p.beginSheetModal(for: window) { r in
                guard r == .OK, let u = p.url, let d = try? Data(contentsOf: u) else { reply(nil); return }
                reply(["text": String(decoding: d, as: UTF8.self), "name": u.lastPathComponent])
            }
        case "saveAs":
            let p = NSSavePanel(); p.nameFieldStringValue = str("filename"); p.title = str("title")
            let ext = (str("filename") as NSString).pathExtension.lowercased()
            p.allowedContentTypes = [ext.isEmpty || ext == "handover" ? handoverType : (UTType(filenameExtension: ext) ?? .data)]; p.isExtensionHidden = false
            p.beginSheetModal(for: window) { r in
                guard r == .OK, let u = p.url else { reply(nil); return }
                let b64 = self.str(payload, "base64")
                let data = b64.isEmpty ? Data(self.str(payload, "content").utf8) : (Data(base64Encoded: b64) ?? Data())
                do { try data.write(to: u, options: .atomic); self.lastSaved = u; reply(["path": u.path]) }
                catch { self.alert("Couldn't save: \(error.localizedDescription)"); reply(nil) }
            }
        case "shareSaved":
            // The share menu (Mail, Messages, AirDrop) for the file just saved, with the note on how to open it.
            guard let u = lastSaved, FileManager.default.fileExists(atPath: u.path) else { reply(nil); return }
            func num(_ k: String) -> CGFloat { CGFloat((payload[k] as? NSNumber)?.doubleValue ?? 0) }
            var r = NSRect(x: num("x"), y: num("y"), width: max(num("w"), 1), height: max(num("h"), 1))
            if !web.isFlipped { r.origin.y = web.bounds.height - r.maxY }
            let text = str("text")
            NSSharingServicePicker(items: text.isEmpty ? [u] : [text, u]).show(relativeTo: r, of: web, preferredEdge: .minY)
            reply(["ok": true])
        case "exportSheet":
            var name = (str("filename") as NSString).lastPathComponent
            // In a shared folder each person's morning sheet gets their own name.
            if payload["auto"] as? Bool == true, store.readers(str("id")) > 1 { name = (name as NSString).deletingPathExtension + "-" + store.reader + ".md" }
            let dest = store.dir("daily").appendingPathComponent(name)
            if payload["auto"] as? Bool == true {
                do { try Data(str("content").utf8).write(to: dest, options: .atomic); NSLog("Handover: wrote \(dest.path)"); reply(["path": dest.path]) }
                catch { NSLog("Handover: daily sheet failed: \(error)"); reply(nil) }
                return
            }
            let p = NSSavePanel(); p.nameFieldStringValue = name; p.directoryURL = store.dir("daily"); p.title = "Save today's task sheet"
            p.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]; p.isExtensionHidden = false
            p.beginSheetModal(for: window) { r in
                guard r == .OK, let u = p.url else { reply(nil); return }
                do { try Data(self.str(payload, "content").utf8).write(to: u, options: .atomic); NSWorkspace.shared.activateFileViewerSelecting([u]); reply(["path": u.path]) }
                catch { self.alert("Couldn't save: \(error.localizedDescription)"); reply(nil) }
            }
        case "copy":
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(str("text"), forType: .string); reply(["ok": true])
        case "print":
            let info = NSPrintInfo.shared; info.topMargin = 36; info.bottomMargin = 36; info.leftMargin = 36; info.rightMargin = 36
            info.horizontalPagination = .fit; info.verticalPagination = .automatic
            let op = web.printOperation(with: info)
            op.view?.frame = web.bounds
            op.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
            reply(["ok": true])
        case "sample":
            let name = str("name") == "ea-no-overlap.handover" ? "ea-no-overlap.handover" : "sample.handover"
            reply(["text": (try? String(contentsOf: webDir.appendingPathComponent(name), encoding: .utf8)) ?? ""])
        case "prompt":
            reply(["text": (try? String(contentsOf: webDir.appendingPathComponent("prompt.md"), encoding: .utf8)) ?? ""])
        case "reveal":
            NSWorkspace.shared.activateFileViewerSelecting([store.root]); reply(["ok": true])
        case "chooseFolder":
            let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
            p.prompt = "Use This Folder"; p.message = "Choose where Handover keeps its files. A folder in iCloud Drive or Google Drive is backed up automatically."
            p.beginSheetModal(for: window) { r in
                guard r == .OK, let u = p.url?.standardizedFileURL else { reply(nil); return }
                if u.path == self.store.root.standardizedFileURL.path { reply(["path": u.path]); return }
                // Let the folder panel close before the next sheet opens.
                DispatchQueue.main.async {
                    self.chooseHandoversToBring(to: u) { ids in
                        guard let ids = ids else { reply(nil); return }
                        self.store.moveTo(u, bringing: ids); reply(["path": u.path])
                    }
                }
            }
        case "setLogin":
            let on = payload["on"] as? Bool ?? false
            var msg: String? = nil
            do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
            catch { msg = "Couldn't change it: \(error.localizedDescription)" }
            if SMAppService.mainApp.status == .requiresApproval { msg = "Allow Handover in System Settings > General > Login Items."; SMAppService.openSystemSettingsLoginItems() }
            var r: [String: Any] = ["enabled": SMAppService.mainApp.status == .enabled]
            if let m = msg { r["message"] = m }
            reply(r)
        case "checkUpdates":
            updater.check(userInitiated: true); reply(["ok": true])
        case "setAutoUpdate":
            updater.auto = payload["on"] as? Bool ?? true; reply(["enabled": updater.auto])
        case "claude":
            reply(claude.status(version: updater.current))
        case "addToClaude":
            reply(["opened": claude.add()])
        case "hideClaudeTip":
            claude.hidden = str("key"); reply(["ok": true])
        case "reminders":
            // Everything to remind about from now on, worked out by the page (core.js reminders). It replaces what was scheduled.
            let items = payload["items"] as? [[String: Any]] ?? []
            let ticked = payload["ticked"] as? [String] ?? []
            let handover = str("handover"), day = str("day"), today = payload["today"] as? [String: Any]
            // Refresh what's shown only once the old schedule is cleared, so the clear-out can't take the refreshed summary with it.
            let badge = payload["badge"] as? Int ?? 0
            NSApp.dockTile.badgeLabel = badge > 0 ? String(badge) : nil
            reminders.schedule(handover: handover, items: items, ticked: ticked) { status in
                reply(["status": status])
                self.reminders.refreshShown(handover: handover, day: day, today: today, ticked: ticked)
            }
        case "setReminderPrefs":
            let hours = payload["hours"] as? [String: Any] ?? [:]
            reminders.prefs = ["morning": payload["morning"] as? Bool ?? true, "jobs": payload["jobs"] as? Bool ?? true,
                               "nag": ["gentle", "firm", "relentless"].contains(str("nag")) ? str("nag") : "firm",
                               "hours": ["from": hours["from"] as? String ?? "09:00", "to": hours["to"] as? String ?? "17:30",
                                         "days": (hours["days"] as? [String] ?? ["mon", "tue", "wed", "thu", "fri"]).filter { ["mon", "tue", "wed", "thu", "fri", "sat", "sun"].contains($0) }]]
            reply(["ok": true])
        case "setBackground":
            background.wanted = payload["on"] as? Bool ?? true
            let msg = background.apply()
            var r: [String: Any] = ["enabled": background.enabled]
            if let m = msg { r["message"] = m }
            reply(r)
        case "notificationSettings":
            reminders.openSettings(); reply(["ok": true])
        case "testReminder":
            reminders.test { reply(["status": $0]) }
        case "setTodoSync":
            todo.setEnabled(payload["on"] as? Bool ?? false) { status in reply(["enabled": self.todo.enabled, "status": status]) }
        case "todoRead":
            todo.read(handover: str("handover"), title: str("title")) { reply($0) }
        case "todoApply":
            todo.apply(handover: str("handover"), title: str("title"), timezone: str("timezone"), plan: payload) { reply(["ok": $0]) }
        case "remindersSettings":
            todo.openSettings(); reply(["ok": true])
        case "log":
            NSLog("Handover page: \(str("msg"))"); reply(nil)
        default:
            replyHandler(nil, "unknown action \(action)")
        }
    }
    func str(_ payload: [String: Any], _ k: String) -> String { (payload[k] as? String) ?? "" }

    // MARK: Menus

    func buildMenu() {
        let main = NSMenu()
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key); i.keyEquivalentModifierMask = mods; if let t = target { i.target = t }; return i
        }
        @discardableResult func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: ""); let m = NSMenu(title: title)
            items.forEach(m.addItem); top.submenu = m; main.addItem(top); return top
        }
        submenu("Handover", [
            item("About Handover", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp),
            item("Check for Updates…", #selector(checkForUpdates), target: self),
            .separator(),
            item("Settings…", #selector(openSettings), ",", target: self),
            .separator(),
            item("Show Data Folder", #selector(revealData), target: self),
            .separator(),
            item("Hide Handover", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit Handover", #selector(NSApplication.terminate(_:)), "q"),
        ])
        submenu("File", [
            item("Open Handover File…", #selector(openFileMenu), "o", target: self),
            recentMenuItem(),
            item("Open the Example", #selector(openSample), target: self),
            item("Close Handover", #selector(closeHandover), "w", [.command, .shift], target: self),
            .separator(),
            item("Export Today's Task Sheet…", #selector(exportToday), "e", target: self),
            item("Share Handover File…", #selector(shareFile), "s", [.command, .shift], target: self),
            item("Export With My Progress…", #selector(exportProgress), target: self),
            .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
            item("Print…", #selector(printPage), "p", target: self),
        ])
        submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            item("Find…", #selector(find), "f", target: self),
        ])
        submenu("View", [
            item("Show or Hide Sidebar", #selector(toggleSidebar), "s", [.command, .control], target: self),
            .separator(),
            item("Actual Size", #selector(zoomReset), "0", target: self),
            item("Zoom In", #selector(zoomIn), "+", target: self),
            item("Zoom Out", #selector(zoomOut), "-", target: self),
            .separator(),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])
        let win = submenu("Window", [
            item("Handover", #selector(showWindow), "1", target: self),
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
        ])
        NSApp.windowsMenu = win.submenu
        let help = submenu("Help", [
            item("Handover Website", #selector(openSite), target: self),
            item("The Handover Format", #selector(openSpec), target: self),
            item("Copy the AI Prompt", #selector(copyPrompt), target: self),
        ])
        NSApp.helpMenu = help.submenu
        NSApp.mainMenu = main
    }

    @objc func openFileMenu() {
        showWindow()
        let p = NSOpenPanel(); p.allowedContentTypes = [handoverType, .json]
        p.beginSheetModal(for: window) { r in if r == .OK, let u = p.url { self.importFile(u) } }
    }
    @objc func openSample() { showWindow(); importFile(webDir.appendingPathComponent("ea-no-overlap.handover")) }
    @objc func closeHandover() { command("close") }
    @objc func toggleSidebar() { command("toggleSidebar") }

    /// File › Open Recent: the handovers in the data folder, most recently open on this Mac first, built each time it opens.
    func recentMenuItem() -> NSMenuItem {
        let top = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        let m = NSMenu(title: "Open Recent"); m.delegate = self; top.submenu = m
        return top
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.title == "Open Recent" else { return }
        menu.removeAllItems()
        let lib = store.library()
        if lib.isEmpty { let none = NSMenuItem(title: "No Handovers Yet", action: nil, keyEquivalent: ""); none.isEnabled = false; menu.addItem(none); return }
        for h in lib.prefix(12) {
            let i = NSMenuItem(title: h["title"]!, action: #selector(openRecent(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = h["id"]!
            menu.addItem(i)
        }
    }
    @objc func openRecent(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        showWindow(); callJS("handoverSwitch", [id])
    }
    @objc func exportToday() { command("exportToday") }
    @objc func shareFile() { command("shareFile") }
    @objc func exportProgress() { command("exportProgress") }
    @objc func printPage() { command("print") }
    @objc func find() { command("find") }
    @objc func openSettings() { command("settings") }
    @objc func checkForUpdates() { showWindow(); updater.check(userInitiated: true) }
    @objc func revealData() { NSWorkspace.shared.activateFileViewerSelecting([store.root]) }
    @objc func zoomReset() { web.pageZoom = 1 }
    @objc func zoomIn() { web.pageZoom = min(web.pageZoom + 0.1, 2) }
    @objc func zoomOut() { web.pageZoom = max(web.pageZoom - 0.1, 0.6) }
    @objc func openSite() { NSWorkspace.shared.open(URL(string: "https://incrhst.github.io/handover/")!) }
    @objc func openSpec() { NSWorkspace.shared.open(URL(string: "https://github.com/incrhst/handover/blob/main/spec/SPEC.md")!) }
    @objc func copyPrompt() {
        let text = (try? String(contentsOf: webDir.appendingPathComponent("prompt.md"), encoding: .utf8)) ?? ""
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: Reminders
// The page works out what to remind about and when; this posts them as notifications, at the right time
// even while the window is closed or the app isn't running. A job's reminder has Done, which ticks it off,
// and Remind Me in an Hour.

final class Reminders: NSObject, UNUserNotificationCenterDelegate {
    weak var host: AppDelegate?
    let center = UNUserNotificationCenter.current()
    let defaults = UserDefaults.standard
    let prefix = "handover.", snoozed = "snooze."
    /// Clicks that came in before the page was ready (a click can open the app)
    var queued: [[Any]] = []

    /// What to remind about and how hard to push: {morning, jobs, nag (gentle, firm, relentless), hours {from, to, days}}.
    /// Read by the page and by the background run (core.js reminders takes it as it is).
    var prefs: [String: Any] {
        get {
            var p: [String: Any] = ["morning": true, "jobs": true, "nag": "firm", "hours": ["from": "09:00", "to": "17:30", "days": ["mon", "tue", "wed", "thu", "fri"]]]
            (defaults.dictionary(forKey: "reminders") ?? [:]).forEach { p[$0.key] = $0.value }
            return p
        }
        set { defaults.set(newValue, forKey: "reminders") }
    }
    /// When the working day starts, for Remind Me Tomorrow
    var dayStarts: DateComponents {
        let t = ((prefs["hours"] as? [String: Any])?["from"] as? String ?? "09:00").split(separator: ":").compactMap { Int($0) }
        return DateComponents(hour: t.count == 2 ? t[0] : 9, minute: t.count == 2 ? t[1] : 0)
    }

    func setUp() {
        center.delegate = self
        let done = UNNotificationAction(identifier: "done", title: "Done", options: [])
        let later = UNNotificationAction(identifier: "later", title: "Remind Me in an Hour", options: [])
        let afternoon = UNNotificationAction(identifier: "afternoon", title: "Remind Me This Afternoon", options: [])
        let tomorrow = UNNotificationAction(identifier: "tomorrow", title: "Remind Me Tomorrow", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "job", actions: [done, later, afternoon, tomorrow], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: "nag", actions: [later, afternoon, tomorrow], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: "summary", actions: [], intentIdentifiers: [], options: []),
        ])
    }

    /// When a reminder put off for later comes back: in an hour, at 15:00 today (or in three hours once that's near), or
    /// when the working day starts tomorrow.
    func snoozeTrigger(_ action: String) -> UNNotificationTrigger {
        let cal = Calendar.current, now = Date()
        switch action {
        case "afternoon":
            if let three = cal.date(bySettingHour: 15, minute: 0, second: 0, of: now), three.timeIntervalSince(now) > 3600 {
                return UNCalendarNotificationTrigger(dateMatching: cal.dateComponents([.year, .month, .day, .hour, .minute], from: three), repeats: false)
            }
            return UNTimeIntervalNotificationTrigger(timeInterval: 3 * 3600, repeats: false)
        case "tomorrow":
            let start = dayStarts
            if let next = cal.date(byAdding: .day, value: 1, to: now), let at = cal.date(bySettingHour: start.hour ?? 9, minute: start.minute ?? 0, second: 0, of: next) {
                return UNCalendarNotificationTrigger(dateMatching: cal.dateComponents([.year, .month, .day, .hour, .minute], from: at), repeats: false)
            }
            return UNTimeIntervalNotificationTrigger(timeInterval: 16 * 3600, repeats: false)
        default:
            return UNTimeIntervalNotificationTrigger(timeInterval: 3600, repeats: false)
        }
    }

    static func statusName(_ s: UNAuthorizationStatus) -> String {
        switch s { case .notDetermined: return "notDetermined"; case .denied: return "denied"; default: return "authorized" }
    }

    /// A job's reminder put off with Remind Me in an Hour. One per job occurrence, so it can be dropped once the job is ticked.
    func snoozeID(_ handover: String, _ key: String) -> String { snoozed + handover + "." + key }

    /// Replace the scheduled reminders with these, and drop any put off for later whose job is now ticked.
    /// The first time there is something to schedule, macOS asks whether Handover may send notifications.
    /// Replies with "authorized", "denied" or "notDetermined".
    /// ask: false in the background run, which never asks for permission (the app does, the first time).
    func schedule(handover: String, items: [[String: Any]], ticked: [String], ask: Bool = true, done: @escaping (String) -> Void) {
        if validID(handover) && !ticked.isEmpty { center.removePendingNotificationRequests(withIdentifiers: ticked.map { snoozeID(handover, $0) }) }
        let iso = ISO8601DateFormatter()
        let now = Date()
        let requests: [UNNotificationRequest] = items.compactMap { it in
            guard let id = it["id"] as? String, let atText = it["at"] as? String, let at = iso.date(from: atText), at > now else { return nil }
            let c = UNMutableNotificationContent()
            c.title = it["title"] as? String ?? "Handover"
            c.subtitle = it["subtitle"] as? String ?? ""
            c.body = it["body"] as? String ?? ""
            c.sound = .default
            let kind = it["kind"] as? String ?? "summary", key = it["key"] as? String ?? ""
            // A job, or a nudge about one job, can be ticked from the notification; other nudges can be put off.
            c.categoryIdentifier = kind == "job" || (kind == "nag" && !key.isEmpty) ? "job" : kind == "nag" || kind == "neglect" ? "nag" : "summary"
            c.threadIdentifier = handover
            c.userInfo = ["handover": handover, "key": key, "kind": kind]
            // Overdue work is time-sensitive. It only gets through a Focus with the time-sensitive entitlement, which needs a
            // provisioning profile: a Developer ID build that claims it without one is killed at launch. Until then this is a hint macOS ignores.
            if it["urgent"] as? Bool == true { c.interruptionLevel = .timeSensitive }
            let when = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: at)
            return UNNotificationRequest(identifier: prefix + handover + "." + id, content: c, trigger: UNCalendarNotificationTrigger(dateMatching: when, repeats: false))
        }
        center.getNotificationSettings { settings in
            let go = { (status: UNAuthorizationStatus) in
                self.center.getPendingNotificationRequests { pending in
                    // Reminders put off for later stay, unless their job was ticked (above): the person asked for them.
                    let stale = pending.map { $0.identifier }.filter { $0.hasPrefix(self.prefix) }
                    self.center.removePendingNotificationRequests(withIdentifiers: stale)
                    if status != .denied { requests.forEach { r in self.center.add(r) { e in if let e = e { NSLog("Handover: couldn't schedule a reminder: \(e)") } } } }
                    DispatchQueue.main.async { done(Reminders.statusName(status)) }
                }
            }
            if settings.authorizationStatus == .notDetermined && !ask { DispatchQueue.main.async { done("notDetermined") }; return }
            if settings.authorizationStatus == .notDetermined && !requests.isEmpty {
                self.center.requestAuthorization(options: [.alert, .sound]) { ok, _ in go(ok ? .authorized : .denied) }
            } else { go(settings.authorizationStatus) }
        }
    }

    /// A reminder in a few seconds, to show how they look and try their buttons. It has a job's buttons but no job,
    /// so Done ticks nothing. Asks for permission the first time, like the real ones.
    func test(done: @escaping (String) -> Void) {
        let c = UNMutableNotificationContent()
        c.title = "Test reminder"
        c.subtitle = "Handover"
        c.body = "This is how reminders look. Try Remind Me in an Hour, This Afternoon or Tomorrow."
        c.sound = .default
        c.categoryIdentifier = "job"
        c.userInfo = ["handover": "", "key": "", "kind": "test"]
        let post = { (status: UNAuthorizationStatus) in
            if status != .denied && status != .notDetermined {
                self.center.add(UNNotificationRequest(identifier: "test." + UUID().uuidString, content: c, trigger: UNTimeIntervalNotificationTrigger(timeInterval: 3, repeats: false))) { e in
                    if let e = e { NSLog("Handover: couldn't send the test reminder: \(e)") }
                }
            }
            DispatchQueue.main.async { done(Reminders.statusName(status)) }
        }
        center.getNotificationSettings { s in
            if s.authorizationStatus == .notDetermined {
                self.center.requestAuthorization(options: [.alert, .sound]) { ok, _ in post(ok ? .authorized : .denied) }
            } else { post(s.authorizationStatus) }
        }
    }

    /// Bring what Notification Center already shows up to date: take out the reminders for jobs now ticked, and
    /// rewrite this morning's summary with what is left (quietly: no banner or sound), or take it out when nothing is.
    func refreshShown(handover: String, day: String, today: [String: Any]?, ticked: [String]) {
        guard validID(handover) else { return }
        center.getDeliveredNotifications { shown in
            let ids = Set(shown.map { $0.request.identifier })
            // A job ticked: its own reminder, any put off for later, and nudges about just that job
            let ticks = Set(ticked)
            let nudges = shown.filter { n in
                let info = n.request.content.userInfo
                return n.request.identifier.hasPrefix(self.prefix + handover + ".nag.") && ticks.contains(info["key"] as? String ?? "")
            }.map { $0.request.identifier }
            let gone = ticked.flatMap { [self.prefix + handover + ".job." + $0, self.snoozeID(handover, $0)] }.filter { ids.contains($0) } + nudges
            if !gone.isEmpty { self.center.removeDeliveredNotifications(withIdentifiers: gone) }
            let sid = self.prefix + handover + ".summary." + day
            guard !day.isEmpty, let old = shown.first(where: { $0.request.identifier == sid })?.request.content else { return }
            guard let today = today else { self.center.removeDeliveredNotifications(withIdentifiers: [sid]); return }
            let subtitle = today["subtitle"] as? String ?? "", body = today["body"] as? String ?? ""
            guard subtitle != old.subtitle || body != old.body else { return }
            let c = old.mutableCopy() as! UNMutableNotificationContent
            c.subtitle = subtitle; c.body = body; c.sound = nil
            c.interruptionLevel = .passive
            var info = c.userInfo; info["refresh"] = true; c.userInfo = info
            // The same identifier replaces the one shown, in place.
            self.center.add(UNNotificationRequest(identifier: sid, content: c, trigger: nil)) { e in if let e = e { NSLog("Handover: couldn't update the summary: \(e)") } }
        }
    }

    func openSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        let deep = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)")!
        if !NSWorkspace.shared.open(deep) { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.notifications")!) }
    }

    /// Show reminders even while Handover is the app in front.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        // A summary brought up to date only changes what Notification Center shows.
        done(notification.request.content.userInfo["refresh"] as? Bool == true ? [.list] : [.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        let content = response.notification.request.content, info = content.userInfo
        let handover = info["handover"] as? String ?? "", key = info["key"] as? String ?? ""
        DispatchQueue.main.async {
            switch response.actionIdentifier {
            case "done":
                self.send(["done", handover, key])
            case "later", "afternoon", "tomorrow":
                let again = content.mutableCopy() as! UNMutableNotificationContent
                let id = validID(handover) && !key.isEmpty ? self.snoozeID(handover, key) : self.snoozed + UUID().uuidString
                let r = UNNotificationRequest(identifier: id, content: again, trigger: self.snoozeTrigger(response.actionIdentifier))
                self.center.add(r, withCompletionHandler: nil)
            case UNNotificationDismissActionIdentifier: break
            default:
                self.host?.showWindow()
                self.send(["open", handover, key])
            }
            done()
        }
    }

    func send(_ args: [Any]) {
        guard let host = host, host.ready else { queued.append(args); return }
        host.callJS("handoverReminder", args)
    }
    func flush() { let q = queued; queued = []; q.forEach(send) }
}

// MARK: Reminding while Handover is quit
// A launch agent (Contents/Library/LaunchAgents) that macOS runs every 15 minutes and at login, even after Handover
// is quit. It starts this same program with --remind: no window and no Dock icon. That run reads the open handover and
// its progress from the data folder, works out the reminders with core.js (the same code the page runs, through
// JavaScriptCore), replaces the ones scheduled and exits. It does nothing while the app itself is running.

final class BackgroundAgent {
    static let flag = "--remind"
    let defaults = UserDefaults.standard
    var service: SMAppService { SMAppService.agent(plistName: (Bundle.main.bundleIdentifier ?? "com.incrementic.handover") + ".remind.plist") }
    /// On unless the person turned it off in Settings
    var wanted: Bool {
        get { defaults.object(forKey: "background") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "background") }
    }
    var enabled: Bool { service.status == .enabled }
    /// Register or unregister to match the setting. Returns a message for the person when something needs them.
    @discardableResult func apply() -> String? {
        let s = service
        do {
            if wanted && s.status != .enabled { try s.register() }
            if !wanted && s.status != .notRegistered && s.status != .notFound { try s.unregister() }
        } catch {
            NSLog("Handover: background reminders: \(error)")
            if wanted { return "Couldn't set up reminders while Handover is quit: \(error.localizedDescription)" }
        }
        if wanted && s.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems(); return "Allow Handover in System Settings › General › Login Items to keep reminding you while it's quit." }
        return nil
    }
}

final class BackgroundRun {
    let store = Store()
    let reminders = Reminders()

    func finish(_ why: String) { NSLog("Handover background: \(why)"); exit(0) }

    func start() {
        // Never hang about: launchd runs us again in 15 minutes.
        DispatchQueue.main.asyncAfter(deadline: .now() + 50) { self.finish("gave up waiting") }
        let me = ProcessInfo.processInfo.processIdentifier
        if let id = Bundle.main.bundleIdentifier, NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != me && $0.activationPolicy == .regular }) {
            finish("the app is running, it keeps the reminders up to date")
        }
        guard let id = store.last, let source = store.source(id) else { finish("no handover open"); return }
        guard let plan = Self.plan(source: source, state: store.state(id), prefs: reminders.prefs) else { finish("couldn't work out the reminders"); return }
        let items = plan["items"] as? [[String: Any]] ?? [], ticked = plan["ticked"] as? [String] ?? []
        reminders.schedule(handover: id, items: items, ticked: ticked, ask: false) { status in
            self.reminders.refreshShown(handover: id, day: plan["day"] as? String ?? "", today: plan["today"] as? [String: Any], ticked: ticked)
            // refreshShown works in the background: give it a moment before leaving.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.finish("\(items.count) reminders, notifications \(status)") }
        }
    }

    /// core.js notifyPlan, run in JavaScriptCore on the saved handover and progress.
    static func plan(source: String, state: Any?, prefs: [String: Any], now: Date = Date()) -> [String: Any]? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("web/core.js"), let core = try? String(contentsOf: url, encoding: .utf8),
              let ctx = JSContext() else { return nil }
        ctx.exceptionHandler = { _, e in NSLog("Handover background: core.js: \(e?.toString() ?? "?")") }
        ctx.evaluateScript(core)
        let run = """
        (function(src, st, prefs, now){
          var C = HandoverCore, h = JSON.parse(String(src).replace(/^\\uFEFF/, ""));
          if (C.validate(h).errors.length) return null;
          return JSON.stringify(C.notifyPlan(C.contentOnly(h), st || {}, now, prefs));
        })
        """
        let st: Any = state ?? NSNull()
        guard let fn = ctx.evaluateScript(run), let out = fn.call(withArguments: [source, st, prefs, now.timeIntervalSince1970 * 1000]),
              out.isString, let text = out.toString(), let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return nil }
        return obj
    }
}

// MARK: Apple Reminders
// With Settings › Keep my jobs in Apple Reminders on, the open handover's regular jobs are kept in a Reminders list
// named after it, so they can be ticked off on an iPhone too. The page works out what the list should hold and what to
// change (core.js todoList and todoPlan); this reads the list and makes the changes. A reminder's URL,
// handover://<handover id>/<job id>@<date>, says which job and date it is for (and its external identifier, in case a
// device drops the URL). When anything changes in Reminders, the page is told, so it can take ticks made there.
// Per handover, UserDefaults keeps the list's identifier and what the page last agreed with the list (seen, written).

final class TodoSync {
    weak var host: AppDelegate?
    let store = EKEventStore()
    let defaults = UserDefaults.standard
    var pending: DispatchWorkItem?

    var enabled: Bool {
        get { defaults.bool(forKey: "todoSync") }
        set { defaults.set(newValue, forKey: "todoSync") }
    }

    /// "authorized", "denied" or "notDetermined". Full access is rawValue 3 (authorized before macOS 14); write-only isn't enough to read ticks.
    static var status: String {
        switch EKEventStore.authorizationStatus(for: .reminder).rawValue { case 0: return "notDetermined"; case 3: return "authorized"; default: return "denied" }
    }

    func setUp() {
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in self?.changed() }
    }

    /// Something changed in Reminders (in the app, on another device, or our own save): once it settles, the page reads the list again.
    func changed() {
        guard enabled else { return }
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let host = self?.host, host.ready else { return }
            host.callJS("handoverTodoChanged", [])
        }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
    }

    /// Turning it on asks macOS for access to Reminders the first time. Replies with the status.
    func setEnabled(_ on: Bool, done: @escaping (String) -> Void) {
        guard on else { enabled = false; done(TodoSync.status); return }
        let finish = { (ok: Bool) in
            DispatchQueue.main.async {
                if ok { self.store.reset() }
                self.enabled = ok
                done(ok ? "authorized" : "denied")
            }
        }
        if TodoSync.status == "authorized" { finish(true); return }
        if #available(macOS 14.0, *) { store.requestFullAccessToReminders { ok, _ in finish(ok) } }
        else { store.requestAccess(to: .reminder) { ok, _ in finish(ok) } }
    }

    func openSettings() {
        let deep = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders")!
        if !NSWorkspace.shared.open(deep) { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security")!) }
    }

    func saved(_ name: String, _ handover: String) -> [String: Any] { defaults.dictionary(forKey: "todo." + name + "." + handover) ?? [:] }
    func save(_ name: String, _ handover: String, _ value: [String: Any]) { defaults.set(value, forKey: "todo." + name + "." + handover) }

    /// The handover's list, made in the default Reminders account the first time (or again if it was deleted).
    func list(_ handover: String, title: String) -> EKCalendar? {
        var lists = defaults.dictionary(forKey: "todo.lists") as? [String: String] ?? [:]
        if let id = lists[handover], let c = store.calendar(withIdentifier: id) { return c }
        guard let source = store.defaultCalendarForNewReminders()?.source ?? store.sources.first(where: { !$0.calendars(for: .reminder).isEmpty }) else { return nil }
        let c = EKCalendar(for: .reminder, eventStore: store)
        c.title = title.isEmpty ? "Handover" : title
        c.source = source
        do { try store.saveCalendar(c, commit: true) } catch { NSLog("Handover: couldn't make the Reminders list: \(error)"); return nil }
        lists[handover] = c.calendarIdentifier
        defaults.set(lists, forKey: "todo.lists")
        return c
    }

    func url(_ handover: String, _ key: String) -> URL? {
        var c = URLComponents(); c.scheme = "handover"; c.host = handover; c.path = "/" + key
        return c.url
    }
    func key(_ r: EKReminder, _ handover: String, _ byExternal: [String: Any]) -> String? {
        if let u = r.url, u.scheme == "handover", u.host == handover {
            let k = String(u.path.dropFirst()); if !k.isEmpty { return k }
        }
        return r.calendarItemExternalIdentifier.flatMap { byExternal[$0] as? String }
    }

    /// The list's reminders for this handover, as {id, key, done}: every open one, and those ticked in the last 60 days.
    func read(handover: String, title: String, done: @escaping ([String: Any]) -> Void) {
        guard enabled, validID(handover) else { done(["status": "off"]); return }
        guard TodoSync.status == "authorized" else { done(["status": TodoSync.status]); return }
        guard let cal = list(handover, title: title) else { done(["status": "noList"]); return }
        let open = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: [cal])
        let closed = store.predicateForCompletedReminders(withCompletionDateStarting: Date().addingTimeInterval(-60 * 86400), ending: nil, calendars: [cal])
        store.fetchReminders(matching: open) { a in
            self.store.fetchReminders(matching: closed) { b in
                DispatchQueue.main.async {
                    let ext = self.saved("keys", handover)
                    let have: [[String: Any]] = ((a ?? []) + (b ?? [])).compactMap { r in
                        guard let k = self.key(r, handover, ext) else { return nil }
                        return ["id": r.calendarItemIdentifier, "key": k, "done": r.isCompleted]
                    }
                    done(["status": "authorized", "reminders": have, "seen": self.saved("seen", handover), "written": self.saved("written", handover)])
                }
            }
        }
    }

    static func components(_ day: String, _ time: String, _ tz: TimeZone?) -> DateComponents? {
        let d = day.split(separator: "-").compactMap { Int($0) }
        guard d.count == 3 else { return nil }
        var c = DateComponents()
        c.calendar = Calendar(identifier: .gregorian); c.year = d[0]; c.month = d[1]; c.day = d[2]
        let t = time.split(separator: ":").compactMap { Int($0) }
        if t.count == 2 { c.hour = t[0]; c.minute = t[1]; c.timeZone = tz }
        return c
    }

    /// Make the changes the page worked out (core.js todoPlan), then keep what the page and the list now agree on.
    func apply(handover: String, title: String, timezone: String, plan: [String: Any], done: @escaping (Bool) -> Void) {
        guard enabled, validID(handover), TodoSync.status == "authorized", let cal = list(handover, title: title) else { done(false); return }
        let tz = TimeZone(identifier: timezone)
        var failed = false, made: [(EKReminder, String)] = []
        func find(_ id: Any?) -> EKReminder? { (id as? String).flatMap { store.calendarItem(withIdentifier: $0) as? EKReminder } }
        func fill(_ r: EKReminder, _ it: [String: Any]) {
            r.title = it["title"] as? String ?? ""
            r.notes = it["notes"] as? String
            r.dueDateComponents = TodoSync.components(it["due"] as? String ?? "", it["time"] as? String ?? "", tz)
            r.startDateComponents = TodoSync.components(it["starts"] as? String ?? "", "", tz)
        }
        func keep(_ r: EKReminder) { do { try store.save(r, commit: false) } catch { failed = true; NSLog("Handover: couldn't save a reminder: \(error)") } }
        for it in plan["create"] as? [[String: Any]] ?? [] {
            guard let key = it["key"] as? String else { continue }
            let r = EKReminder(eventStore: store)
            r.calendar = cal; r.url = url(handover, key); fill(r, it); keep(r)
            made.append((r, key))
        }
        for it in plan["update"] as? [[String: Any]] ?? [] { if let r = find(it["id"]) { fill(r, it); keep(r) } }
        for s in plan["set"] as? [[String: Any]] ?? [] { if let r = find(s["id"]) { r.isCompleted = s["done"] as? Bool ?? false; keep(r) } }
        for id in plan["remove"] as? [String] ?? [] {
            if let r = find(id) { do { try store.remove(r, commit: false) } catch { failed = true; NSLog("Handover: couldn't remove a reminder: \(error)") } }
        }
        do { try store.commit() } catch { failed = true; NSLog("Handover: couldn't save to Reminders: \(error)") }
        if failed { store.reset(); done(false); return }
        let seen = plan["seen"] as? [String: Any] ?? [:]
        var ext = saved("keys", handover).filter { seen[$0.value as? String ?? ""] != nil }
        for (r, key) in made { if let e = r.calendarItemExternalIdentifier { ext[e] = key } }
        save("keys", handover, ext)
        save("seen", handover, seen)
        save("written", handover, plan["written"] as? [String: Any] ?? [:])
        done(true)
    }
}

// MARK: Claude Desktop
// The app carries Handover.mcpb, the Claude Desktop extension built from the same release, so it can
// offer to add it (or bring it up to date) without a trip to the website.

final class ClaudeExtension {
    let defaults = UserDefaults.standard
    static let download = URL(string: "https://github.com/incrhst/handover/releases/latest/download/Handover.mcpb")!
    var app: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") }
    var bundled: URL? { Bundle.main.url(forResource: "Handover", withExtension: "mcpb") }
    /// Which tip the person dismissed: "add", or "update-<version>" so a later version can ask again.
    var hidden: String {
        get { defaults.string(forKey: "claudeTipHidden") ?? "" }
        set { defaults.set(newValue, forKey: "claudeTipHidden") }
    }
    /// The version Claude Desktop has installed, from the folder it unpacks the extension into.
    /// That folder is Claude's own layout, not a documented API: if it moves, the worst case is that the tip shows again.
    var installed: String? {
        let manifest = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/Claude Extensions/local.mcpb.incrementic.handover/manifest.json")
        guard let d = try? Data(contentsOf: manifest), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return o["version"] as? String ?? "0"
    }
    func status(version: String) -> [String: Any] {
        var r: [String: Any] = ["app": app != nil, "version": version, "hidden": hidden]
        if let v = installed { r["installed"] = v; r["outdated"] = v.compare(version, options: .numeric) == .orderedAscending }
        return r
    }
    /// Opens the bundled extension in Claude Desktop, which asks the person to install it.
    /// Without Claude or a bundled copy (a build made without it), it downloads the latest release's instead.
    func add() -> Bool {
        guard let app = app, let src = bundled else { NSWorkspace.shared.open(Self.download); return false }
        // Hand Claude a copy, so nothing it does to the file touches the signed app.
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("Handover.mcpb")
        try? FileManager.default.removeItem(at: copy)
        let file = (try? FileManager.default.copyItem(at: src, to: copy)) != nil ? copy : src
        NSWorkspace.shared.open([file], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        return true
    }
}

// MARK: Updates
// Checks GitHub for a newer release, then downloads it, checks it and swaps it in.
// The new app must pass Apple's code-signing check and be signed by the same
// developer team as the running one, so only genuine releases can install.


final class Updater {
    weak var host: AppDelegate?
    let repo = "incrhst/handover"
    let defaults = UserDefaults.standard
    var busy = false
    var current: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }
    var auto: Bool {
        get { defaults.object(forKey: "autoUpdate") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "autoUpdate") }
    }
    var releasePage: URL { URL(string: "https://github.com/\(repo)/releases/latest")! }

    static func newer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }, y = b.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        for i in 0..<max(x.count, y.count) { let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0; if l != r { return l > r } }
        return false
    }

    func checkIfDue() {
        guard auto, !busy else { return }
        if let last = defaults.object(forKey: "lastUpdateCheck") as? Date, Date().timeIntervalSince(last) < 20 * 3600 { return }
        check(userInitiated: false)
    }

    func check(userInitiated: Bool) {
        guard !busy else { return }
        busy = true
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Handover/\(current)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        URLSession.shared.dataTask(with: req) { data, resp, err in
            DispatchQueue.main.async {
                self.busy = false
                self.defaults.set(Date(), forKey: "lastUpdateCheck")
                guard let data = data, (resp as? HTTPURLResponse)?.statusCode == 200,
                      let rel = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tag = rel["tag_name"] as? String else {
                    if userInitiated { self.host?.alert("Couldn't check for updates. Check your internet connection and try again.") }
                    return
                }
                let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
                guard Updater.newer(version, than: self.current) else {
                    if userInitiated { self.host?.alert("You have the latest version, Handover \(self.current).") }
                    return
                }
                if !userInitiated && self.defaults.string(forKey: "skipVersion") == version { return }
                let assets = (rel["assets"] as? [[String: Any]]) ?? []
                func asset(_ name: String) -> URL? { assets.first { $0["name"] as? String == name }.flatMap { $0["browser_download_url"] as? String }.flatMap(URL.init(string:)) }
                self.offer(version: version, notes: (rel["body"] as? String) ?? "", dmg: asset("Handover.dmg"), sha: asset("Handover.dmg.sha256"), page: (rel["html_url"] as? String).flatMap(URL.init(string:)) ?? self.releasePage, userInitiated: userInitiated)
            }
        }.resume()
    }

    func offer(version: String, notes: String, dmg: URL?, sha: URL?, page: URL, userInitiated: Bool) {
        guard let host = host else { return }
        host.showWindow()
        let a = NSAlert()
        a.messageText = "Handover \(version) is available"
        a.informativeText = "You have \(current)."
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { a.accessoryView = notesView(trimmed) }
        a.addButton(withTitle: dmg != nil ? "Install and Relaunch" : "Open Download Page")
        a.addButton(withTitle: "Later")
        if !userInitiated { a.addButton(withTitle: "Skip This Version") }
        a.beginSheetModal(for: host.window) { r in
            switch r {
            case .alertFirstButtonReturn:
                if let dmg = dmg { self.install(dmg: dmg, sha: sha, version: version, page: page) } else { NSWorkspace.shared.open(page) }
            case .alertThirdButtonReturn: self.defaults.set(version, forKey: "skipVersion")
            default: break
            }
        }
    }

    /// Release notes are Markdown: bullets, **bold**, *italic*, `code` and links. Shown formatted, in a scrolling box.
    func notesView(_ md: String) -> NSView {
        let size = NSFont.smallSystemFontSize, base = NSFont.systemFont(ofSize: size)
        let out = NSMutableAttributedString()
        let lines = md.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        for (i, raw) in lines.enumerated() {
            var line = raw.trimmingCharacters(in: .whitespaces)
            let para = NSMutableParagraphStyle(); para.paragraphSpacing = 8
            var prefix = ""
            if let r = line.range(of: #"^([-*+]|\d+[.)])\s+"#, options: .regularExpression) {
                let marker = line[r].trimmingCharacters(in: .whitespaces)
                prefix = (marker.first?.isNumber == true ? marker : "•") + "\t"
                line = String(line[r.upperBound...])
                para.headIndent = 14; para.tabStops = [NSTextTab(textAlignment: .left, location: 14)]
            } else if let r = line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                line = "**" + line[r.upperBound...] + "**"
            }
            let piece = NSMutableAttributedString(string: prefix, attributes: [.font: base])
            let parsed = (try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(line)
            for run in parsed.runs {
                let text = String(parsed[run.range].characters)
                var font = base
                if let intent = run.inlinePresentationIntent {
                    if intent.contains(.code) { font = .monospacedSystemFont(ofSize: size, weight: .regular) }
                    var traits: NSFontDescriptor.SymbolicTraits = []
                    if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
                    if intent.contains(.emphasized) { traits.insert(.italic) }
                    if !traits.isEmpty { font = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: size) ?? font }
                }
                var attrs: [NSAttributedString.Key: Any] = [.font: font]
                if let link = run.link { attrs[.link] = link }
                piece.append(NSAttributedString(string: text, attributes: attrs))
            }
            if i < lines.count - 1 { piece.append(NSAttributedString(string: "\n", attributes: [.font: base])) }
            piece.addAttributes([.paragraphStyle: para, .foregroundColor: NSColor.labelColor], range: NSRange(location: 0, length: piece.length))
            piece.enumerateAttribute(.link, in: NSRange(location: 0, length: piece.length)) { v, r, _ in if v != nil { piece.addAttribute(.foregroundColor, value: NSColor.linkColor, range: r) } }
            out.append(piece)
        }
        let width: CGFloat = 340
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        text.isEditable = false; text.isSelectable = true; text.drawsBackground = false
        text.textContainerInset = NSSize(width: 0, height: 2); text.textContainer?.lineFragmentPadding = 0
        text.textStorage?.setAttributedString(out)
        text.layoutManager?.ensureLayout(for: text.textContainer!)
        let needed = ceil((text.layoutManager?.usedRect(for: text.textContainer!).height ?? 100) + 6)
        text.frame.size.height = needed; text.isVerticallyResizable = true; text.autoresizingMask = [.width]
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: min(needed, 240)))
        scroll.hasVerticalScroller = needed > 240; scroll.drawsBackground = false; scroll.borderType = .noBorder
        scroll.documentView = text
        return scroll
    }

    /// The running app's developer team, from its own code signature. nil for local (ad hoc) builds.
    func teamID(of url: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let c = code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(c, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let d = info as? [String: Any] else { return nil }
        return d[kSecCodeInfoTeamIdentifier as String] as? String
    }
    func validDeveloperID(_ url: URL, team: String) -> Bool {
        var code: SecStaticCode?, req: SecRequirement?
        let text = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"\(team)\""
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let c = code,
              SecRequirementCreateWithString(text as CFString, [], &req) == errSecSuccess else { return false }
        return SecStaticCodeCheckValidity(c, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode), req) == errSecSuccess
    }

    func install(dmg: URL, sha: URL?, version: String, page: URL) {
        guard let host = host else { return }
        let appURL = Bundle.main.bundleURL
        guard let team = teamID(of: appURL) else {
            host.alert("This copy of Handover was built on this Mac, so it can't update itself. The download page will open instead.")
            NSWorkspace.shared.open(page); return
        }
        let parent = appURL.deletingLastPathComponent()
        if appURL.path.contains("/AppTranslocation/") || appURL.path.hasPrefix("/Volumes/") || !FileManager.default.isWritableFile(atPath: parent.path) {
            host.alert("Handover can't replace itself where it is now. Drag it into your Applications folder, open it from there, and try again. The download page will open too.")
            NSWorkspace.shared.open(page); return
        }

        // A sheet with a real progress bar and a line saying which step it's on. Cancel works until the swap starts.
        let progress = NSAlert()
        progress.messageText = "Updating to Handover \(version)"
        progress.informativeText = "Handover will quit and reopen by itself when the new version is ready."
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 44))
        let status = NSTextField(labelWithString: "Connecting…")
        status.frame = NSRect(x: 0, y: 24, width: 300, height: 18); status.font = .systemFont(ofSize: NSFont.smallSystemFontSize); status.textColor = .secondaryLabelColor
        let bar = NSProgressIndicator(frame: NSRect(x: 0, y: 2, width: 300, height: 16))
        bar.style = .bar; bar.isIndeterminate = false; bar.minValue = 0; bar.maxValue = 1; bar.doubleValue = 0
        box.addSubview(status); box.addSubview(bar)
        progress.accessoryView = box
        let cancel = progress.addButton(withTitle: "Cancel")
        busy = true
        var cancelled = false, finished = false, poll: Timer?
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30   // no data for 30 seconds counts as a failure
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config)
        var task: URLSessionDownloadTask?

        func step(_ text: String, _ value: Double? = nil) {
            DispatchQueue.main.async {
                status.stringValue = text
                if let v = value { bar.isIndeterminate = false; bar.doubleValue = v } else { bar.isIndeterminate = true; bar.startAnimation(nil) }
            }
        }
        func closeSheet() { poll?.invalidate(); if progress.window.sheetParent != nil { host.window.endSheet(progress.window) } }
        func fail(_ msg: String) {
            DispatchQueue.main.async {
                guard !finished else { return }
                finished = true; self.busy = false; session.invalidateAndCancel()
                closeSheet()
                if cancelled { return }
                let a = NSAlert()
                a.alertStyle = .warning
                a.messageText = "Handover \(version) wasn't installed"
                a.informativeText = msg + " You still have Handover \(self.current), and nothing has changed."
                a.addButton(withTitle: "Try Again"); a.addButton(withTitle: "Open Download Page"); a.addButton(withTitle: "Close")
                a.beginSheetModal(for: host.window) { r in
                    if r == .alertFirstButtonReturn { self.install(dmg: dmg, sha: sha, version: version, page: page) }
                    else if r == .alertSecondButtonReturn { NSWorkspace.shared.open(page) }
                }
            }
        }
        progress.beginSheetModal(for: host.window) { r in
            guard !finished else { return }
            cancelled = true; task?.cancel(); fail("")
        }

        task = session.downloadTask(with: dmg) { tmp, resp, err in
            if cancelled { return }
            if let err = err as NSError? {
                fail(err.code == NSURLErrorTimedOut ? "The download stalled." : err.code == NSURLErrorNotConnectedToInternet ? "This Mac isn't connected to the internet." : "The download failed (\(err.localizedDescription))."); return
            }
            guard let tmp = tmp, (resp as? HTTPURLResponse)?.statusCode == 200 else { fail("The download failed (the server answered \((resp as? HTTPURLResponse)?.statusCode ?? 0))."); return }
            DispatchQueue.main.async { poll?.invalidate(); cancel.isEnabled = false }
            let fm = FileManager.default
            let work = fm.temporaryDirectory.appendingPathComponent("handover-update-\(UUID().uuidString)", isDirectory: true)
            do {
                try fm.createDirectory(at: work, withIntermediateDirectories: true)
                let file = work.appendingPathComponent("Handover.dmg")
                try fm.moveItem(at: tmp, to: file)
                step("Checking the download…")
                if let sha = sha {
                    guard let expected = try? String(contentsOf: sha, encoding: .utf8).split(separator: " ").first.map(String.init) else { fail("Its checksum couldn't be downloaded."); return }
                    let actual = SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
                    guard actual == expected.lowercased() else { fail("The download was damaged: it didn't match its checksum."); return }
                }
                step("Opening the new version…")
                let mount = work.appendingPathComponent("mnt", isDirectory: true)
                guard Updater.run("/usr/bin/hdiutil", ["attach", file.path, "-nobrowse", "-readonly", "-quiet", "-mountpoint", mount.path]) == 0 else { fail("The downloaded disk image couldn't be opened."); return }
                let fresh = work.appendingPathComponent("Handover.app")
                let copied = Updater.run("/usr/bin/ditto", [mount.appendingPathComponent("Handover.app").path, fresh.path])
                _ = Updater.run("/usr/bin/hdiutil", ["detach", mount.path, "-quiet", "-force"])
                guard copied == 0 else { fail("The download didn't contain Handover."); return }
                step("Checking Apple's signature…")
                guard self.validDeveloperID(fresh, team: team) else { fail("The new version's signature couldn't be verified."); return }

                // Swap in the new app once this one has quit, then open it.
                let script = """
                while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done
                OLD="$1"; NEW="$2"
                rm -rf "$OLD.previous"
                if mv "$OLD" "$OLD.previous" && /usr/bin/ditto "$NEW" "$OLD"; then rm -rf "$OLD.previous"; else rm -rf "$OLD"; mv "$OLD.previous" "$OLD"; fi
                /usr/bin/open "$OLD"
                rm -rf "$3"
                """
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/sh")
                p.arguments = ["-c", script, "sh", appURL.path, fresh.path, work.path]
                try p.run()
                step("Restarting Handover…", 1)
                DispatchQueue.main.async {
                    finished = true
                    // After relaunch, say whether it worked (see reportLastUpdate).
                    self.defaults.set(version, forKey: "updatingTo"); self.defaults.set(self.current, forKey: "updatingFrom"); self.defaults.synchronize()
                    closeSheet()   // an open sheet can stop the app from quitting
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        NSApp.terminate(nil)
                        // If something still holds the app open, quit anyway: the new version is waiting.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { exit(0) }
                    }
                }
            } catch { fail("The update couldn't be prepared (\(error.localizedDescription)).") }
        }
        poll = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { _ in
            guard let t = task else { return }
            let got = t.countOfBytesReceived, total = t.countOfBytesExpectedToReceive
            let f = ByteCountFormatter(); f.countStyle = .file
            if total > 0 { status.stringValue = "Downloading… \(f.string(fromByteCount: got)) of \(f.string(fromByteCount: total))"; bar.doubleValue = Double(got) / Double(total) * 0.85 }
            else if got > 0 { status.stringValue = "Downloading… \(f.string(fromByteCount: got))" }
        }
        task?.resume()
    }

    /// After an update relaunch: say plainly whether the new version is running.
    func reportLastUpdate() {
        guard let to = defaults.string(forKey: "updatingTo"), let host = host else { return }
        let from = defaults.string(forKey: "updatingFrom") ?? ""
        defaults.removeObject(forKey: "updatingTo"); defaults.removeObject(forKey: "updatingFrom")
        let a = NSAlert()
        if current == to {
            a.messageText = "Handover is up to date"
            a.informativeText = "You now have Handover \(to)" + (from.isEmpty ? "." : ", updated from \(from).")
            a.addButton(withTitle: "OK")
        } else {
            a.alertStyle = .warning
            a.messageText = "The update to Handover \(to) didn't finish"
            a.informativeText = "You still have Handover \(current). Try again, or download it and drag it into Applications yourself."
            a.addButton(withTitle: "Check Again"); a.addButton(withTitle: "Open Download Page"); a.addButton(withTitle: "Close")
        }
        a.beginSheetModal(for: host.window) { r in
            guard self.current != to else { return }
            if r == .alertFirstButtonReturn { self.check(userInitiated: true) } else if r == .alertSecondButtonReturn { NSWorkspace.shared.open(self.releasePage) }
        }
    }

    @discardableResult static func run(_ tool: String, _ args: [String]) -> Int32 {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
    }
}

if CommandLine.arguments.contains(BackgroundAgent.flag) {
    BackgroundRun().start()
    dispatchMain()
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()

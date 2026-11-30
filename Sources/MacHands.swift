import AppKit
import ApplicationServices
import WebKit

// Mercury's own hands on the Mac, lent to the brain as tools (mac_screen, mac_tap, mac_type, mac_keys).
// Every brain asks Mercury to act on the screen, and Mercury does it here, in its own process,
// where it can see exactly what is being touched and refuse what must never happen:
//   * never types into a password box, or pastes into one;
//   * never types a card number, login code, password or bank details (Safety.looksSecret);
//   * never presses a button that pays, buys, transfers or subscribes;
//   * never works inside password managers, System Settings, terminals or script editors, since typing a
//     command there would get round Mercury's checks.
// mac_screen lists the front window's controls by number, and the other
// tools act on those numbers. Taps that send, post or delete, and pressing Return, always ask first.

enum MacHands {
    static let tools = ["mac_screen", "mac_screenshot", "mac_tap", "mac_type", "mac_keys", "mac_open"]

    static func isMacTool(_ tool: String) -> Bool { tool.hasPrefix("mcp__bubble__mac_") }

    // The latest mac_screen: the elements by number, and what each one says. Cleared after any action,
    // because the screen has changed and old numbers can't be trusted.
    private static let lock = NSLock()
    private static var elements: [AXUIElement] = []
    private static var labels: [String] = []
    private static var rawSensitive = false
    private static var rawPlace = ""            // the page's host, or the app's bundle id outside a browser
    private static var rawLabels: [String] = []   // the screen as the app wrote it: Mercury's own checks only, never the brain
    private static var screenPID: pid_t = 0

    static func target(_ input: [String: Any]) -> Int? {
        (input["target"] as? NSNumber)?.intValue ?? (input["target"] as? String).flatMap { Int($0) }
    }

    /// The line mac_screen showed for an element, like `Button "Send"`.
    static func label(_ n: Int) -> String? {
        lock.lock(); defer { lock.unlock() }
        return labels.indices.contains(n) ? labels[n] : nil
    }

    private static func element(_ n: Int) -> (AXUIElement, pid_t)? {
        lock.lock(); defer { lock.unlock() }
        return elements.indices.contains(n) ? (elements[n], screenPID) : nil
    }


    /// For the shared test cases only: pretend mac_screen showed these lines.
    static func setScreenForTesting(_ lines: [String], place: String = "") {
        lock.lock(); elements = []; labels = lines; rawLabels = lines; rawSensitive = false; rawPlace = place; screenPID = 0; lock.unlock()
    }

    private static func forget() {
        lock.lock(); elements = []; labels = []; rawLabels = []; rawSensitive = false; rawPlace = ""; screenPID = 0; lock.unlock()
    }

    // MARK: Where Mercury won't work

    /// Apps Mercury's hands stay out of: password managers, settings, and anywhere typing runs commands.
    static let offLimits: Set<String> = Redactor.passwordApps.union([
        "com.apple.systempreferences", "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty", "co.zeit.hyper",
        "com.apple.ScriptEditor2", "com.apple.Automator", "com.apple.shortcuts", "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92", "com.apple.dt.Xcode", "com.anthropic.claudefordesktop", "com.openai.chat",
        "com.apple.ActivityMonitor", "com.apple.Console", "com.apple.DiskUtility",
    ])

    /// The app on screen Mercury works on: the front app, or when Mercury itself is in front (its panel or
    /// window), the app just behind it, which it brings forward first when `activate` is on.
    private static func appBehindMercury() -> NSRunningApplication? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let me = getpid()
        for w in info where (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular else { continue }
            return app
        }
        return nil
    }

    private static func frontApp(activate: Bool = false) -> (NSRunningApplication?, String?) {
        guard var front = NSWorkspace.shared.frontmostApplication else { return (nil, "No app is in front.") }
        if front.processIdentifier == getpid() {
            guard let behind = appBehindMercury() else { return (nil, "Mercury itself is in front and no other app window is open.") }
            front = behind
            if activate { behind.activate(); Thread.sleep(forTimeInterval: 0.3) }
        }
            if offLimits.contains(front.bundleIdentifier ?? "") {
                return (nil, "Mercury doesn't type or click inside \(front.localizedName ?? "this app") (password managers, settings, other AIs, terminals and code editors are off limits). The user does this step themselves.")
        }
        guard Inserter.trusted else { return (nil, "Mercury needs Accessibility permission (System Settings, Privacy & Security, Accessibility). Tell the user.") }
        return (front, nil)
    }

    // MARK: Reading

    private static func attr(_ el: AXUIElement, _ name: String) -> String {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let v else { return "" }
        if let s = v as? String { return s }
        if let u = v as? URL { return u.absoluteString }
        return ""
    }

    private static func children(_ el: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &v) == .success,
              let list = v as? [AXUIElement] else { return [] }
        return list
    }

    static func isSecure(_ el: AXUIElement) -> Bool {
        attr(el, kAXRoleAttribute) == "AXSecureTextField" || attr(el, kAXSubroleAttribute) == "AXSecureTextField"
    }

    private static let roles: [String: String] = [
        "AXButton": "Button", "AXLink": "Link", "AXTextField": "Text box", "AXTextArea": "Text box",
        "AXSearchField": "Search box", "AXComboBox": "Text box", "AXCheckBox": "Checkbox", "AXRadioButton": "Option",
        "AXPopUpButton": "Menu", "AXMenuButton": "Menu", "AXSecureTextField": "Password box", "AXTab": "Tab",
        "AXDisclosureTriangle": "Expand", "AXMenuItem": "Menu item",
    ]

    /// Reads the front window's controls into a numbered list, like the phone's screen tool.
    static func screen() -> (String, Bool) {
        forget()
        let (front, why) = frontApp()
        guard let front else { return (why ?? "Can't read the screen.", true) }
        let appEl = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success, let w = winRef,
              CFGetTypeID(w) == AXUIElementGetTypeID() else {
            return ("\(front.localizedName ?? "The app") has no window Mercury can read.", true)
        }
        return read(window: w as! AXUIElement, appName: front.localizedName ?? "?", pid: front.processIdentifier)
    }

    /// Reads one window into the numbered list (split out so the --machandstest hook can read a test window).
    static func read(window: AXUIElement, appName: String, pid: pid_t) -> (String, Bool) {
        var found: [(AXUIElement, String)] = []
        var seen: [AXUIElement] = []      // the same element can show up under two parents: list it once
        var tabs: [String] = []           // a browser's tab strip is one line, not dozens
        var page = ""
        let deadline = Date().addingTimeInterval(2.5)
        func isSeen(_ el: AXUIElement) -> Bool {
            if seen.contains(where: { CFEqual($0, el) }) { return true }
            seen.append(el); return false
        }
        func describe(_ el: AXUIElement, _ role: String, inPage: Bool) -> String? {
            guard let kind = roles[role] ?? (inPage && role == "AXImage" ? "Picture" : nil) else { return nil }
            let name = [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue", kAXHelpAttribute]
                .lazy.map { attr(el, $0) }.first { !$0.isEmpty } ?? ""
            if kind == "Picture" && name.isEmpty { return nil }  // unlabelled decoration
            var line = "\(kind) \"\(String(name.prefix(80)))\""
            if role == "AXSecureTextField" || attr(el, kAXSubroleAttribute) == "AXSecureTextField" {
                line += " (password box: Mercury can't type here or read it)"
            } else if ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(role) {
                let value = attr(el, kAXValueAttribute)
                if !value.isEmpty {
                    line += Safety.looksSecret(value, strict: false) != nil ? " holding [hidden]" : " holding \"\(String(value.prefix(60)))\""
                }
            } else if Safety.isMoneyLabel(name) {
                line += " (pays or buys: the user presses it)"
            }
            return line
        }
        func walk(_ el: AXUIElement, _ depth: Int, inPage: Bool, limit: Int, skipPages: Bool) {
            guard depth < 60, found.count < limit, Date() < deadline, !isSeen(el) else { return }
            let role = attr(el, kAXRoleAttribute)
            if role == "AXWebArea" && skipPages { return }  // already read first
            if role == "AXTab" && !inPage {
                let t = attr(el, kAXTitleAttribute)
                tabs.append(t.isEmpty ? attr(el, kAXDescriptionAttribute) : t)
                return
            }
            if let line = describe(el, role, inPage: inPage) { found.append((el, line)) }
            for c in children(el) { walk(c, depth + 1, inPage: inPage || role == "AXWebArea", limit: limit, skipPages: skipPages) }
        }
        // The page or main content first (where the conversation, photos and message box are), then the
        // window's own toolbars and sidebars with what's left.
        func findWebArea(_ el: AXUIElement, _ depth: Int) -> AXUIElement? {
            guard depth < 30, Date() < deadline else { return nil }
            if attr(el, kAXRoleAttribute) == "AXWebArea" { return el }
            for c in children(el) { if let w = findWebArea(c, depth + 1) { return w } }
            return nil
        }
        // Inside a page, its main region (where web apps put the open conversation or document) comes before
        // sidebars and lists of chats, which can be hundreds of rows long.
        func findMain(_ el: AXUIElement, _ depth: Int) -> AXUIElement? {
            guard depth < 40, Date() < deadline else { return nil }
            if attr(el, kAXSubroleAttribute) == "AXLandmarkMain" || attr(el, "AXARIARole") == "main" { return el }
            for c in children(el) { if let m = findMain(c, depth + 1) { return m } }
            return nil
        }
        if let web = findWebArea(window, 0) {
            if let host = URL(string: attr(web, kAXURLAttribute))?.host { page = host }
            if let main = findMain(web, 0) { walk(main, 0, inPage: true, limit: 150, skipPages: false) }
            walk(web, 0, inPage: true, limit: 190, skipPages: false)
        }
        walk(window, 0, inPage: false, limit: 240, skipPages: true)
        let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        let raw = found.map(\.1)
        let title = String(attr(window, kAXTitleAttribute).prefix(100)), sensitive = false
        lock.lock()
        elements = found.map(\.0)
        labels = found.map(\.1)
        rawLabels = raw
        rawSensitive = sensitive
        rawPlace = page.isEmpty ? bundle : page
        screenPID = pid
        lock.unlock()
        var out = "App: \(appName)\nWindow: \(title)\n"
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
            out += "(Mercury was in front, so this is the app just behind it. Acting on it brings it forward.)\n"
        }
        if !page.isEmpty { out += "Web page: \(page)\n" }
        if !tabs.isEmpty { out += "Browser tabs: \(tabs.count) open" + (tabs.count <= 6 ? " (\(tabs.joined(separator: ", ")))" : "") + "\n" }
        out += found.isEmpty ? "No buttons or boxes found in this window." : found.enumerated().map { "[\($0.offset)] \($0.element.1)" }.joined(separator: "\n")
        log("tools: mac_screen \(found.count) elements")
        return (out, false)
    }

    /// `--machandspage`: shows the test page (offscreen) for 25 seconds, for --machandstest to read from outside.
    @MainActor
    static func showTestPage() {
        let rows = (1...300).map { "<li><a href='#'>Chat with person \($0)</a></li>" }.joined()
        let html = """
        <html><body><nav aria-label='Chats'><ul>\(rows)</ul></nav>
        <main><h1>Linh</h1><img src='data:image/gif;base64,R0lGODlhAQABAAAAACw=' alt='Photo from Linh' width=50 height=50>
        <button>Download</button><textarea aria-label='Message'></textarea></main></body></html>
        """
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        // Never on Harry's screen: AppKit pulls titled windows back onto a display, so this window refuses to be
        // moved, is fully transparent, ignores the mouse, and closes at once if it lands on any display anyway.
        let w = OffscreenWindow(contentRect: NSRect(x: -30000, y: -30000, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        w.title = "Mercury test page"
        w.alphaValue = 0.01  // invisible to the eye; fully transparent windows drop out of the accessibility list
        w.ignoresMouseEvents = true
        w.contentView = web
        w.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        if NSScreen.screens.contains(where: { $0.frame.intersects(w.frame) }) { log("machandspage: window would be on screen, stopping"); exit(1) }
        w.orderBack(nil)
        if NSScreen.screens.contains(where: { $0.frame.intersects(w.frame) }) { w.close(); log("machandspage: window landed on screen, closed"); exit(1) }
        testPage = (w, web)
        web.loadHTMLString(html, baseURL: URL(string: "https://test.mercury.local/"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { exit(0) }
    }
    @MainActor private static var testPage: (NSWindow, WKWebView)?

    /// A window AppKit may not move back onto a display.
    private final class OffscreenWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    /// `--machandstest`: reads an offscreen test page shaped like the bug Harry hit (Messenger in Chrome): a chat
    /// list hundreds of rows long before the open conversation, with the photo, Download button and message box
    /// last. They must still be listed, once each. The page runs in a second Mercury process, read from outside
    /// as mac_screen reads other apps. Needs a real app launch (open -n) for Accessibility to apply. Nothing
    /// shows on screen and nothing outside Mercury is read.
    @MainActor
    static func runTest() {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--machandspage"]
        try? child.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            var failed = 0
            func check(_ ok: Bool, _ what: String) { log("machandstest: \(ok ? "ok" : "FAIL") \(what)"); if !ok { failed += 1 } }
            defer { child.terminate(); log("machandstest: \(failed == 0 ? "all passed" : "\(failed) failed")"); logQueue.sync {}; exit(failed == 0 ? 0 : 1) }
            guard AXIsProcessTrusted() else { log("machandstest: NOT TESTED: needs a real app launch with Accessibility permission"); return }
            let app = AXUIElementCreateApplication(child.processIdentifier)
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            Thread.sleep(forTimeInterval: 1)
            var wins: CFTypeRef?
            AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &wins)
            guard let win = ((wins as? [AXUIElement]) ?? []).first(where: { attr($0, kAXTitleAttribute) == "Mercury test page" }) else {
                check(false, "the test page's window is readable"); return
            }
            let info = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? [])
                .filter { ($0[kCGWindowOwnerPID as String] as? pid_t) == child.processIdentifier }
            // Every ordinary window the page process has actually ordered in (layer 0; never shown windows and the
            // menu bar icon don't count).
            let top = NSScreen.screens.first?.frame.maxY ?? 0  // window server bounds are measured from the top left
            let windows = info.filter { ($0[kCGWindowLayer as String] as? Int) == 0 && ($0[kCGWindowIsOnscreen as String] as? Bool) == true }.compactMap { w -> CGRect? in
                guard let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), r.width > 1 else { return nil }
                return CGRect(x: r.minX, y: top - r.maxY, width: r.width, height: r.height)
            }
            let onScreen = windows.filter { r in NSScreen.screens.contains { $0.frame.intersects(r) } }
            check(!windows.isEmpty && onScreen.isEmpty, "the test page stays off every display (\(windows.map { "\(Int($0.minX)),\(Int($0.minY))" }.joined(separator: " ")))")
            let (out, _) = read(window: win, appName: "Test", pid: child.processIdentifier)
            let lines = out.split(separator: "\n").map(String.init)
            check(lines.contains { $0.contains("Download") }, "the Download button is listed")
            check(lines.contains { $0.contains("Photo from Linh") }, "the photo is listed")
            check(lines.contains { $0.contains("Text box") && $0.contains("Message") }, "the message box is listed")
            let numbered = lines.filter { $0.hasPrefix("[") }
            let firstContent = numbered.firstIndex { $0.contains("Download") } ?? 999
            check(firstContent < 10, "the conversation comes before the chat list (Download is item \(firstContent))")
            check(Set(numbered.map { $0.replacingOccurrences(of: #"^\[\d+\] "#, with: "", options: .regularExpression) }).count == numbered.count, "no element is listed twice")
            check(numbered.count <= 240, "the list stays a readable length (\(numbered.count))")
        }
    }

    // MARK: Acting

    private static func checkTarget(_ n: Int?) -> (AXUIElement, String)? {
        guard let n, let (el, pid) = element(n), let line = label(n) else { return nil }
        guard let front = frontApp().0, front.processIdentifier == pid else { return nil }
        return (el, line)
    }

    static func tap(_ input: [String: Any]) -> (String, Bool) {
        let (front, why) = frontApp(activate: true)
        guard front != nil else { return (why ?? "Can't act now.", true) }
        guard let (el, line) = checkTarget(target(input)) else { return ("That number isn't on the latest mac_screen. Call mac_screen again first.", true) }
        if Safety.isMoneyLabel(line) { forget(); return (Safety.moneyNo, true) }
        if input["right"] as? Bool == true {
            // Right click only opens the element's menu. Whatever is picked from that menu is a separate mac_tap,
            // which goes through the same checks and approvals as any other press.
            let ok = AXUIElementPerformAction(el, kAXShowMenuAction as CFString) == .success || rightClick(el)
            forget()
            log("tools: mac_tap right \(ok ? "done" : "failed")")
            return ok ? ("Opened the menu for \(line). Call mac_screen to see its items.", false)
                      : ("Couldn't open a menu for \(line). Try mac_screen again.", true)
        }
        let r = AXUIElementPerformAction(el, kAXPressAction as CFString)
        forget()
        log("tools: mac_tap \(r == .success ? "done" : "failed \(r.rawValue)")")
        return r == .success ? ("Pressed \(line). Call mac_screen to see what changed.", false)
                             : ("Couldn't press \(line). Try mac_screen again.", true)
    }

    /// A real right click at the middle of the element, for apps that don't offer the show menu action.
    private static func rightClick(_ el: AXUIElement) -> Bool {
        var pv: CFTypeRef?, sv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pv) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sv) == .success,
              let pv, let sv else { return false }
        var p = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &p)
        AXValueGetValue(sv as! AXValue, .cgSize, &sz)
        guard sz.width > 0, sz.height > 0 else { return false }
        let c = CGPoint(x: p.x + sz.width / 2, y: p.y + sz.height / 2)
        guard NSScreen.screens.contains(where: { s in
            let f = s.frame, top = NSScreen.screens.first?.frame.maxY ?? f.maxY
            return CGRect(x: f.minX, y: top - f.maxY, width: f.width, height: f.height).contains(c)
        }) else { return false }
        for type in [CGEventType.rightMouseDown, .rightMouseUp] {
            guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: c, mouseButton: .right) else { return false }
            e.post(tap: .cghidEventTap)
        }
        return true
    }

    static func type(_ input: [String: Any]) async -> (String, Bool) {
        var text = input["text"] as? String ?? ""
        guard !text.isEmpty else { return ("Nothing to type.", true) }
        if let why = Safety.looksSecret(text, strict: true) { return ("Mercury never types \(why). The user types it themselves.", true) }
        let (front, why) = frontApp(activate: true)
        guard let front else { return (why ?? "Can't act now.", true) }
        guard let (el, line) = checkTarget(target(input)) else { return ("That number isn't on the latest mac_screen. Call mac_screen again first.", true) }
        if isSecure(el) { forget(); return ("That's a password box. Mercury never types there; the user does.", true) }
        AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        try? await Task.sleep(for: .milliseconds(200))
        // Type only if focus really landed in a box that isn't a password box.
        let appEl = AXUIElementCreateApplication(front.processIdentifier)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let f = focused, CFGetTypeID(f) == AXUIElementGetTypeID() else { forget(); return ("Couldn't put the cursor in \(line).", true) }
        let fe = f as! AXUIElement
        if isSecure(fe) { forget(); return ("The cursor is in a password box. Mercury never types there.", true) }
        guard CFEqual(fe, el) || ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(attr(fe, kAXRoleAttribute)) else {
            forget(); return ("The cursor didn't land in \(line). Try mac_screen again.", true)
        }
        Inserter.paste(text)
        forget()
        log("tools: mac_type \(text.count) characters")
        return ("Typed into \(line). Nothing was sent or submitted.", false)
    }

    // Keys Mercury will press. Anything else is refused rather than guessed.
    private static let keyCodes: [String: CGKeyCode] = [
        "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "esc": 53,
        "left": 123, "right": 124, "down": 125, "up": 126, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "a": 0, "b": 11, "c": 8, "d": 2, "e": 14, "f": 3, "g": 5, "h": 4, "i": 34, "j": 38, "k": 40, "l": 37, "m": 46,
        "n": 45, "o": 31, "p": 35, "q": 12, "r": 15, "s": 1, "t": 17, "u": 32, "v": 9, "w": 13, "x": 7, "y": 16, "z": 6,
        "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25,
    ]

    /// Parses "cmd+shift+t" into a key and its modifiers, or nil for anything Mercury won't press.
    static func parseKeys(_ s: String) -> (CGKeyCode, CGEventFlags)? {
        var flags: CGEventFlags = []
        var key: CGKeyCode?
        for part in s.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch part {
            case "cmd", "command", "⌘": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "option", "alt", "opt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default:
                guard key == nil, let k = keyCodes[part] else { return nil }
                key = k
            }
        }
        guard let key else { return nil }
        // Single letters and digits only with Command or Control: plain typing goes through mac_type, which checks it.
        if key != 36 && key != 48 && key != 49 && key != 51 && key != 53 && !(115...126).contains(key),
           !flags.contains(.maskCommand) && !flags.contains(.maskControl) { return nil }
        return (key, flags)
    }

    static func keys(_ input: [String: Any]) -> (String, Bool) {
        let s = input["keys"] as? String ?? ""
        guard let (key, flags) = parseKeys(s) else {
            return ("Mercury presses Return, Tab, Space, Delete, Escape, the arrows, and shortcuts like cmd+a. To type words use mac_type.", true)
        }
        let (front, why) = frontApp(activate: true)
        guard let front else { return (why ?? "Can't act now.", true) }
        // No pasting into a password box (whatever is on the clipboard), and no Return there either:
        // the user signs in themselves.
        let appEl = AXUIElementCreateApplication(front.processIdentifier)
        var focused: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
           let f = focused, CFGetTypeID(f) == AXUIElementGetTypeID(), isSecure(f as! AXUIElement) {
            return ("The cursor is in a password box. The user finishes signing in themselves.", true)
        }
        let src = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
        forget()
        log("tools: mac_keys")
        return ("Pressed \(s). Call mac_screen to see what changed.", false)
    }

    /// A picture of the Mac's screen, for when the list of controls isn't enough (photos, layout, canvases).
    /// Mercury's own windows are left out. Refused while a password manager or settings is in front.
    @MainActor
    static func screenshot() async -> ([[String: Any]], Bool) {
        if let front = NSWorkspace.shared.frontmostApplication, offLimits.contains(front.bundleIdentifier ?? "") {
            return ([["type": "text", "text": "Mercury doesn't take pictures of \(front.localizedName ?? "this app") (password managers and settings are off limits)."]], true)
        }
        let mine = NSApp.windows.map(\.windowNumber)
        guard let jpeg = await ScreenGrab.jpeg(excluding: mine) else {
            return ([["type": "text", "text": "Couldn't take a picture of the screen. Mercury may need Screen Recording permission."]], true)
        }
        log("tools: mac_screenshot")
        return ([["type": "image", "data": jpeg.base64EncodedString(), "mimeType": "image/jpeg"],
                 ["type": "text", "text": "A picture of the user's Mac screen right now (Mercury's own windows left out)."]], false)
    }

    /// Opens a web page (https only) or an app by name. The brain's sandbox can't launch anything itself.
    static func open(_ input: [String: Any]) -> (String, Bool) {
        if let s = input["url"] as? String, !s.isEmpty {
            guard let u = URL(string: s), u.scheme == "https", u.host != nil else { return ("Mercury opens https web pages only.", true) }
            if Safety.looksSecret(s, strict: false) != nil { return ("That address carries private details. Mercury won't open it.", true) }
            NSWorkspace.shared.open(u)
            forget()
            log("tools: mac_open page")
            return ("Opened \(u.host ?? "the page") in the browser.", false)
        }
        let name = (input["app"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return ("Say which app or https page to open.", true) }
        let dirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"]
        guard let url = dirs.lazy.map({ URL(fileURLWithPath: $0).appendingPathComponent(name.hasSuffix(".app") ? name : name + ".app") })
                .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            return ("Couldn't find an app called \(name) in Applications.", true)
        }
        if let id = Bundle(url: url)?.bundleIdentifier, offLimits.contains(id) || id == "com.apple.systempreferences" {
            return ("Mercury doesn't open \(name): password managers, settings, terminals and script editors are off limits. Tell the user to open it.", true)
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        forget()
        log("tools: mac_open app")
        return ("Opened \(name).", false)
    }

    // MARK: Approvals

    /// Taps on buttons that send, post, book or delete, and pressing Return (which can send), always ask,
    /// even if the user chose "always allow" for these tools.
    static func alwaysAsks(_ tool: String, _ input: [String: Any]) -> Bool {
        switch tool {
        case "mcp__bubble__mac_tap":
            guard let n = target(input), let line = label(n) else { return true }
            return Safety.isRiskyLabel(line)
        case "mcp__bubble__mac_keys":
            let k = (input["keys"] as? String ?? "").lowercased()
            return k.contains("return") || k.contains("enter")
        default:
            return false
        }
    }

    /// What the approval card says, from Mercury's own reading of the screen, not the brain's words.
    static func describe(_ tool: String, _ input: [String: Any]) -> String? {
        let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? "the app in front"
        switch tool {
        case "mcp__bubble__mac_tap":
            guard let n = target(input), let line = label(n) else { return "Press something in \(app)." }
            return input["right"] as? Bool == true ? "Right click \(line) in \(app)." : "Press \(line) in \(app)."
        case "mcp__bubble__mac_type":
            let text = input["text"] as? String ?? ""
            let into = target(input).flatMap(label) ?? "a box"
            return "Type into \(into) in \(app):\n\(text)"
        case "mcp__bubble__mac_keys":
            return "Press \(input["keys"] as? String ?? "?") in \(app)."
        case "mcp__bubble__mac_open":
            if let u = input["url"] as? String, !u.isEmpty { return "Open this page:\n\(u)" }
            return "Open \(input["app"] as? String ?? "an app")."
        default:
            return nil
        }
    }

    // MARK: Tool definitions for the brain

    static let toolDefinitions: [[String: Any]] = {
        func tool(_ name: String, _ description: String, _ props: [String: Any] = [:], _ required: [String] = []) -> [String: Any] {
            ["name": name, "description": description,
             "inputSchema": ["type": "object", "properties": props, "required": required] as [String: Any]]
        }
        let target: [String: Any] = ["type": "integer", "description": "The element's number from the latest mac_screen."]
        return [
            tool("mac_screen", """
            Lists the buttons, links and text boxes in the front window on the user's Mac, by number. This is how you \
            act on the Mac: call it first, then mac_tap, mac_type or mac_keys with a number, then call it again, \
            because numbers only refer to the latest mac_screen. Ask the user to bring the right app to the front \
            if it isn't. Password managers, settings, terminals and script editors are off limits.
            """),
            tool("mac_screenshot", """
            A picture of the user's Mac screen right now, without Mercury's own windows. Use it when mac_screen's \
            list isn't enough (photos, layout), or when you need to see the Mac.
            """),
            tool("mac_tap", """
            Presses a button, link, checkbox or menu from the latest mac_screen. Buttons that send, post, book or \
            delete ask the user first; Mercury handles that. Buttons that pay, buy, transfer or subscribe are \
            refused: the user presses those. Set right to true to right click instead and open the element's \
            menu (copy, rename, share and so on); then call mac_screen and mac_tap the item you want.
            """, ["target": target, "right": ["type": "boolean"]], ["target"]),
            tool("mac_type", """
            Types text into a text box from the latest mac_screen. It doesn't press Return or send. It refuses \
            password boxes, and text that looks like a password, login code, card or bank details.
            """, ["target": target, "text": ["type": "string"]], ["target", "text"]),
            tool("mac_open", """
            Opens a web page (https only) in the user's browser, or an app by its name, like Calendar or Spotify. \
            Use it instead of the open command, which doesn't work here.
            """, ["url": ["type": "string"], "app": ["type": "string"]]),
            tool("mac_keys", """
            Presses one key or shortcut in the front app: return, tab, space, delete, escape, arrows, or a shortcut \
            like cmd+a or cmd+shift+t. Return asks the user first, since it can send.
            """, ["keys": ["type": "string"]], ["keys"]),
        ]
    }()
}

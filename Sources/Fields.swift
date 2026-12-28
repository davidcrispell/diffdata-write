import AppKit
import ApplicationServices
import Carbon

struct Policy: Codable, Equatable {
    static let browsers: Set<String> = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome", "com.google.Chrome.beta",
        "org.chromium.Chromium", "com.microsoft.edgemac", "com.brave.Browser", "org.mozilla.firefox", "company.thebrowser.Browser"
    ]
    static let codexID = "com.openai.codex"
    static let slackID = "com.tinyspeck.slackmacgap"
    static let chatName = "Codex chats"
    static let defaults = [
        "com.tinyspeck.slackmacgap": "Slack", "com.openai.codex": "Codex chats",
        "com.anthropic.claudefordesktop": "Claude", "com.apple.TextEdit": "TextEdit",
        "com.apple.Notes": "Notes", "com.apple.iWork.Pages": "Pages"
    ]
    var apps = defaults
    var domains = Set<String>()
    var docs = true
    var slackWeb = true
    var vision = true
    var tools = Set(Tool.allCases)
    // Older projects did not authorize local session event files.
    var sessionEvents: Bool?
    var chats: Bool { apps[Self.codexID] != nil }
    var useEvents: Bool { sessionEvents == true && chats }
    var needsScreen: Bool { docs && vision }

    mutating func enableWritingSources() {
        apps[Self.codexID] = Self.chatName
        docs = true
        vision = true
        sessionEvents = true
    }

    static func allowedSite(_ host: String) -> Bool {
        host.range(of: #"^(?=.{3,253}$)[a-z0-9][a-z0-9.-]*\.[a-z]{2,}$"#, options: .regularExpression) != nil &&
        !host.contains("..") && !Guard.sensitive(host) &&
        host.range(of: #"(?i)(^|\.)(accounts|auth|payments|pay|checkout|wallet|bank|vault|1password|bitwarden|icloud|login|id|admin)\."#, options: .regularExpression) == nil
    }
    func webSource(_ url: URL) -> String? {
        guard url.scheme == "https", let host = url.host?.lowercased(), url.user == nil, url.password == nil,
              (url.port == nil || url.port == 443), Self.allowedSite(host) else { return nil }
        if host == "docs.google.com" {
            return docs && url.path.range(of: #"^/document/(?:u/\d+/)?d/[A-Za-z0-9_-]+/edit(?:/|$)"#, options: .regularExpression) != nil ? "Google Docs" : nil
        }
        if host == "app.slack.com" { return slackWeb && url.path.hasPrefix("/client/") ? "Slack" : nil }
        if Guard.sensitive(url.path) || url.path.range(of: #"(?i)/(auth|account|checkout|profile|payment|billing|security|signin|signup|settings)\b"#, options: .regularExpression) != nil { return nil }
        return domains.contains(host) ? host : nil
    }
}

// Rich editors sometimes rebuild the editable element during typing. Restrict
// continuity to the same app, window and editor. Never serialize this metadata.
struct ComposerLocation {
    let window: AXUIElement
    let role: String
    let identifier: String?
    let bounds: CGRect?
    func matches(_ other: ComposerLocation) -> Bool {
        guard CFEqual(window,other.window), role == other.role, identifier == other.identifier else { return false }
        guard let a = bounds, let b = other.bounds else { return identifier?.isEmpty == false }
        guard a.width > 10, b.width > 10 else { return false }
        return abs(a.minX-b.minX) < 4 && abs(a.width-b.width) < 6 &&
            min(abs(a.maxY-b.maxY),abs(a.minY-b.minY)) < 6
    }
}
struct FieldID: Equatable {
    let pid: pid_t
    let field: AXUIElement
    let context: String
    var composer: ComposerLocation? = nil
    func sameComposer(as other: FieldID) -> Bool {
        guard pid == other.pid, context == other.context, let composer, let candidate = other.composer else { return false }
        return composer.matches(candidate)
    }
    // The caller also requires an exact match to an unexpired, saved
    // draft. A live editor can move or lose its geometry while unfocused.
    // A rebuilt one needs a second anchor in the same window.
    func matchesReturningEditor(_ other: FieldID, allowRedraw: Bool) -> Bool {
        guard pid == other.pid, context == other.context,
              let a = composer, let b = other.composer, CFEqual(a.window,b.window),
              a.role == b.role, (a.identifier ?? "") == (b.identifier ?? "") else { return false }
        if CFEqual(field,other.field) { return true }
        return allowRedraw && (a.identifier?.isEmpty == false || a.matches(b))
    }
    static func == (lhs: FieldID, rhs: FieldID) -> Bool {
        guard lhs.pid == rhs.pid, lhs.context == rhs.context, CFEqual(lhs.field,rhs.field) else { return false }
        switch (lhs.composer,rhs.composer) {
        case let (.some(a),.some(b)): return CFEqual(a.window,b.window)
        case (.none,.none): return true
        default: return false
        }
    }
}
struct DocumentTarget: Equatable {
    let pid: pid_t
    let windowID: CGWindowID
    let frame: CGRect
    let area: CGRect
    let context: String
}
enum Reading {
    case idle(String)
    case unavailable(pid_t, String)
    case field(FieldID, String, Snapshot, Bool)
    case document(DocumentTarget)
    var documentTarget: DocumentTarget? { if case let .document(t) = self { return t }; return nil }
}

private extension AXUIElement {
    func attr(_ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, name as CFString, &result) == .success else { return nil }
        return result
    }
    func string(_ name: String) -> String? { attr(name) as? String }
    func child(_ name: String) -> AXUIElement? {
        guard let a = attr(name), CFGetTypeID(a) == AXUIElementGetTypeID() else { return nil }
        return (a as! AXUIElement)
    }
    func writable(_ name: String) -> Bool {
        var allowed = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(self, name as CFString, &allowed) == .success && allowed.boolValue
    }
    func read<T>(_ key: String, _ kind: AXValueType, into value: inout T) -> Bool {
        guard let a = attr(key), CFGetTypeID(a) == AXValueGetTypeID() else { return false }
        let av = a as! AXValue
        return AXValueGetType(av) == kind && withUnsafeMutablePointer(to: &value) { AXValueGetValue(av, kind, $0) }
    }
    var rect: CGRect? {
        var p = CGPoint.zero
        var s = CGSize.zero
        guard read("AXPosition", .cgPoint, into: &p), read("AXSize", .cgSize, into: &s),
              s.width > 0, s.height > 0 else { return nil }
        return CGRect(origin: p, size: s)
    }
    var protected: Bool {
        if attr("AXProtectedContent") as? Bool == true || attr("AXSecure") as? Bool == true { return true }
        for name in ["AXSubrole", "AXRoleDescription", "AXIdentifier", "AXDOMIdentifier", "AXTitle", "AXPlaceholderValue", "AXDescription"] {
            if let meta = string(name), Guard.sensitive(String(meta.prefix(256))) { return true }
        }
        return false
    }
    func url(_ key: String) -> URL? {
        guard let raw = attr(key) else { return nil }
        return (raw as? URL) ?? (raw as? String).flatMap(URL.init(string:))
    }
    // Some native and Electron rich-text editors expose text through stringForRange
    // even when the simple value is absent or stale.
    func textValue(count: Int?, composer: Bool, probe: ProbeRead? = nil) -> String? {
        var direct = string("AXValue")
        if let probe, let direct, !Guard.suspect(direct) {
            probe.row.path = .direct
            probe.row.directCount = direct.utf16.count
            probe.row.directPrefix = FixtureValue(direct)?.prefix
        }
        if composer, let count, let text = direct, text.utf16.count != count,
           let currentCount = attr("AXNumberOfCharacters") as? Int {
            // The editor can grow between the first count and AXValue.
            // Asking for the earlier range would clip the end of a fast edit.
            if currentCount == text.utf16.count { return text }
            if currentCount != count { probe?.row.failure = .inconsistentCount; return nil }
            if currentCount == 0, text == string("AXPlaceholderValue") { probe?.row.path = .empty; return "" }
        }
        // Restrict this fallback to the verified, focused editable host. Never
        // traverse the surrounding chat, message list, or browser document.
        if composer && (direct == nil || direct?.isEmpty == true) && count != 0 {
            var budget = 96
            if let text = composerText(depth:0,budget:&budget), !text.isEmpty,
               text != string("AXPlaceholderValue"), count == nil || text.utf16.count == count {
                probe?.row.path = .children
                direct = text
            }
        }
        guard let count, count > 0, count <= 250_000,
              direct == nil || (composer && direct?.utf16.count != count) else {
            if direct == nil && composer && count == 0 { probe?.row.path = .empty }
            return direct ?? (composer && count == 0 ? "" : nil)
        }
        var range = CFRange(location: 0, length: count)
        guard let parameter = AXValueCreate(.cfRange, &range) else { return direct }
        var value: CFTypeRef?
        if AXUIElementCopyParameterizedAttributeValue(self,"AXStringForRange" as CFString,parameter,&value) == .success,
           let text = value as? String, text.utf16.count == count { probe?.row.path = .range; return text }
        return direct
    }
    private func composerText(depth: Int, budget: inout Int) -> String? {
        guard depth < 5, budget > 0 else { return nil }
        budget -= 1
        if depth > 0 {
            guard let role = string("AXRole") else { return nil }
            if role == "AXStaticText" {
                guard string("AXSubrole") != "AXPlaceholder" else { return nil }
                return string("AXValue")
            }
            guard ["AXGroup","AXText","AXParagraph"].contains(role) else { return nil }
        }
        guard let parts = attr("AXChildren") as? [AXUIElement], !parts.isEmpty, parts.count <= budget else { return nil }
        var pieces: [String] = []
        for child in parts {
            guard let t = child.composerText(depth:depth+1,budget:&budget) else { return nil }
            pieces.append(t)
        }
        let result = pieces.joined(separator:depth == 0 && parts.count > 1 ? "\n" : "")
        return result.utf8.count <= Guard.maxText ? result : nil
    }
    func editingHost(composer: Bool) -> AXUIElement? {
        var element: AXUIElement? = self
        for _ in 0..<(composer ? 6 : 1) {
            guard let e = element, let role = e.string("AXRole"), !e.protected,
                  e.attr("AXEnabled") as? Bool != false, e.attr("AXReadOnly") as? Bool != true,
                  !["AXWebArea", "AXWindow", "AXApplication", "AXScrollArea", "AXToolbar"].contains(role) else { return nil }
            let ordinary = ["AXTextArea", "AXTextField"].contains(role)
            let editable = e.attr("AXEditable") as? Bool == true || e.writable("AXValue")
            let rich = composer && ["AXGroup","AXText","AXGenericElement"].contains(role) && editable
            if rich || (ordinary && (editable || e.writable("AXSelectedTextRange") ||
                (composer && (e.attr("AXSelectedTextRange") != nil ||
                    (e.attr("AXFocused") as? Bool == true && e.attr("AXReadOnly") as? Bool == false))))) { return e }
            element = e.child("AXParent")
        }
        return nil
    }

    func webContext(window: AXUIElement, policy: Policy) -> (URL, AXUIElement?)? {
        // Safari may focus the text event iframe. Its about:blank URL and tiny
        // rectangle are not the identity or the bounds of the top-level document.
        var cur: AXUIElement? = self
        var web: AXUIElement?
        var urls = [URL]()
        var inChrome = false
        for _ in 0..<44 {
            guard let node = cur else { break }
            let role = node.string("AXRole")
            if role == "AXWindow" { break }
            if ["AXToolbar","AXMenuBar","AXSheet","AXDialog","AXMenu","AXTabGroup"].contains(role) && web == nil {
                inChrome = true; break
            }
            if role == "AXWebArea" {
                web = node
                if let url = node.url("AXURL"), url.scheme != "about" { urls.append(url) }
            }
            cur = node.child("AXParent")
        }
        guard !inChrome, let url = policy.resolvePage(webURLs: urls, windowURL: window.url("AXDocument"),
                focusRole: string("AXRole") ?? "", hasWebArea: web != nil) else { return nil }
        return (url, web)
    }
}

extension Policy {
    static let canvasRoles: Set<String> = ["AXWebArea","AXGroup","AXScrollArea","AXDocument","AXLayoutArea",
        "AXGenericElement","AXFrame","AXHTMLContent","AXCanvas","AXUnknown"]

    func resolvePage(webURLs: [URL], windowURL: URL?, focusRole: String, hasWebArea: Bool) -> URL? {
        let top = webURLs.last
        let trustedWindow = windowURL.flatMap { ["http","https"].contains($0.scheme ?? "") ? $0 : nil }
        guard let candidate = top ?? trustedWindow, let source = webSource(candidate) else { return nil }
        // Verify the top level and reject cross-origin subframes, address fields and stale tabs.
        guard webURLs.allSatisfy({ $0.scheme == "https" && $0.host == candidate.host && $0.port == candidate.port }) else { return nil }
        if let w = trustedWindow, let top {
            guard w.host == top.host, w.scheme == top.scheme, w.port == top.port else { return nil }
            if source == "Google Docs" && w.path != top.path { return nil }
        }
        guard hasWebArea || (source == "Google Docs" && Self.canvasRoles.contains(focusRole)) else { return nil }
        return candidate
    }
}

struct FieldReader {
    // An elapsed time only. There is no event tap, key code, key string or event stream.
    static var activityAge: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
    }
    static var scrollAge: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .scrollWheel)
    }
    static func sameWindow(_ frame: CGRect, _ candidate: CGRect) -> Bool {
        guard candidate.width >= 320, candidate.height >= 240 else { return false }
        return abs(frame.minX - candidate.minX) <= 8 && abs(frame.minY - candidate.minY) <= 8 &&
            abs(frame.width - candidate.width) <= 8 && abs(frame.height - candidate.height) <= 8
    }
    static func windowID(pid: pid_t, frame: CGRect) -> CGWindowID? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in windows where w[kCGWindowOwnerPID as String] as? pid_t == pid && w[kCGWindowLayer as String] as? Int == 0 {
            guard let bounds = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: bounds),
                  sameWindow(frame, r), let number = w[kCGWindowNumber as String] as? CGWindowID else { continue }
            return number
        }
        return nil
    }

    static func visibleArea(window: CGRect, web: CGRect?) -> CGRect? {
        let intersect = web?.intersection(window) ?? CGRect.null
        if !intersect.isNull && intersect.width > 300 && intersect.height > 200 { return intersect }
        // A focused input iframe can be zero-sized. Keep the fallback inside
        // the verified Docs window and below the browser's tab and address bars.
        guard window.width > 320, window.height > 330 else { return nil }
        return CGRect(x:window.minX,y:window.minY+96,width:window.width,height:window.height-96)
    }

    static func read(_ policy: Policy, canSeeDocs: Bool, prepareElectron: Bool = false, probe: ProbeRead? = nil) -> Reading {
        guard AXIsProcessTrusted() else { return .idle("Allow Accessibility for app fields") }
        guard !IsSecureEventInputEnabled() else { return .idle("Secure input · skipped") }
        guard let front = NSWorkspace.shared.frontmostApplication, let id = front.bundleIdentifier else { return .idle("Waiting for a writing app") }
        let web = Policy.browsers.contains(id)
        guard (web && (policy.docs || policy.slackWeb || !policy.domains.isEmpty)) || (policy.apps[id] != nil && Guard.allowedApp(id)) else { return .idle("Waiting for a selected app") }
        let pid = front.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        // Request the accessibility tree on supported Electron hosts, without changing preferences.
        if prepareElectron, ["com.tinyspeck.slackmacgap", "com.openai.codex", "com.anthropic.claudefordesktop", "com.microsoft.VSCode"].contains(id),
           app.attr("AXManualAccessibility") as? Bool != true {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        func unavailable(_ message: String, _ reason: ProbeRow.Failure) -> Reading {
            if id == Policy.codexID || id == Policy.slackID {
                if probe?.row.failure == nil { probe?.row.failure = reason }
                return .unavailable(pid,message)
            }
            return .idle(message)
        }
        guard let focus = app.child("AXFocusedUIElement"), let role = focus.string("AXRole") else { return unavailable("No focused field",.noFocus) }
        var owner: pid_t = 0
        guard AXUIElementGetPid(focus, &owner) == .success, owner == pid || web,
              !focus.protected, focus.attr("AXEnabled") as? Bool != false else { return .idle("Protected field · skipped") }
        var context = id
        var source = id == Policy.codexID ? Policy.chatName : (policy.apps[id] ?? "")
        if web {
            guard let window = app.child("AXFocusedWindow"),
                  let (url, area) = focus.webContext(window:window,policy:policy),
                  let name = policy.webSource(url) else { return .idle("Waiting for a selected site") }
            if let title = window.string("AXTitle"), title.range(of: "(?i)incognito|private browsing|private window|inprivate", options: .regularExpression) != nil {
                return .idle("Private window · skipped")
            }
            context = (url.host ?? "") + url.path
            source = name
            if name == "Google Docs", policy.vision, !canSeeDocs { return .idle("Waiting for the Google Docs check") }
            if name == "Google Docs", policy.vision, canSeeDocs,
               Policy.canvasRoles.contains(role) || ["AXTextField", "AXTextArea"].contains(role),
               let frame = window.rect, let body = visibleArea(window:frame,web:area?.rect),
               let number = windowID(pid:pid,frame:frame), front.isActive {
                return .document(DocumentTarget(pid:pid,windowID:number,frame:frame,area:body,context:context))
            }
        }
        let composer = id == Policy.codexID || source == "Slack"
        guard let editor = focus.editingHost(composer: composer) else {
            if source == "Google Docs" { return .idle(!policy.vision ? "Docs image recognition is off" : !canSeeDocs ? "Allow Screen Recording for Google Docs" : "Waiting for the Docs editor") }
            if ["AXTextField","AXTextArea","AXGroup","AXStaticText","AXText"].contains(role) {
                return unavailable("Waiting for an editable field",.notEditable)
            }
            return .idle("Waiting for an editable field")
        }
        let count = editor.attr("AXNumberOfCharacters") as? Int
        if let count, count > 250000 { return .idle("Large field · skipped") }
        probe?.row.reportedCount = count
        guard let value = editor.textValue(count:count,composer:composer,probe:probe) else {
            return unavailable("Field does not expose its text",.noValue)
        }
        guard !IsSecureEventInputEnabled() else { return .idle("Secure input · skipped") }
        guard front.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return .idle("Focus moved")
        }
        // The character count and the returned value can describe two different
        // editor frames. Never treat that transient empty value as a submission.
        if composer, value.isEmpty, let count, count > 0 { return unavailable("Waiting for the composer",.inconsistentCount) }
        var sel = CFRange()
        let hasRange = editor.read("AXSelectedTextRange", .cfRange, into:&sel)
        let range: NSRange
        if hasRange && sel.location >= 0 && sel.location <= value.utf16.count &&
            sel.length >= 0 && sel.length <= value.utf16.count - sel.location {
            probe?.row.fallbackCaret = false
            range = NSRange(location:sel.location,length:sel.length)
        } else if composer {
            // Some contenteditable hosts update text and caret in different frames.
            probe?.row.fallbackCaret = true
            range = NSRange(location:value.utf16.count,length:0)
        } else { return .idle("Field does not expose its caret") }
        var snap = Snapshot(value:value,selection:range)
        guard snap.valid else { return .idle("Waiting for a stable field") }
        var key = FieldID(pid:pid,field:editor,context:context)
        if composer, let window = editor.child("AXWindow") ?? app.child("AXFocusedWindow") {
            key.composer = ComposerLocation(window:window,role:editor.string("AXRole") ?? role,
                identifier:editor.string("AXDOMIdentifier") ?? editor.string("AXIdentifier"),bounds:editor.rect)
        }
        let age = activityAge
        if composer { snap.activityAge = age }
        probe?.row.ageMS = ProbeRow.milliseconds(age)
        return .field(key,source,snap,age < Snapshot.recentActivityWindow)
    }
}

// Observe only the currently verified chat input. A notification is a hint to
// sample again. Never read the notification's value, subscribe to keys, or
// store an event stream. The regular sampler covers editors without AX events.
final class ComposerObserver {
    private var observer: AXObserver?
    private var key: FieldID?
    private var subscriptions = [String]()
    var subscriptionCount: Int { subscriptions.count }
    private var notify: (() -> Void)?
    func watch(_ target: FieldID, onChange: @escaping () -> Void) {
        if key == target { return }
        stop()
        key = target
        var created: AXObserver?
        guard AXObserverCreate(target.pid, { _,_,_,ptr in
            guard let ptr else { return }
            Unmanaged<ComposerObserver>.fromOpaque(ptr).takeUnretainedValue().notify?()
        },&created) == .success, let created else { return }
        // Some rich editors move the selection without posting a value event.
        // Neither notification carries text into the recorder.
        subscriptions = [kAXValueChangedNotification,kAXSelectedTextChangedNotification].filter {
            AXObserverAddNotification(created,target.field,$0 as CFString,
                                      Unmanaged.passUnretained(self).toOpaque()) == .success
        }
        guard !subscriptions.isEmpty else { return }
        notify = onChange
        observer = created
        CFRunLoopAddSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(created),.commonModes)
    }
    func stop() {
        notify = nil
        if let observer, let key {
            CFRunLoopRemoveSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(observer),.commonModes)
            for name in subscriptions {
                AXObserverRemoveNotification(observer,key.field,name as CFString)
            }
        }
        subscriptions = []
        observer = nil
        key = nil
    }
    deinit { stop() }
}

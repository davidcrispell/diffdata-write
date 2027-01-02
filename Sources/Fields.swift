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
    static let signalID = "org.whispersystems.signal-desktop"
    static func isSignal(_ id: String) -> Bool { id == signalID || id == signalID + "-beta" }
    static let chatName = "Codex chats"
    static let claudeID = "com.anthropic.claudefordesktop"
    static let pagesID = "com.apple.iWork.Pages"
    static let notesID = "com.apple.Notes"
    static let textEditID = "com.apple.TextEdit"
    static func isChat(_ source: String) -> Bool {
        source == chatName || source == "Slack" || source == "Claude" || source == "Signal"
    }
    static func isDocumentEditor(_ source: String) -> Bool {
        source == "Pages" || source == "Notes" || source == "TextEdit"
    }
    static func tracksEdits(_ source: String) -> Bool { isChat(source) || isDocumentEditor(source) }
    static let defaults = [
        slackID: "Slack", codexID: chatName, claudeID: "Claude",
        textEditID: "TextEdit", notesID: "Notes", pagesID: "Pages"
    ]
    // The participant must explicitly select Signal or review an invitation.
    static let supportedApps = defaults.merging([signalID:"Signal"]) { current,_ in current }
    var apps = defaults
    var domains = Set<String>()
    var docs = true
    var slackWeb = true
    var vision = true
    var tools = Set(Tool.allCases)
    // "audio" in a portable setup only enables the manual controls. Automatic
    // calls are selected explicitly on this Mac, separately for each project.
    var manualAudio: Bool?
    var automaticCalls: Set<CallApp>?
    var callApps: Set<CallApp> {
        manualAudio == true ? (automaticCalls ?? []).intersection(CallApp.automatic) : []
    }
    var requiresScreenAccess: Bool { needsScreen || !callApps.isEmpty }
    // Older projects did not authorize local session event files.
    var sessionEvents: Bool?
    // An absent choice in an existing project never opts it in.
    var agentReplies: Bool?
    // Desktop Work and ordinary chats share an app. A prior local-session
    // opt-in alone never enables reading the visible ChatGPT transcript.
    var visibleChatGPT: Bool?
    // Earlier messages have separate consent, including on upgraded projects.
    var earlierChatGPT: Bool?
    var readChatGPT: Bool { collectReplies && chats && visibleChatGPT == true }
    var readEarlierChatGPT: Bool { readChatGPT && earlierChatGPT == true }
    mutating func normalizeReplies() {
        if !hasAgents { agentReplies = nil }
        if !chats || !collectReplies { visibleChatGPT = nil }
        if !readChatGPT { earlierChatGPT = nil }
    }
    var claudeDesktop: Bool { apps[Self.claudeID] != nil }
    var hasAgents: Bool { chats || claudeDesktop || !tools.isEmpty }
    var collectReplies: Bool { agentReplies == true && hasAgents }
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

// The picker projects the existing two permissions. Opening setup or upgrading
// a project with only agentReplies never grants visible ChatGPT access.
extension Policy {
    var hasFourClients: Bool {
        chats && claudeDesktop && tools.isSuperset(of:[.claude,.codex])
    }
    var allCodingAgents: Bool { hasFourClients && readChatGPT }

    // Change only the four coding clients. History is a separate choice.
    mutating func setCodingAgents(_ on: Bool) {
        apps[Self.claudeID] = on ? "Claude" : nil
        apps[Self.codexID] = on ? Self.chatName : nil
        if on { tools.formUnion([.claude,.codex]) }
        else { tools.subtract([.claude,.codex]) }
        sessionEvents = on ? true : nil
        replyScope = on ? .withChatGPT : .off
    }

    static var codingAgents: Policy {
        var policy = Policy()
        policy.apps = [:]
        policy.docs = false
        policy.vision = false
        policy.slackWeb = false
        policy.setCodingAgents(true)
        return policy
    }

    enum ReplyScope: Hashable { case off, agents, withChatGPT }

    var replyScopes: [ReplyScope] {
        guard hasAgents else { return [.off] }
        return chats ? [.off, .agents, .withChatGPT] : [.off, .agents]
    }
    var replyScope: ReplyScope {
        get {
            guard collectReplies else { return .off }
            return readChatGPT ? .withChatGPT : .agents
        }
        set {
            guard replyScopes.contains(newValue) else { return }
            agentReplies = newValue == .off ? nil : true
            visibleChatGPT = newValue == .withChatGPT ? true : nil
            if newValue != .withChatGPT { earlierChatGPT = nil }
        }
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
    var signalContainer: AXUIElement? = nil
    private func sameSignalEditor(_ other: FieldID) -> Bool {
        if !Policy.isSignal(context) { return true }
        guard CFEqual(field,other.field) else { return false }
        switch (signalContainer,other.signalContainer) {
        case (.none,.none): return true
        case let (.some(a),.some(b)): return CFEqual(a,b)
        default: return false
        }
    }
    func sameComposer(as other: FieldID) -> Bool {
        guard pid == other.pid, context == other.context, sameSignalEditor(other), let composer, let candidate = other.composer else { return false }
        return composer.matches(candidate)
    }
    // The caller also requires an exact match to an unexpired, saved
    // draft. A live editor can move or lose its geometry while unfocused.
    // A rebuilt one needs a second anchor in the same window.
    func matchesReturningEditor(_ other: FieldID, allowRedraw: Bool) -> Bool {
        guard pid == other.pid, context == other.context, sameSignalEditor(other),
              let a = composer, let b = other.composer, CFEqual(a.window,b.window),
              a.role == b.role, (a.identifier ?? "") == (b.identifier ?? "") else { return false }
        if CFEqual(field,other.field) { return true }
        return allowRedraw && (a.identifier?.isEmpty == false || a.matches(b))
    }
    static func == (lhs: FieldID, rhs: FieldID) -> Bool {
        guard lhs.pid == rhs.pid, lhs.context == rhs.context, CFEqual(lhs.field,rhs.field), lhs.sameSignalEditor(rhs) else { return false }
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

private extension ProbeRead {
    func recordDirect(_ value: String) {
        guard !Guard.suspect(value) else { return }
        row.path = .direct
        row.directCount = value.utf16.count
        row.directPrefix = FixtureValue(value)?.prefix
    }
}

extension AXUIElement {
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
    func textValue(count: Int?, composer: Bool, native: Bool, probe: ProbeRead? = nil) -> String? {
        let raw = attr("AXValue")
        let direct = (raw as? String) ?? (raw as? NSAttributedString)?.string
        let tracked = composer || native
        if let direct { probe?.recordDirect(direct) }
        if tracked, let count, let text = direct, text.utf16.count != count,
           let currentCount = attr("AXNumberOfCharacters") as? Int {
            // The editor can grow between the first count and AXValue.
            // Asking for the earlier range would clip the end of a fast edit.
            if currentCount == text.utf16.count { return text }
            if currentCount != count { probe?.row.failure = .inconsistentCount; return nil }
            if currentCount == 0, text == string("AXPlaceholderValue") { probe?.row.path = .empty; return "" }
        }
        if let direct, !(composer && count == nil && direct.isEmpty),
           count == nil || direct.utf16.count == count || !tracked { return direct }
        if tracked, count == 0, direct?.isEmpty != false {
            probe?.row.path = .empty
            return ""
        }

        // Ask for the range on the exact editor, including attributed
        // native text. Never reconstruct a document from its window tree.
        if let count, (1...250_000).contains(count) {
            var range = CFRange(location:0,length:count)
            if let parameter = AXValueCreate(.cfRange,&range) {
                for key in ["AXStringForRange","AXAttributedStringForRange"] {
                    var result: CFTypeRef?
                    guard AXUIElementCopyParameterizedAttributeValue(self,key as CFString,parameter,&result) == .success,
                          let text = (result as? String) ?? (result as? NSAttributedString)?.string,
                          text.utf16.count == count else { continue }
                    if let current = attr("AXNumberOfCharacters") as? Int, current != count {
                        probe?.row.failure = .inconsistentCount
                        return nil
                    }
                    probe?.row.path = .range
                    return text
                }
            }
        }
        // Only a verified, focused chat input may expose its own inline runs.
        if composer && (direct == nil || direct?.isEmpty == true) && count != 0 {
            var budget = 96
            if let text = composerText(depth:0,budget:&budget), !text.isEmpty,
               text != string("AXPlaceholderValue"), count == nil || text.utf16.count == count {
                probe?.row.path = .children
                return text
            }
        }
        return direct
    }
    func selectionRange() -> CFRange? {
        var selection = CFRange()
        if read("AXSelectedTextRange",.cfRange,into:&selection) { return selection }
        guard let values = attr("AXSelectedTextRanges") as? [AXValue], values.count == 1,
              let first = values.first, AXValueGetType(first) == .cfRange,
              AXValueGetValue(first,.cfRange,&selection) else { return nil }
        return selection
    }
    // In a growing Electron composer, a later caret query can already be
    // describing the next edit. Ask for one frame of the verified editor.
    // Unsupported attributes fall back to the ordinary range reader.
    fileprivate func codexFrame() -> Snapshot? {
        let keys = ["AXNumberOfCharacters","AXValue","AXSelectedTextRange"]
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(self,keys as CFArray,[],&result) == .success,
              let values = result as? [Any] else { return nil }
        return FieldReader.codexFrame(values,age:FieldReader.activityAge)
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
    func editingHost(composer: Bool, native: Bool) -> AXUIElement? {
        var element: AXUIElement? = self
        for _ in 0..<((composer || native) ? 6 : 1) {
            guard let e = element, let role = e.string("AXRole"), !e.protected,
                  e.attr("AXEnabled") as? Bool != false, e.attr("AXReadOnly") as? Bool != true,
                  !["AXWebArea", "AXWindow", "AXApplication", "AXScrollArea", "AXToolbar"].contains(role) else { return nil }
            let ordinary = ["AXTextArea", "AXTextField"].contains(role)
            let editable = e.attr("AXEditable") as? Bool == true || e.writable("AXValue")
            let rich = composer && ["AXGroup","AXText","AXGenericElement"].contains(role) && editable
            let document = native && role == "AXTextArea" &&
                (e.selectionRange() != nil || e.writable("AXSelectedTextRanges") ||
                 (e.attr("AXFocused") as? Bool == true && e.attr("AXNumberOfCharacters") != nil))
            if document || rich || (ordinary && (editable || e.writable("AXSelectedTextRange") ||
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

    // The web area and the window may use different account-selector
    // paths for the same Doc. Only an exact editor route has a document ID.
    static func googleEditor(_ url: URL) -> (id: String, tab: String?)? {
        guard url.scheme == "https", url.host == "docs.google.com",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              url.path.range(of: #"^/document/(?:u/\d+/)?d/[A-Za-z0-9_-]+/edit/?$"#,options:.regularExpression) != nil,
              let components = URLComponents(url:url,resolvingAgainstBaseURL:false) else { return nil }
        let tabs = (components.queryItems ?? []).filter { $0.name == "tab" }
        guard tabs.count <= 1 else { return nil }
        if let item = tabs.first {
            guard let value = item.value,
                  value.range(of:#"^[A-Za-z0-9_.-]+$"#,options:.regularExpression) != nil else { return nil }
        }
        return (url.deletingLastPathComponent().lastPathComponent,tabs.first?.value)
    }

    func resolvePage(webURLs: [URL], windowURL: URL?, focusRole: String, hasWebArea: Bool) -> URL? {
        let top = webURLs.last
        let trustedWindow = windowURL.flatMap { ["http","https"].contains($0.scheme ?? "") ? $0 : nil }
        guard let candidate = top ?? trustedWindow, let source = webSource(candidate) else { return nil }
        // Verify the top level and reject cross-origin subframes, address fields and stale tabs.
        guard webURLs.allSatisfy({ $0.scheme == "https" && $0.host == candidate.host && $0.port == candidate.port }) else { return nil }
        if let w = trustedWindow, let top {
            guard w.host == top.host, w.scheme == top.scheme, w.port == top.port else { return nil }
            if source == "Google Docs" {
                guard let a = Self.googleEditor(top), let b = Self.googleEditor(w), a.id == b.id,
                      a.tab == nil || b.tab == nil || a.tab == b.tab else { return nil }
                if a.tab == nil && b.tab != nil { return w }
            }
        }
        guard hasWebArea || (source == "Google Docs" && Self.canvasRoles.contains(focusRole)) else { return nil }
        return candidate
    }
}

// Signal uses the same editor for multiple conversations. Only accept the
// foreground message composer. Inspect structural information along its parent
// chain, without visiting siblings, history, titles or the conversation list.
struct SignalComposer {
    static func blankEditor(_ classes: [String], count: @autoclosure () -> Int?) -> Bool {
        classes.contains("ql-editor") && classes.contains("ql-blank") && count() == 0
    }

    struct Node {
        let role: String
        var subrole: String = ""
        var classes: Set<String> = []
    }

    static func accepts(_ path: [Node], field: CGRect, web: CGRect) -> Bool {
        guard let first = path.first, ["AXTextArea","AXTextField","AXGroup","AXText","AXGenericElement"].contains(first.role),
              path.last?.role == "AXWebArea", path.count <= 32,
              web.width > 0, web.height > 0, field.width >= min(140,web.width * 0.2), field.height >= 8,
              web.insetBy(dx:-3,dy:-3).contains(field),
              field.maxY >= web.minY + 0.75 * web.height else { return false }
        let markers: Set<String> = ["module-composition-input","module-composition-input__input",
                                    "module-composition-input__input__scroller","module-composition-input__quill",
                                    "ConversationView__composition-area"]
        var composition = false
        for node in path {
            let forbidden = ["search","password","secure","dialog","popover","history","timeline",
                             "profile","view-once-active","view-once-placeholder","toolbar","settings"]
            if [node.role,node.subrole].contains(where:{ token in forbidden.contains(where:token.lowercased().contains) }) ||
                node.classes.contains(where:{ token in forbidden.contains(where:token.lowercased().contains) }) { return false }
            if !node.classes.isDisjoint(with:markers) { composition = true }
        }
        if composition { return true }
        // Some AX trees flatten all of the surrounding Quill groups.
        return first.role == "AXTextArea" && first.classes.contains("ql-editor") &&
            field.minY >= web.minY + web.height * 0.65 && field.height <= web.height * 0.2
    }

    // Keep the container only as an in-memory identity. A different container
    // starts a fresh baseline even if the app recycles an editor at the same position.
    static func container(_ editor: AXUIElement, window: AXUIElement) -> AXUIElement? {
        guard let frame = editor.rect, let bounds = window.rect,
              bounds.insetBy(dx:-3,dy:-3).contains(frame) else { return nil }
        var node: AXUIElement? = editor
        var container = editor
        var path = [Node]()
        while let item = node, path.count < 32 {
            guard let role = item.string("AXRole"),
                  !["AXWindow","AXSheet","AXMenu","AXDialog","AXToolbar","AXApplication","AXList","AXTable"].contains(role) else { return nil }
            let classes = Set(item.attr("AXDOMClassList") as? [String] ?? [])
            path.append(Node(role:role,subrole:item.string("AXSubrole") ?? "",classes:classes))
            if role == "AXWebArea" {
                guard let web = item.rect, accepts(path,field:frame,web:web.intersection(bounds)) else { return nil }
                return container
            }
            if !classes.isDisjoint(with:["module-composition-input","ConversationView__composition-area"]) {
                container = item
            }
            node = item.child("AXParent")
        }
        return nil
    }

    static func normalized(_ value: String, count: Int?) -> String? {
        guard value.utf8.count <= Guard.maxText, !value.utf8.contains(0) else { return nil }
        guard let count else { return value }
        if count == 0 { return "" } // Signal can expose its placeholder as AXValue.
        guard count > 0, !value.isEmpty, abs(count-value.utf16.count) <= 1 else { return nil }
        return value
    }
}

struct FieldReader {
    static func codexFrame(_ values: [Any], age: TimeInterval) -> Snapshot? {
        guard values.count == 3, let count = values[0] as? Int, (0...250_000).contains(count),
              let value = (values[1] as? String) ?? (values[1] as? NSAttributedString)?.string,
              value.utf16.count == count, CFGetTypeID(values[2] as CFTypeRef) == AXValueGetTypeID(),
              age.isFinite, age >= 0 else { return nil }
        let raw = values[2] as! AXValue
        var range = CFRange()
        guard AXValueGetType(raw) == .cfRange, AXValueGetValue(raw,.cfRange,&range) else { return nil }
        let frame = Snapshot(value:value,selection:NSRange(location:range.location,length:range.length),activityAge:age)
        return frame.valid ? frame : nil
    }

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

    static func read(_ policy: Policy, canSeeDocs: Bool, prepareElectron: Bool = false, probe: ProbeRead? = nil,
                     documentOnly: Bool = false) -> Reading {
        guard AXIsProcessTrusted() else { return .idle("Allow Accessibility for app fields") }
        guard !IsSecureEventInputEnabled() else { return .idle("Secure input · skipped") }
        guard let front = NSWorkspace.shared.frontmostApplication, let id = front.bundleIdentifier else { return .idle("Waiting for a writing app") }
        let web = Policy.browsers.contains(id)
        if documentOnly && (!web || !policy.needsScreen || !canSeeDocs) { return .idle("Waiting for the Docs browser") }
        guard (web && (policy.docs || policy.slackWeb || !policy.domains.isEmpty)) || (policy.apps[id] != nil && Guard.allowedApp(id)) else { return .idle("Waiting for a selected app") }
        let pid = front.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, documentOnly ? 0.4 : 0.12)
        // Request the accessibility tree on supported Electron hosts, without changing preferences.
        let signal = Policy.isSignal(id)
        if prepareElectron, signal || [Policy.slackID, Policy.codexID, Policy.claudeID, "com.microsoft.VSCode"].contains(id),
           app.attr("AXManualAccessibility") as? Bool != true {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        func unavailable(_ message: String, _ reason: ProbeRow.Failure) -> Reading {
            if let source = Policy.defaults[id] ?? policy.apps[id], Policy.tracksEdits(source) {
                if probe?.row.failure == nil { probe?.row.failure = reason }
                return .unavailable(pid,message)
            }
            return .idle(message)
        }
        guard let focus = app.child("AXFocusedUIElement") ?? app.child("AXFocusedWindow")?.child("AXFocusedUIElement"),
              let role = focus.string("AXRole") else { return unavailable("No focused field",.noFocus) }
        var owner: pid_t = 0
        guard AXUIElementGetPid(focus, &owner) == .success, owner == pid || web,
              !focus.protected, focus.attr("AXEnabled") as? Bool != false else { return .idle("Protected field · skipped") }
        // Check only structural markers here. The first edit can land
        // during the AX parent walk. Read text only after verifying the
        // message box and require the very same focused element below.
        let signalBlank = signal && SignalComposer.blankEditor(
            focus.attr("AXDOMClassList") as? [String] ?? [], count:focus.attr("AXNumberOfCharacters") as? Int)
        var context = id
        var source = signal ? "Signal" : Policy.defaults[id] ?? policy.apps[id] ?? ""
        if web {
            guard let window = app.child("AXFocusedWindow") else { return .idle("No focused browser window") }
            guard let (url, area) = focus.webContext(window:window,policy:policy),
                  let name = policy.webSource(url) else { return .idle("Waiting for a selected site") }
            if documentOnly && name != "Google Docs" { return .idle("Waiting for a Google Docs editor") }
            if let title = window.string("AXTitle"), title.range(of: "(?i)incognito|private browsing|private window|inprivate", options: .regularExpression) != nil {
                return .idle("Private window · skipped")
            }
            context = (url.host ?? "") + url.path
            source = name
            // Distinguish tabs of one document without adding query data to records.
            if name == "Google Docs" {
                guard let editor = Policy.googleEditor(url) else { return .idle("Couldn’t verify the Docs editor URL") }
                if let tab = editor.tab { context += "?tab=" + tab }
            }
            if name == "Google Docs", policy.vision {
                guard canSeeDocs else { return .idle("Waiting for the Google Docs check") }
                guard Policy.canvasRoles.contains(role) || ["AXTextField", "AXTextArea"].contains(role)
                    else { return .idle("Click inside the Docs editor") }
                guard let frame = window.rect, let body = visibleArea(window:frame,web:area?.rect)
                    else { return .idle("Enlarge the Docs window") }
                guard let number = windowID(pid:pid,frame:frame)
                    else { return .idle("Couldn’t match the Docs window to the screen") }
                guard front.isActive else { return .idle("The Docs browser lost focus") }
                return .document(DocumentTarget(pid:pid,windowID:number,frame:frame,area:body,context:context))
            }
        }
        let composer = signal || [Policy.codexID, Policy.slackID, Policy.claudeID].contains(id) || (web && source == "Slack")
        let native = [Policy.pagesID, Policy.notesID, Policy.textEditID].contains(id)
        let tracked = composer || native
        guard let editor = focus.editingHost(composer:composer,native:native) else {
            if source == "Google Docs" { return .idle(!policy.vision ? "Docs image recognition is off" : !canSeeDocs ? "Allow Screen Recording for Google Docs" : "Waiting for the Docs editor") }
            if ["AXTextField","AXTextArea","AXGroup","AXStaticText","AXText"].contains(role) {
                return unavailable("Waiting for an editable field",.notEditable)
            }
            return .idle("Waiting for an editable field")
        }
        var signalContainer: AXUIElement?
        if signal {
            guard let window = app.child("AXFocusedWindow"),
                  let owner = editor.child("AXWindow"), CFEqual(window,owner),
                  let container = SignalComposer.container(editor,window:window) else {
                return .idle("Signal · focus the message box")
            }
            signalContainer = container
        }
        let count = editor.attr("AXNumberOfCharacters") as? Int
        if let count, count > 250000 { return .idle("Large field · skipped") }
        let frame = id == Policy.codexID && count != nil ? editor.codexFrame() : nil
        probe?.row.reportedCount = count
        if let frame { probe?.recordDirect(frame.value) }
        guard var value = frame?.value ?? editor.textValue(count:count,composer:composer,native:native,probe:probe) else {
            return unavailable("Field does not expose its text",.noValue)
        }
        // Measure activity against the text read. Metadata queries for the
        // window and its frame can take longer than the activity window.
        let codexAge = id == Policy.codexID ? (frame?.activityAge ?? activityAge) : nil
        if signal {
            guard let stillFocused = app.child("AXFocusedUIElement"), CFEqual(focus,stillFocused) else {
                return .idle("Signal · focus changed")
            }
            guard let clean = SignalComposer.normalized(value,count:editor.attr("AXNumberOfCharacters") as? Int ?? count) else {
                return unavailable("Signal · waiting for a stable draft",.inconsistentCount)
            }
            value = clean
        }
        guard !IsSecureEventInputEnabled() else { return .idle("Secure input · skipped") }
        guard front.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return .idle("Focus moved")
        }
        // The character count and the returned value can describe two different
        // editor frames. Never treat that transient empty value as a submission.
        if tracked, value.isEmpty, let count, count > 0 { return unavailable("Waiting for the composer",.inconsistentCount) }
        let range: NSRange
        let inferred: Bool
        if let frame {
            inferred = false
            range = frame.selection
        } else if let sel = editor.selectionRange(), sel.location >= 0 && sel.location <= value.utf16.count &&
            sel.length >= 0 && sel.length <= value.utf16.count - sel.location {
            inferred = false
            range = NSRange(location:sel.location,length:sel.length)
        } else if tracked {
            // Pages and rich chat editors can expose a full value without
            // exposing a usable caret. Never treat this as a real selection.
            inferred = true
            range = NSRange(location:value.utf16.count,length:0)
        } else { return .idle("Field does not expose its caret") }
        probe?.row.fallbackCaret = inferred
        var snap = Snapshot(value:value,selection:range,inferredCaret:inferred,
                            signalStartedEmpty:signalBlank && CFEqual(focus,editor))
        guard snap.valid else { return .idle("Waiting for a stable field") }
        var key = FieldID(pid:pid,field:editor,context:context,signalContainer:signalContainer)
        if tracked, let window = editor.child("AXWindow") ?? app.child("AXFocusedWindow") {
            key.composer = ComposerLocation(window:window,role:editor.string("AXRole") ?? role,
                identifier:editor.string("AXDOMIdentifier") ?? editor.string("AXIdentifier"),bounds:editor.rect)
        }
        let age = codexAge ?? activityAge
        if tracked { snap.activityAge = age }
        probe?.row.ageMS = ProbeRow.milliseconds(age)
        return .field(key,source,snap,age < Snapshot.recentActivityWindow)
    }
}

// Observe only the currently verified editor. A notification is a hint to
// sample again. Never read the notification's value, subscribe to keys, or
// store an event stream. The regular sampler covers editors without AX events.
final class ComposerObserver {
    private var observer: AXObserver?
    private var key: FieldID?
    private var subscriptions = [String]()
    private var focusApp: AXUIElement?
    var subscriptionCount: Int { subscriptions.count }
    private var notify: (() -> Void)?
    private var valueAt = Date.distantPast
    private var selectionAt = Date.distantPast

    private func changed(_ name: CFString) {
        if CFEqual(name,kAXFocusedUIElementChangedNotification as CFString) {
            // A conversation switch is a reason to resample, never an edit.
            valueAt = .distantPast
            selectionAt = .distantPast
        }
        if CFEqual(name,kAXValueChangedNotification as CFString) { valueAt = Date() }
        if CFEqual(name,kAXSelectedTextChangedNotification as CFString) { selectionAt = Date() }
        notify?()
    }
    func consumePair(for target: FieldID, since previous: Date, at now: Date) -> Bool {
        guard key == target, valueAt >= previous, selectionAt >= previous,
              (0...0.22).contains(now.timeIntervalSince(min(valueAt,selectionAt))) else { return false }
        valueAt = .distantPast; selectionAt = .distantPast
        return true
    }
    func watch(_ target: FieldID, onChange: @escaping () -> Void) {
        if key == target { return }
        stop()
        key = target
        var created: AXObserver?
        guard AXObserverCreate(target.pid, { _,_,name,ptr in
            guard let ptr else { return }
            Unmanaged<ComposerObserver>.fromOpaque(ptr).takeUnretainedValue().changed(name)
        },&created) == .success, let created else { return }
        // Some rich editors move the selection without posting a value event.
        // Neither notification carries text into the recorder.
        subscriptions = [kAXValueChangedNotification,kAXSelectedTextChangedNotification].filter {
            AXObserverAddNotification(created,target.field,$0 as CFString,
                                      Unmanaged.passUnretained(self).toOpaque()) == .success
        }
        // A switch between Signal chats doesn't activate a new application.
        // Ask for a fresh, fully verified read before the next polling tick.
        // This subscription lives only as long as the verified editor.
        if Policy.isSignal(target.context), target.signalContainer != nil {
            let app = AXUIElementCreateApplication(target.pid)
            if AXObserverAddNotification(created,app,kAXFocusedUIElementChangedNotification as CFString,
                                         Unmanaged.passUnretained(self).toOpaque()) == .success {
                focusApp = app
            }
        }
        guard !subscriptions.isEmpty || focusApp != nil else { return }
        notify = onChange
        observer = created
        CFRunLoopAddSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(created),.commonModes)
    }
    func stop() {
        notify = nil
        valueAt = .distantPast; selectionAt = .distantPast
        if let observer, let key {
            CFRunLoopRemoveSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(observer),.commonModes)
            for name in subscriptions {
                AXObserverRemoveNotification(observer,key.field,name as CFString)
            }
            if let focusApp {
                AXObserverRemoveNotification(observer,focusApp,kAXFocusedUIElementChangedNotification as CFString)
            }
        }
        focusApp = nil
        subscriptions = []
        observer = nil
        key = nil
    }
    deinit { stop() }
}

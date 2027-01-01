import AppKit
import ApplicationServices
import Carbon

struct ClaudeFrame {
    let status: String
    var route: String? = nil
    var exchanges: [ClaudeExchange] = []
    var preview: String? = nil
}

// A chat can display a checkpoint and later collapse it, or leave it
// above the final reply. Only two matching reads form a stable checkpoint.
// Mid-word and mid-paragraph stream prefixes never become extra steps.
struct ClaudeUpdates {
    private var previous: String?
    private var stable = [String]()
    private var size = 0
    mutating func observe(_ text: String) {
        guard AssistantTimeline.allowed(text) else { previous = nil; return }
        defer { previous = text }
        guard previous == text, stable.last != text, stable.count < 128,
              size + text.utf8.count <= AssistantTimeline.limit else { return }
        stable.append(text)
        size += text.utf8.count
    }
    func completed(_ pair: ClaudeExchange) -> ClaudeExchange {
        guard !stable.isEmpty else { return pair }
        var prefix = ""
        var updates = AssistantTimeline()
        for (text,next) in zip(stable,stable.dropFirst()+[pair.answer]) {
            guard text != next, !text.hasPrefix(next) else { continue }
            let boundary = text + "\n\n"
            if next.hasPrefix(text) && !next.hasPrefix(boundary) { continue }
            let part = text.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)) : text
            let key = AssistantTimeline.key(part)
            let answer = AssistantTimeline.key(pair.answer)
            // A temporary rendering that became a longer paragraph or a
            // differently spaced version of the final text is not a step.
            if !key.isEmpty && !answer.hasSuffix(key) &&
                (next.hasPrefix(boundary) || !answer.contains(key)) {
                updates.observe([part])
            }
            prefix = next.hasPrefix(boundary) ? boundary : ""
        }
        let body = pair.answer.hasPrefix(prefix) ? String(pair.answer.dropFirst(prefix.count)) : pair.answer
        guard AssistantTimeline.allowed(body), let messages = updates.updates(before:body),
              AssistantTimeline.valid(messages) else { return pair }
        let joined = messages.joined(separator:"\n\n") + "\n\n" + body
        guard (prefix.isEmpty || joined.hasSuffix(pair.answer)),
              joined.utf8.count <= Guard.maxText, !Guard.suspect(joined) else { return pair }
        return ClaudeExchange(index:pair.index,prompt:pair.prompt,answer:body,progress:messages)
    }
}

// One cursor per run. A resume observes a fresh boundary, including any
// exchanges completed while paused. A manual request names exactly one route.
struct ClaudeCursor {
    private var boundaries = [String: Int]()
    private var pending: (route: String, exchanges: [ClaudeExchange])?
    private var newPage: (window: AXUIElement, time: Date)?
    private var active: (route: String, index: Int, prompt: String, updates: ClaudeUpdates)?

    private mutating func stage(_ sample: ClaudeExchange?, route: String) -> String? {
        guard let sample else { return nil }
        if active?.route != route || active?.index != sample.index || active?.prompt != sample.prompt {
            active = (route, sample.index, sample.prompt, ClaudeUpdates())
        }
        active?.updates.observe(sample.answer)
        // Claude can replace one public block with the next while the turn
        // is still running. Keep earlier stable blocks in the live preview.
        return active?.updates.completed(sample).fullText ?? sample.answer
    }

    mutating func openedNewChat(in window: AXUIElement) {
        active = nil
        newPage = (window, Date())
        pending = nil
    }

    mutating func read<N: ChatHierarchy>(page: N, window: AXUIElement, route: String,
                                         importRoute: String?) throws -> ClaudeFrame where N.Child == N {
        if let importRoute, importRoute != route { throw ClaudeReadIssue.changed }
        if active?.route != route { active = nil }
        var probe = ClaudeConversation<N>()
        let count: Int
        do { count = try probe.transcript(page: page, route: route, after: nil).0 }
        catch ClaudeReadIssue.rowsMissing {
            if importRoute == nil, boundaries[route] == nil, let newPage,
               CFEqual(newPage.window,window), Date().timeIntervalSince(newPage.time) < 10,
               probe.observedFirstTurn {
                boundaries[route] = 0
            }
            return ClaudeFrame(status: probe.observedFirstTurn || probe.generating ?
                ClaudeReadIssue.streaming.rawValue : ClaudeReadIssue.rowsMissing.rawValue, route: route)
        }
        let firstSend = newPage.map {
            CFEqual($0.window, window) && Date().timeIntervalSince($0.time) < 10 &&
                (count == 1 || (count == 2 && probe.generating))
        } ?? false
        newPage = nil
        if boundaries[route] == nil {
            // Never pull in a conversation that was simply opened. Even an
            // unfinished first prompt predating this run belongs to history.
            boundaries[route] = firstSend ? 0 : count + count % 2
        }
        guard let boundary = boundaries[route] else { throw ClaudeReadIssue.changed }
        let start = importRoute == nil ? boundary : 0
        if importRoute == nil && (start >= count || count % 2 != 0 || probe.generating) {
            pending = nil
            let sample = probe.generating ? probe.liveUpdate(page:page,route:route,after:start,count:count) : nil
            if count % 2 == 1 && active?.index != count { active = nil }
            return ClaudeFrame(status: count.isMultiple(of: 2) && !probe.generating ?
                "Watching for new messages." : ClaudeReadIssue.streaming.rawValue, route: route,
                preview:stage(sample,route:route))
        }
        var reader = ClaudeConversation<N>()
        let end: Int
        let pairs: [ClaudeExchange]
        do { (end, pairs) = try reader.transcript(page: page, route: route, after: start) }
        catch let issue as ClaudeReadIssue {
            if importRoute == nil && (issue == .streaming || issue == .speaker || issue == .shape),
               let sample = probe.liveUpdate(page:page,route:route,after:start,count:count) {
                pending = nil
                return ClaudeFrame(status:ClaudeReadIssue.streaming.rawValue,route:route,preview:stage(sample,route:route))
            }
            #if WRITE_AGENT_CHECK
            return ClaudeFrame(status: issue.rawValue + " " + reader.lastShape, route: route)
            #else
            throw issue
            #endif
        }
        guard count == end else { throw ClaudeReadIssue.changed }
        if importRoute == nil, pending?.route != route || pending?.exchanges != pairs {
            pending = (route, pairs)
            return ClaudeFrame(status: "Checking the completed reply…", route: route)
        }
        boundaries[route] = end
        pending = nil
        let complete = pairs.map { pair -> ClaudeExchange in
            guard let active, active.route == route, pair.index == active.index, pair.prompt == active.prompt else { return pair }
            return active.updates.completed(pair)
        }
        active = nil
        return ClaudeFrame(status: "Watching for new messages.", route: route, exchanges: complete)
    }
}

// The desktop accessibility tree can present the address in display form
// (claude.ai/chat/...) without a scheme. Only the exact Claude host with a
// /new or /chat/<id> path is eligible. Never infer a route from a title.
struct ClaudeAddress {
    static func verified(_ raw: URL) -> URL? {
        var value = raw
        if raw.scheme == nil {
            let display = raw.relativeString
            guard display.hasPrefix("claude.ai/") || display.hasPrefix("www.claude.ai/"),
                  let full = URL(string: "https://" + display) else { return nil }
            value = full
        }
        guard ["https", "claude", "app"].contains(value.scheme?.lowercased() ?? ""),
              ["claude.ai", "www.claude.ai"].contains(value.host?.lowercased() ?? ""),
              value.user == nil, value.password == nil, value.port == nil || value.port == 443,
              let components = URLComponents(url: value, resolvingAgainstBaseURL: false),
              components.fragment?.isEmpty != false else { return nil }
        let path = components.percentEncodedPath
        guard path == "/new" || path == "/new/" ||
                path.range(of: #"^/chat/[A-Za-z0-9_-]{1,128}/?$"#, options: .regularExpression) != nil else { return nil }
        return URL(string: "https://claude.ai" + path)
    }
}

private struct ClaudeNode: ChatHierarchy {
    let identity: AXUIElement
    let window: AXUIElement
    var parentInChat: Self? { identity.parentInChat.map { Self(identity: $0, window: window) } }
    var childrenInChat: [Self]? {
        var children = identity.childrenInChat
        if let role = identity.string("AXRole"), role == "AXTable" ||
            (children?.isEmpty != false && ["AXList","AXRow","AXListItem","AXOutline"].contains(role)) {
            // A content list may expose rows independently of AXChildren.
            if let rows = identity.attr("AXRows") as? [AXUIElement], !rows.isEmpty { children = rows }
        }
        return children?.map { Self(identity: $0, window: window) }
    }
    var chatBounds: CGRect? { identity.rect }
    var rawURL: URL? {
        identity.url("AXURL") ?? identity.url("AXDocument") ?? window.url("AXDocument")
    }
    var pageURL: URL? { rawURL.flatMap(ClaudeAddress.verified) }
    var traits: ChatTraits? {
        guard var info = identity.traits else { return nil }
        // Electron reports AXExpanded=false even on mounted structural
        // wrappers. Keep disclosure controls, hidden and secure nodes excluded.
        if ["AXWebArea", "AXGroup", "AXScrollArea", "AXGenericElement", "AXSection", "AXToolbar",
            "AXHeading", "AXStaticText", "AXButton", "AXCheckBox", "AXToggleButton", "AXList", "AXListItem",
            "AXListMarker", "AXTable", "AXRow", "AXCell", "AXParagraph", "AXBlockQuote", "AXCode",
            "AXPreformattedText", "AXLink", "AXText", "AXMath", "AXContentList"].contains(info.role) {
            info.collapsed = false
        }
        return info
    }
    func chatLabel() -> String {
        for attribute in ["AXDescription","AXTitle","AXHelp"] {
            if let label = identity.string(attribute), !label.isEmpty { return label }
        }
        if let role = identity.string("AXRole"), ["AXGroup","AXListItem","AXToolbar"].contains(role),
           let value = identity.string("AXValue"), value.utf8.count <= 80,
           value.lowercased().hasPrefix("message ") || value.lowercased() == "chat messages" {
            return value
        }
        return ""
    }
    func chatValue() -> String? { identity.chatValue() }
}

// No keyboard event is required. Inspect only the current Claude window and
// the numbered conversation it exposes. Never navigate or open another chat.
actor ClaudeTranscript {
    private var cursor = ClaudeCursor()
    private var prepared: pid_t?
    private func currentWindow(_ app: AXUIElement) -> AXUIElement? {
        if let window = app.child("AXFocusedWindow") ?? app.child("AXMainWindow") { return window }
        guard let windows = app.attr("AXWindows") as? [AXUIElement], windows.count == 1 else { return nil }
        return windows[0]
    }
    private func page(in window: AXUIElement, app: AXUIElement) -> AXUIElement? {
        if let focus = app.child("AXFocusedUIElement"),
           let owner = focus.child("AXWindow"), CFEqual(owner, window) {
            let editor = ClaudeNode(identity: focus, window: window)
            if editor.traits?.role == "AXWebArea" { return focus }
            if let page = ClaudeConversation<ClaudeNode>.page(of: editor) { return page.identity }
        }
        var budget = 80
        var pages = [AXUIElement]()
        func visit(_ node: AXUIElement, depth: Int) {
            budget -= 1
            guard depth > 0, budget >= 0, !Task.isCancelled,
                  let info = ClaudeNode(identity: node, window: window).traits, !ddReplyExcluded(info) else { return }
            if info.role == "AXWebArea" {
                pages.append(node)
                return
            }
            guard ["AXWindow", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXGenericElement", "AXLayoutArea", "AXLayoutItem", "AXUnknown", "AXSection", "AXWebApplication"].contains(info.role),
                  let children = node.childrenInChat, children.count <= 32 else { return }
            for child in children { visit(child, depth: depth - 1) }
        }
        visit(window, depth: 12)
        return budget >= 0 && pages.count == 1 ? pages.first : nil
    }

    func poll(importRoute: String?) -> ClaudeFrame {
        var route: String?
        do {
            guard !Task.isCancelled, AXIsProcessTrusted(), !IsSecureEventInputEnabled() else {
                throw ClaudeReadIssue.access
            }
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: Policy.claudeID)
            guard apps.count == 1, let process = apps.first else { throw ClaudeReadIssue.window }
            let app = AXUIElementCreateApplication(process.processIdentifier)
            AXUIElementSetMessagingTimeout(app, 0.15)
            if prepared != process.processIdentifier {
                AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                prepared = process.processIdentifier
            }
            guard let window = currentWindow(app), let info = window.traits, !ddReplyExcluded(info),
                  info.role == "AXWindow", window.child("AXSheet") == nil else { throw ClaudeReadIssue.window }
            guard let web = page(in: window, app: app) else {
                return ClaudeFrame(status: "Can’t locate a single Claude conversation pane. Focus the reply box.")
            }
            let page = ClaudeNode(identity: web, window: window)
            guard let address = page.rawURL else { return ClaudeFrame(status: "Claude hasn’t exposed the chat address.") }
            guard let url = ClaudeAddress.verified(address) else {
                let host = ["claude.ai","www.claude.ai"].contains(address.host?.lowercased() ?? "")
                let kind = address.scheme == nil ? "missing scheme" : (host ? "unsupported route" : "unverified origin")
                return ClaudeFrame(status: "Open a standard chat in Claude (\(kind)).")
            }
            if url.path == "/new", importRoute == nil {
                cursor.openedNewChat(in: window)
                return ClaudeFrame(status: "Ready for a new Claude chat.")
            }
            guard let chat = ChatBaseline.route(url) else {
                throw ClaudeReadIssue.page
            }
            route = chat
            var next = cursor
            let frame = try next.read(page: page, window: window, route: chat, importRoute: importRoute)
            guard !Task.isCancelled, !IsSecureEventInputEnabled(), AXIsProcessTrusted(),
                  !process.isTerminated, let active = currentWindow(app), CFEqual(active, window),
                  page.pageURL == url, let mounted = self.page(in: active, app: app),
                  CFEqual(mounted, web) else { throw ClaudeReadIssue.changed }
            cursor = next
            return frame
        } catch let issue as ClaudeReadIssue {
            return ClaudeFrame(status: issue.rawValue, route: issue == .changed ? nil : route)
        } catch {
            return ClaudeFrame(status: ClaudeReadIssue.changed.rawValue)
        }
    }
}

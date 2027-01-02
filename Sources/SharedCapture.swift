import AppKit
import Carbon

// Session IDs are local. Client window names, conversation IDs and message IDs
// are only used to pin the foreground view and never enter the project.
enum SharedSource: String, CaseIterable, Codable {
    case signal = "Signal", slack = "Slack", docs = "Google Docs", call = "Call transcript"
    func offered(by p: Policy) -> Bool {
        switch self {
        case .signal: return p.apps.keys.contains(where: Policy.isSignal)
        case .slack: return p.apps[Policy.slackID] != nil || p.slackWeb
        case .docs: return p.docs
        case .call: return p.manualAudio == true
        }
    }
    func allows(_ bundle: String, policy: Policy) -> Bool {
        guard offered(by:policy) else { return false }
        switch self {
        case .signal: return Policy.isSignal(bundle) && policy.apps[bundle] != nil
        case .slack: return (bundle == Policy.slackID && policy.apps[bundle] != nil) ||
                            (policy.slackWeb && Policy.browsers.contains(bundle))
        case .docs: return policy.needsScreen && Policy.browsers.contains(bundle)
        case .call: return false
        }
    }
}

struct SharedOrigin: Codable, Equatable {
    enum Via: String, Codable { case timeline = "visible_message", ocr = "visible_document_change", paste = "manual_excerpt" }
    let session: UUID
    let via: Via
    func valid(source: String) -> Bool {
        guard let s = SharedSource(rawValue:source) else { return false }
        switch via {
        case .timeline: return s == .signal || s == .slack
        case .ocr: return s == .docs
        case .paste: return true
        }
    }
    var label: String {
        switch via {
        case .timeline: return "Shared message"
        case .ocr: return "Shared OCR estimate"
        case .paste: return "Shared excerpt"
        }
    }
    func entry(_ source: SharedSource, _ text: String, at date: Date) -> Entry {
        Entry(id:UUID(),source:source.rawValue,method:.shared,startedAt:date,updatedAt:date,
              fragments:[text],shared:self)
    }
}

// The DOM key, when available, distinguishes consecutive identical messages.
// It is never exported. If a view loses all overlap, start a fresh baseline
// instead of treating a scroll into unrelated history as incoming messages.
struct SharedRow: Equatable {
    let key: String
    let text: String
}

struct SharedTimeline {
    let includeVisible: Bool
    private var previous: [SharedRow]?
    private var seen = Set<String>()
    init(includeVisible: Bool) { self.includeVisible = includeVisible }
    mutating func advance(_ rows: [SharedRow], scrolling: Bool) -> [String] {
        guard !rows.isEmpty else { return [] }
        let old = previous
        previous = rows
        let existing = seen
        for row in rows where !row.key.isEmpty { seen.insert(row.key) }
        if seen.count > 4096 { seen = Set(rows.map(\.key).filter { !$0.isEmpty }) }
        guard !scrolling else { return [] }
        let suffix: ArraySlice<SharedRow>
        if let old {
            let overlap = stride(from:min(old.count,rows.count), through:1, by:-1)
                .first { old.suffix($0).elementsEqual(rows.prefix($0)) }
            guard let overlap else { return [] }
            suffix = rows.dropFirst(overlap)
        } else {
            guard includeVisible else { return [] }
            suffix = rows[...]
        }
        return suffix.filter { $0.key.isEmpty || !existing.contains($0.key) }.map(\.text)
    }
}

// Reuse the already-authorized, verified Docs crop. Wait for a repeat
// observation before accepting insertions, even if nobody typed on this Mac.
struct SharedPage {
    private var baseline: Page?
    private var pending: Page?
    private var initialized = false
    let includeVisible: Bool
    init(includeVisible: Bool) { self.includeVisible = includeVisible }
    mutating func advance(_ page: Page, scroll: TimeInterval) -> String? {
        if scroll < 0.9 {
            initialized = true; baseline = nil; pending = nil
            return nil
        }
        let current = Page(lines:page.lines)
        guard pending?.string == current.string else { pending = current; return nil }
        let prior = baseline
        baseline = current
        if !initialized {
            initialized = true
            return includeVisible && !current.lines.isEmpty ? current.string : nil
        }
        guard let prior, prior.string != current.string else { return nil }
        return prior.insertion(to:current)
    }
}

struct SharedTarget: Equatable {
    let pid: pid_t
    let window: CGWindowID
    let route: String
    let header: String
    var headerIdentity: CFHashCode? = nil
}

struct SharedSnapshot {
    let target: SharedTarget
    let messages: [SharedRow]
    let scrolling: Bool
}

final class SharedSession {
    let id = UUID()
    let source: SharedSource
    let project: UUID
    let expires: Date
    var pinned: SharedTarget?
    var document: DocumentTarget?
    var timeline: SharedTimeline
    var page: SharedPage
    var next = Date.distantPast
    var task: Task<Void,Never>?
    var count = 0
    var started: Bool { document != nil || pinned != nil }
    init(_ source: SharedSource, project: UUID, includeVisible: Bool) {
        self.source = source
        self.project = project
        self.expires = Date().addingTimeInterval(120)
        timeline = SharedTimeline(includeVisible:includeVisible)
        page = SharedPage(includeVisible:includeVisible)
    }
}

// Read only exposed message bodies under the selected foreground timeline.
// A chat list, search result, thread sidebar or composer is never a timeline.
enum SharedReader {
    private static let omit = ["sidebar","channel_sidebar","composer","composition","search","toolbar","attachment",
        "popover","dialog","quote","reaction","view-once","viewonce","password","threads_flexpane","secondary_view",
        "message_attachment","unfurl","notification","profile","tooltip","metadata","message__author"]
    private static let slackText: Set<String> = ["c-message_kit__text","c-message_kit__blocks","c-message__message_blocks","p-rich_text_block","p-rich_text_section"]
    private static let slackHeaders: Set<String> = ["p-view_header__channel_title","p-view_header__channel_title_text","p-view_header__channel_title_container"]
    private static func classes(_ n: AXUIElement) -> Set<String> {
        Set(n.attr("AXDOMClassList") as? [String] ?? [])
    }
    private static func children(_ n: AXUIElement) -> [AXUIElement] {
        (n.attr("AXChildren") as? [AXUIElement]) ?? []
    }
    static func messageText(_ parts: [String], signal: Bool) -> String? {
        let body = parts.filter { part in
            let s = part.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !s.isEmpty else { return false }
            if signal && (s.hasPrefix("\u{2068}") && s.hasSuffix("\u{2069}") ||
                s.range(of:#"(?i)^(?:\d{1,2}:\d{2}(?:\s?[ap]m)?|\d+[smhd]|just now|edited)$"#,options:.regularExpression) != nil) { return false }
            return true
        }.joined(separator:" ").trimmingCharacters(in:.whitespacesAndNewlines)
        return AssistantTimeline.allowed(body) ? body : nil
    }
    private static func signalButton(_ n: AXUIElement) -> String? {
        guard n.string("AXRole") == "AXButton" else { return nil }
        let name = [n.string("AXDescription"), n.string("AXTitle")].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        // Signal exposes the conversation header as an isolated title button.
        // Reject time-limited chats when the title includes an expiry.
        guard name.hasPrefix("\u{2068}"), name.hasSuffix("\u{2069}"), name.count <= 256 else { return nil }
        return name
    }
    private static func text(_ el: AXUIElement) -> String? {
        for attr in ["AXValue","AXTitle","AXDescription"] {
            if let value = el.string(attr), !value.isEmpty { return value }
        }
        return nil
    }
    private static func pane(_ window: AXUIElement, signal: Bool) -> (AXUIElement,AXUIElement,String)? {
        var queue = [window], cursor = 0
        var header: AXUIElement?, title: String?, list: AXUIElement?
        while cursor < queue.count && cursor < 500 && !Task.isCancelled {
            let item = queue[cursor]; cursor += 1
            guard let role = item.string("AXRole"),
                  !["AXTable","AXGrid","AXSheet","AXMenu","AXTextArea","AXTextField","AXStaticText","AXRow","AXImage"].contains(role) else { continue }
            let css = classes(item)
            if css.contains(where:{ v in omit.contains(where:v.lowercased().contains) }) { continue }
            let listRole = role == "AXList" || role == "AXContentList"
            let slackMessages = !signal && listRole && (text(item) ?? "").lowercased().hasPrefix("messages in ")
            if slackMessages || signal && (css.contains("module-timeline__messages") || listRole) ||
                !signal && !css.isDisjoint(with:["p-message_pane","c-message_list","p-message_pane__messages","p-message_pane__foreword_and_history"]) {
                if list != nil { return nil }
                list = item
                continue
            }
            if signal, let name = signalButton(item) {
                guard header == nil else { return nil }
                header = item; title = name
                continue
            }
            if !signal && !css.isDisjoint(with:slackHeaders) {
                guard header == nil else { return nil }
                header = item
                title = ([item] + children(item)).compactMap(text).first { !$0.isEmpty }
                continue
            }
            if role == "AXButton" || role == "AXPopUpButton" || role == "AXLink" { continue }
            queue.append(contentsOf:children(item).prefix(90))
        }
        // Slack can flatten the channel header into a named message list.
        if !signal, let list, let name = text(list), name.lowercased().hasPrefix("messages in "),
           name.count <= 256, header == nil { return (list,list,name) }
        guard cursor == queue.count, let list, let header, let title, !title.isEmpty, title.count <= 256,
              let headRect = header.rect, let listRect = list.rect, headRect.midY < listRect.midY,
              headRect.midX >= listRect.minX - 10, headRect.midX <= listRect.maxX + 10 else { return nil }
        return (header,list,title)
    }
    private static func rows(_ pane: AXUIElement, signal: Bool, in bounds: CGRect) -> [SharedRow]? {
        var visits = 0, result = [(CGFloat,SharedRow)]()
        let clip = bounds.intersection(pane.rect ?? .null)
        guard !clip.isNull else { return nil }
        func visit(_ item: AXUIElement, _ depth: Int, _ parentKey: String) {
            visits += 1
            guard visits <= 1300, depth < 32, !Task.isCancelled,
                  let role = item.string("AXRole"),
                  !["AXTextArea","AXTextField","AXTable","AXMenu","AXToolbar","AXDialog","AXSheet","AXImage","AXButton","AXPopUpButton","AXStaticText"].contains(role) else { return }
            if let frame = item.rect, !clip.intersects(frame) { return }
            let css = classes(item)
            if css.contains(where:{ v in omit.contains(where:v.lowercased().contains) }) { return }
            let rowID = css.contains("c-virtual_list__item") || css.contains("module-message") || role == "AXRow"
            let key = rowID ? (item.string("AXDOMIdentifier").flatMap { !$0.isEmpty && $0.count < 128 ? $0 : nil } ?? "") : parentKey
            let isBody = signal ? role == "AXRow" || css.contains("module-message") : !css.isDisjoint(with:slackText)
            guard isBody else {
                for child in children(item).suffix(100) { visit(child,depth+1,key) }
                return
            }
            var parts = [String](), hasReply = false, skipped = false
            func collect(_ node: AXUIElement, _ d: Int) {
                visits += 1
                guard visits <= 1300, !Task.isCancelled, d < 18, !skipped, let role = node.string("AXRole") else { return }
                let tags = classes(node)
                if tags.contains(where:{ $0.lowercased().contains("view-once") || $0.contains("--expired") }) { skipped = true; return }
                if tags.contains(where:{ v in omit.contains(where:v.lowercased().contains) }) { return }
                if role == "AXButton" {
                    if signal, text(node) == "Reply to Message" { hasReply = true }
                    return
                }
                if ["AXTextArea","AXTextField","AXImage","AXPopUpButton","AXMenu","AXToolbar"].contains(role) { return }
                if role == "AXStaticText" {
                    guard let frame = node.rect, clip.insetBy(dx:-2,dy:-2).contains(frame),
                          node.attr("AXProtectedContent") as? Bool != true,
                          let value = text(node), !value.isEmpty else { return }
                    parts.append(value)
                    return
                }
                for child in children(node).prefix(100) { collect(child,d+1) }
            }
            collect(item,0)
            guard !skipped, !signal || hasReply || css.contains("module-message"),
                  let body = messageText(parts,signal:signal), let y = item.rect?.minY else { return }
            result.append((y,SharedRow(key:key,text:body)))
        }
        visit(pane,0,"")
        guard visits <= 1300, result.count <= 100, !Task.isCancelled else { return nil }
        return result.sorted { $0.0 < $1.0 }.map(\.1)
    }

    static func read(_ source: SharedSource, policy: Policy, pid: pid_t, expected: SharedTarget?, onlyTitle: String? = nil) -> SharedSnapshot? {
        guard source == .signal || source == .slack, AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let front = NSWorkspace.shared.frontmostApplication, let bundle = front.bundleIdentifier,
              front.processIdentifier == pid, source.allows(bundle,policy:policy), front.isActive else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.1)
        guard let win = app.child("AXFocusedWindow"), let rect = win.rect,
              let id = FieldReader.windowID(pid:pid,frame:rect), win.attr("AXMinimized") as? Bool != true else { return nil }
        func route() -> String? {
            if Policy.browsers.contains(bundle) {
                guard let focus = app.child("AXFocusedUIElement"),
                      let (url,_) = focus.webContext(window:win,policy:policy),
                      policy.webSource(url) == "Slack",
                      url.path.range(of:#"^/client/[A-Za-z0-9]+/[CDG][A-Za-z0-9]+/?$"#,options:.regularExpression) != nil,
                      (win.string("AXTitle") ?? "").range(of:"(?i)incognito|private browsing|private window|inprivate",options:.regularExpression) == nil
                else { return nil }
                return url.path
            }
            return source == .signal ? bundle : win.string("AXTitle")
        }
        let signal = source == .signal
        guard let path = route(), !path.isEmpty, let (header,list,name) = pane(win,signal:signal) else { return nil }
        if let onlyTitle, !titleMatches(name,expected:onlyTitle) { return nil }
        let target = SharedTarget(pid:pid,window:id,route:path,header:name,headerIdentity:CFHash(header))
        guard expected == nil || expected == target, !Task.isCancelled,
              let items = rows(list,signal:signal,in:rect), !items.isEmpty, front.isActive,
              !IsSecureEventInputEnabled(), app.child("AXFocusedWindow").map({ CFEqual($0,win) }) == true,
              route() == path, let (after,afterList,afterName) = pane(win,signal:signal),
              CFEqual(header,after), CFEqual(list,afterList), afterName == name, front.isActive else { return nil }
        return SharedSnapshot(target:target,messages:items,scrolling:FieldReader.scrollAge < 0.65)
    }
}

// A separate one-shot diagnostic. The report contains counts only.
// Verify the user's expected destination before reading the timeline or canvas.
extension SharedReader {
    static func titleMatches(_ actual: String, expected: String) -> Bool {
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"\u{2068}\u{2069}"))
        let name = actual.trimmingCharacters(in:trim)
        let wanted = expected.trimmingCharacters(in:trim)
        return !wanted.isEmpty && (name == wanted || name == "Messages in " + wanted)
    }
    static func docMatches(_ target: DocumentTarget, link: String) -> Bool {
        guard let url = URL(string:link), let wanted = Policy.googleEditor(url),
              let actual = URL(string:"https://" + target.context), let seen = Policy.googleEditor(actual)
            else { return false }
        return wanted.id == seen.id && (wanted.tab == nil || wanted.tab == seen.tab)
    }

    static func checkView(_ source: SharedSource, expected: String, policy: Policy) async -> String {
        guard !Task.isCancelled, let front = NSWorkspace.shared.frontmostApplication,
              let bundle = front.bundleIdentifier, source.allows(bundle,policy:policy)
        else { return "The selected app wasn’t in front. Nothing saved." }
        if source == .docs {
            guard let url = URL(string:expected), Policy.googleEditor(url) != nil else {
                return "Enter the full Google Docs editor link, including the tab. Nothing saved."
            }
            // A cold browser may need more than one AX poll to attach its
            // focused iframe. Never retry a mismatch or change windows.
            var reading = FieldReader.read(policy,canSeeDocs:true,documentOnly:true)
            for _ in 0..<2 {
                guard case .idle(let reason) = reading, ["No focused field","Waiting for a selected site",
                    "No focused browser window"].contains(reason) else { break }
                try? await Task.sleep(for:.milliseconds(220))
                guard !Task.isCancelled, front.isActive else { return "Check stopped. Nothing saved." }
                reading = FieldReader.read(policy,canSeeDocs:true,documentOnly:true)
            }
            if case .idle(let reason) = reading { return reason + ". Nothing saved." }
            guard let target = reading.documentTarget, target.pid == front.processIdentifier,
                  docMatches(target,link:expected) else { return "The Doc or tab didn’t match the link. Nothing saved." }
            guard !Task.isCancelled, let image = try? await LocalVision.sample(target,policy:policy),
                  !Task.isCancelled else { return "Verified the Doc but couldn’t sample its window. Nothing saved." }
            let result = LocalVision.read(image.image)
            if let issue = result.failure { return "Verified the Doc. OCR failed · " + issue.label + ". Nothing saved." }
            guard let page = result.page, !page.lines.isEmpty else { return "Verified the Doc but no readable text was visible. Nothing saved." }
            return "Verified the Doc. OCR read \(page.lines.count) lines and \(page.string.count) characters. Nothing saved."
        }
        guard let frame = read(source,policy:policy,pid:front.processIdentifier,expected:nil,onlyTitle:expected) else {
            return "Couldn’t verify a readable conversation with that title. Nothing saved."
        }
        var timeline = SharedTimeline(includeVisible:true)
        let text = timeline.advance(frame.messages,scrolling:false)
        return "Verified \(source.rawValue). Read \(text.count) message bodies and \(text.reduce(0) { $0 + $1.count }) characters. Nothing saved."
    }
}

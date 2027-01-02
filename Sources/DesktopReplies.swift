import AppKit
import ApplicationServices
import Carbon

// Only these codes are written to the per-project diagnostic. The scan, UI
// identities, navigation context and unstable text never go to disk.
enum DesktopReplyStatus: String, Codable {
    case noBaseline, waiting, noPage, changed, limit, noPrompt, noAnswer, noFinish
    case notFocused, noAncestry, noPane, unsafePage, noText, unsaved
    case noVisibleBaseline, noVisiblePane, noVisibleText, attached
    case noColumn, noAlignedPane, paneLimit, partialPrompt, verifyingPrompt
    case awaitingEcho, disconnected
    case streaming, ambiguous, checking, rejected, saved, session, expired, left
    var label: String {
        switch self {
        case .noBaseline: return "No chat baseline before send"
        case .awaitingEcho: return "Waiting for a new turn in this chat"
        case .disconnected: return "Waiting for the conversation to load"
        case .waiting: return "Waiting for the submitted prompt"
        case .noPage: return "Chat area unavailable"
        case .notFocused: return "Waiting for the chat input to regain focus"
        case .noVisibleBaseline: return "No verified visible pane before send"
        case .noVisiblePane: return "The visible conversation moved or could not be verified"
        case .noVisibleText: return "No new text in the visible conversation"
        case .noColumn: return "Couldn’t verify the chat input’s position"
        case .noAlignedPane: return "Couldn’t find a message pane above the input"
        case .paneLimit: return "Conversation layout check reached its limit"
        case .partialPrompt: return "Only part of this prompt was captured"
        case .verifyingPrompt: return "Checking a partial draft against the sent message"
        case .attached: return "Reply added in review"
        case .noText: return "No new message text exposed by the app"
        case .unsaved: return "Reply matched but could not be added to this prompt"
        case .noAncestry: return "Couldn’t trace the chat input to its window"
        case .noPane: return "Couldn’t locate a conversation beside the input"
        case .unsafePage: return "Outside a supported chat page"
        case .changed: return "Chat changed before a match"
        case .limit: return "Chat exceeded the scan limit"
        case .noPrompt: return "Submitted prompt not located"
        case .noAnswer: return "Waiting for an answer"
        case .noFinish: return "No completion controls found"
        case .streaming: return "Response in progress"
        case .ambiguous: return "Couldn’t isolate the final answer"
        case .checking: return "Checking that the reply has finished"
        case .rejected: return "Sensitive, truncated or oversized reply skipped"
        case .saved: return "Visible reply saved"
        case .session: return "Reply saved from a local session"
        case .expired: return "Reply match timed out"
        case .left: return "Chat lost focus before a match"
        }
    }
}

// Keep only a short sequence of fixed codes so the next prompt cannot
// erase the reason the preceding attempt missed. No content or identifiers.
struct DesktopReplyHistory: Codable, Equatable {
    private(set) var turns: [[DesktopReplyStatus]] = []
    mutating func record(_ code: DesktopReplyStatus, newTurn: Bool) {
        if newTurn || turns.isEmpty {
            turns = Array(turns.suffix(3))
            turns.append([])
        }
        let index = turns.count - 1
        guard turns[index].last != code else { return }
        turns[index].append(code)
        if turns[index].count > 12 { turns[index].remove(at:1) }
    }
    static func read(_ url: URL) -> Self {
        guard let info = try? url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink == false,
              let size = info.fileSize, size <= 2048,
              let data = try? Data(contentsOf:url),
              let saved = try? JSONDecoder().decode(Self.self,from:data),
              saved.turns.count <= 4, saved.turns.allSatisfy({ (1...12).contains($0.count) }) else { return Self() }
        return saved
    }
}

// A bounded slice of the accessibility tree near a verified composer.
// Synthetic elements use the same walker as the app.
protocol ChatElement {
    associatedtype Child: ChatElement
    var identity: AXUIElement { get }
    var traits: ChatTraits? { get }
    var childrenInChat: [Child]? { get }
    func chatLabel() -> String
    func chatValue() -> String?
}
struct ChatTraits {
    let role: String
    var subrole: String = ""
    var hidden = false
    var protected = false
    var editable = false
    var collapsed = false
}
extension AXUIElement: ChatElement {
    var identity: AXUIElement { self }
    var traits: ChatTraits? {
        let keys = ["AXRole","AXSubrole","AXHidden","AXProtectedContent","AXSecure","AXEditable","AXExpanded"]
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(self,keys as CFArray,[],&result) == .success,
              let values = result as? [Any], values.count == keys.count,
              let role = values[0] as? String else { return nil }
        return ChatTraits(role:role, subrole:values[1] as? String ?? "",
                          hidden:values[2] as? Bool == true,
                          protected:values[3] as? Bool == true || values[4] as? Bool == true,
                          editable:values[5] as? Bool == true, collapsed:values[6] as? Bool == false)
    }
    var childrenInChat: [AXUIElement]? { attr("AXChildren") as? [AXUIElement] }
    func chatLabel() -> String {
        for name in ["AXDescription","AXTitle","AXHelp"] {
            if let text = string(name)?.trimmingCharacters(in:.whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        return ""
    }
    func chatValue() -> String? {
        let value = attr("AXValue")
        return (value as? String) ?? (value as? NSAttributedString)?.string
    }
}

// An in-memory reference to a transcript that actually contained the new
// user message. Never use the current selection or a window title as its ID.
struct WorkTranscript {
    let page: AXUIElement
    let region: AXUIElement
    let bubble: AXUIElement
    let column: CGRect
    let semanticList: Bool
}

// Cache structural identities for the current window only. No title, URL,
// or text from an unmatched chat is persisted.
struct WorkPageMark {
    let page: AXUIElement
    let route: String?
    let elements: [AXUIElement]
    let at: Date
    var context: ChatHistoryBatch?
    var region: AXUIElement?
    var generating = false
    var userNodes: [AXUIElement] = []
    var leadingY: CGFloat?
    func sameConversationSurface(_ other: Self) -> Bool {
        guard route == other.route, CFEqual(page,other.page),
              let region, let old = other.region else { return false }
        return CFEqual(region,old)
    }
    func matches(_ other: Self) -> Bool {
        leadingY == other.leadingY && generating == other.generating && route == other.route &&
            CFEqual(page,other.page) && elements.count == other.elements.count &&
            !elements.isEmpty && zip(elements,other.elements).allSatisfy { CFEqual($0,$1) }
    }
}

struct WorkVisit {
    enum Outcome: String { case unavailable, unchanged, unmatched, matched, empty }
    var outcome: Outcome = .unavailable
    var mark: WorkPageMark?
    var batch: ChatHistoryBatch?
    var speakers = 0
    var completed = 0
    var linked = 0
    var generating = false
    var limited = false
    var extended = false
    var notice: String?
}

struct ChatBaseline {
    let page: AXUIElement
    var route: String?
    let tail: [AXUIElement]
    var pane: AXUIElement? = nil
    var rendered: DDReplySurface? = nil
    var surfaceIssue: DesktopReplyStatus = .noVisibleBaseline
    // With no transcript mounted at submit time, the window is only a
    // scope boundary. It is never itself a source of message text.
    var windowOnly = false
    var workColumn = false
    var transcript: WorkTranscript?
    var allowPageRedraw = false
    // Numbered Claude conversations can remount every old message on send.
    // Keep the last ordinal in memory so a redraw cannot look like a new turn.
    var claudeCount: Int? = nil
    var followsWindow: Bool { workColumn || claudeCount != nil }
    // A replacement editor is weaker evidence than an observed clear.
    // Retain the original page and require a live echo before confirmation.
    var isClaudeRedraw: Bool { claudeCount != nil && windowOnly }
    static func route(_ url: URL?) -> String? {
        guard let url else { return nil }
        // In-memory conversation anchor only. Ignore query parameters.
        // Desktop clients may use a fragment-based router.
        for path in [url.fragment?.split(separator:"?").first.map(String.init), url.path].compactMap({ $0 }) {
            let parts = path.split(separator:"/")
            if let index = parts.lastIndex(where:{ ["c","thread","conversation","threads","chat","tasks"].contains($0) }),
               index+1 < parts.count { return String(parts[index+1]) }
        }
        return nil
    }
    func matches(_ node: AXUIElement, route: String?) -> Bool {
        CFEqual(page,node) && (self.route == nil || route == self.route)
    }
}

struct DesktopReplySample {
    var status: DesktopReplyStatus
    var baseline: ChatBaseline?
    var user: AXUIElement?
    var answer: String?
    // A draft never becomes an Entry through this property.
    var preview: String?
    var visibleMessages: [String] = []
    var route: String?
    var stopControl = false
    // Structural facts only (no message text, titles, identifiers or URLs).
    var layout: [String]? = nil
    // Only the matcher can establish both the exact prompt and its end.
    // A prefix in a longer message cannot corroborate a partial draft.
    var wholeUserBubble = false
    var transcript: WorkTranscript?
    var resumedEditor: FieldID?
    init(_ status: DesktopReplyStatus, baseline: ChatBaseline? = nil, user: AXUIElement? = nil,
         answer: String? = nil, route: String? = nil) {
        self.status = status; self.baseline = baseline; self.user = user
        self.answer = answer; self.route = route
    }
}

struct DesktopReplyWatch {
    private(set) var key: FieldID
    let before: ChatBaseline
    let prompt: Entry
    let started: Date
    private var firstSeen: Date?
    private var candidate: String?
    private(set) var preview: String?
    private var timeline = AssistantTimeline()
    private var user: AXUIElement?
    private var route: String?
    private(set) var sawStop = false
    private var witnessed: AXUIElement?
    private var transcript: WorkTranscript?
    var distinctPrompt = false
    private var canMatchAfterStop: Bool {
        distinctPrompt && prompt.text.trimmingCharacters(in:.whitespacesAndNewlines).count >= 24
    }
    var readBaseline: ChatBaseline {
        var result = before
        if let route { result.route = route }
        result.transcript = transcript
        result.allowPageRedraw = before.workColumn && witnessed != nil && canMatchAfterStop
        return result
    }
    private(set) var status = DesktopReplyStatus.waiting
    init?(key: FieldID, before: ChatBaseline, prompt: Entry, at now: Date) {
        guard (key.context == Policy.codexID && prompt.source == Policy.chatName ||
               key.context == Policy.claudeID && prompt.source == "Claude"), key.composer != nil,
              prompt.method == .field, prompt.canHaveReply, prompt.valid else { return nil }
        self.key = key; self.before = before; self.prompt = prompt; self.started = now
    }
    mutating func suspend() {
        if !before.workColumn { preview = nil }
        candidate = nil
        firstSeen = nil
        // The confirmed bubble identity remains useful when a question
        // card temporarily takes focus. A fresh pair of samples is needed.
        if !before.workColumn { witnessed = nil }
    }
    // Some renderers rebuild the composer after submission. Require a
    // known conversation route as well as the same window and editor
    // location. The next scan must independently verify the page and route.
    mutating func resume(in editor: FieldID) -> Bool {
        if key == editor { return true }
        guard (before.followsWindow || before.route != nil || route != nil),
              key.matchesReturningEditor(editor,allowRedraw:true) else { return false }
        key = editor
        suspend()
        return true
    }
    func active(at now: Date) -> Bool {
        let limit = before.isClaudeRedraw && witnessed == nil ? 8.0 : (before.workColumn ? 3600.0 : 600.0)
        return (0...limit).contains(now.timeIntervalSince(started))
    }
    mutating func observe(_ sample: DesktopReplySample, at now: Date) -> Entry? {
        if !before.workColumn { preview = nil }
        guard status != .saved, status != .changed, status != .expired else { return nil }
        guard active(at:now) else { status = .expired; return nil }
        if before.isClaudeRedraw {
            guard ![.changed,.unsafePage].contains(sample.status) else {
                suspend(); status = .changed; return nil
            }
            // Pin even a still-loading route. A subsequent conversation with
            // the same prompt cannot complete this provisional turn.
            if route == nil && before.route == nil { route = sample.route }
        }
        if before.followsWindow && sample.status == .changed {
            suspend(); status = .left; return nil
        }
        if let expected = route ?? before.route,
           (sample.route != nil || sample.user != nil || sample.stopControl) && sample.route != expected {
            suspend(); status = before.workColumn ? .left : .changed; return nil
        }
        // A replacement composer may already be generating in another chat.
        // Never use its Stop button to corroborate an unrelated send.
        if sample.stopControl && (!before.workColumn || sample.wholeUserBubble ||
            (user == nil && sample.status == .streaming && now.timeIntervalSince(started) <= 4)) {
            sawStop = true
            if let current = sample.route { route = current }
        }
        if let anchor = sample.user {
            if before.tail.contains(where:{ CFEqual($0,anchor) }) {
                suspend(); status = before.workColumn ? .noPrompt : .changed; return nil
            }
            if let user, !CFEqual(user,anchor) {
                // Reopening a chat can redraw even the prompt. Preserve proof
                // of an in-progress turn only for the same distinct, whole
                // prompt. With no route, require a sufficiently specific one.
                let sameRoute = route != nil && sample.route == route
                let redrawn = before.workColumn && distinctPrompt && sample.wholeUserBubble &&
                    witnessed != nil && (sameRoute || canMatchAfterStop)
                guard redrawn || (before.workColumn && canMatchAfterStop && sawStop && sample.wholeUserBubble) ||
                      sameRoute else {
                    suspend(); status = before.workColumn ? .left : .changed; return nil
                }
                suspend()
                witnessed = redrawn ? anchor : nil
                transcript = nil
            }
            user = anchor
            if let current = sample.route { route = current }
            if before.workColumn, sample.wholeUserBubble, let verified = sample.transcript,
               CFEqual(verified.bubble,anchor) { transcript = verified }
            if before.workColumn, sample.wholeUserBubble, let editor = sample.resumedEditor,
               key.matchesReturningEditor(editor,allowRedraw:true) {
                key = editor
            }
            // On /new no route existed before the redraw. A previously
            // completed conversation can mount its toolbar late, so only a
            // live generation control corroborates this particular transition.
            let progress = before.isClaudeRedraw && before.route == nil ?
                sample.status == .streaming && sample.stopControl :
                [.noAnswer,.noFinish,.streaming].contains(sample.status)
            if sample.wholeUserBubble && progress {
                witnessed = anchor
            }
        }
        if before.windowOnly && sample.status == .checking {
            // An answer already complete on first sight could belong to a
            // previous identical prompt. See that exact bubble in progress.
            let sameBubble = sample.user.flatMap { anchor in witnessed.map { CFEqual(anchor,$0) } } == true
            guard sample.wholeUserBubble, sample.user != nil,
                  sameBubble || (before.workColumn && canMatchAfterStop && sawStop && !sample.stopControl) else {
                suspend(); status = .awaitingEcho; return nil
            }
        }
        if prompt.edit?.verifiedInsertion == true && sample.status == .checking && !sample.wholeUserBubble {
            suspend(); status = .partialPrompt; return nil
        }
        if before.workColumn, sample.user != nil, sample.wholeUserBubble,
           [.streaming,.noFinish,.noAnswer,.checking].contains(sample.status),
           (!before.windowOnly || witnessed != nil || (canMatchAfterStop && sawStop)) {
            timeline.observe(sample.visibleMessages)
            if let text = sample.answer ?? sample.preview, AssistantTimeline.allowed(text),
               sample.visibleMessages.isEmpty || sample.answer != nil {
                timeline.observe([text])
            }
            if !timeline.messages.isEmpty { preview = timeline.messages.joined(separator:"\n\n") }
        }
        guard sample.status == .checking, sample.user != nil, let text = sample.answer else {
            firstSeen = nil; candidate = nil; status = sample.status; return nil
        }
        guard !text.isEmpty, text.utf8.count <= Guard.maxText, !Guard.suspect(text),
              !text.hasSuffix("…"), !text.hasSuffix("...") else {
            firstSeen = nil; candidate = nil; status = .rejected; return nil
        }
        status = .checking
        if text != candidate { candidate = text; firstSeen = now; return nil }
        guard let firstSeen, now.timeIntervalSince(firstSeen) >= 1.2 else { return nil }
        status = .saved
        preview = nil
        return Entry(id:UUID(),source:prompt.source,method:.visibleResponse,startedAt:firstSeen,updatedAt:now,
                     fragments:[text],replyTo:prompt.id,progressMessages:timeline.updates(before:text))
    }
}

// Work Mode can render speaker labels as heading siblings, as group labels,
// or as a bubble followed by Edit/Copy actions. Never infer an answer from
// text growth alone. A matching new prompt and an end control are required.
private enum ChatPart {
    case user, assistant, edit, copy, messageCopy, finish, paragraph, activity, messageBoundary
    case text(String, AXUIElement)
    var isCopy: Bool {
        switch self { case .copy, .messageCopy: return true; default: return false }
    }
    var isControl: Bool {
        switch self { case .copy, .messageCopy, .edit, .finish: return true; default: return false }
    }
    var body: String? { if case let .text(value,_) = self { return value }; return nil }
}

struct ChatScan {
    private var parts = [ChatPart]()  // collected in reverse document order
    private var tail = [AXUIElement]()
    private var previousCount = 0
    private var discardedParts = 0
    private var observedStop = false
    private var composerFinished = false
    private var sawStop = false
    private var bubbles = [Range<Int>]()
    private var stopped = false
    private var failure: DesktopReplyStatus?
    private var bytes = 0
    private var budget = 420
    private var deadline = Date.distantPast
    private var before: ChatBaseline?
    private var submitted: String?
    private var retainedBubble: AXUIElement?
    private var readingEarlier = false
    private var followedByUser = false
    private let trim = CharacterSet.whitespacesAndNewlines

    private func clean(_ value: String) -> String {
        value.replacingOccurrences(of:"\r\n",with:"\n").trimmingCharacters(in:trim)
    }
    // The Electron editor returns a single newline between paragraphs
    // while the heading-based transcript can expose two. Compare all words
    // of the whole prompt in order. Don't change the recorded text.
    private func comparable(_ text: String) -> String {
        let t = clean(text)
        guard before?.workColumn == true else { return t }
        return t.split(whereSeparator: { $0.isWhitespace }).joined(separator:" ")
    }
    private func speaker(_ label: String) -> (ChatPart,String)? {
        let lower = label.lowercased()
        for prefix in ["you said","you","user message","chatgpt said","codex said","claude responded","claude said","claude","chatgpt","codex","assistant message","assistant"] {
            let user = ["you said","you","user message"].contains(prefix)
            if lower == prefix { return (user ? .user : .assistant,"") }
            if lower.hasPrefix(prefix + ":") {
                return (user ? .user : .assistant,clean(String(label.dropFirst(prefix.count+1))))
            }
        }
        return nil
    }
    private mutating func control(_ label: String) {
        var name = clean(label).lowercased()
        if before?.workColumn == true, let shortcut = name.firstIndex(of:"(") {
            name = clean(String(name[..<shortcut]))
        }
        if before?.workColumn == true && name == "branch in new chat" {
            parts.append(.finish)
            return
        }
        switch name {
        case "stop", "stop generating", "stop streaming", "stop response", "stop answering", "stop turn", "stop working", "stop agent":
            observedStop = true
            if before?.workColumn != true { failure = .streaming }
        case "copy response","copy assistant response","copy answer","copy last response","copy full response","retry","good response","bad response","thumbs up","thumbs down",
             "helpful","not helpful","read aloud","regenerate response","like response","dislike response":
            parts.append(.finish)
        case "edit","edit message","edit prompt": parts.append(.edit)
        case "copy message","copy message to clipboard","copy user message": parts.append(.messageCopy)
        case "copy","copy to clipboard": parts.append(.copy)
        default:
            if Self.activity(name) || (before?.workColumn == true && Self.workActivity(name)) { parts.append(.activity) }
        }
    }
    private static func activity(_ name: String) -> Bool {
        ["thinking","thought for ","reasoning","show reasoning","tool call","tool output",
         "command output","ran ","running ","worked for ","show activity","hide activity",
         "terminal","view changes","show details"].contains(where:name.hasPrefix)
    }
    private static func workActivity(_ caption: String) -> Bool {
        caption.range(of: #"^(?:read (?:a |\d+ )?files?|searched files|searched the web|ran (?:a |an |\d+ )?commands?|edited \d+ files?(?: and ran \d+ commands?)?|worked for [\dhms. ]+|thinking[.…]*|running command|used \d+ tools?)$"#,
                      options:[.regularExpression,.caseInsensitive]) != nil
    }
    private mutating func text(_ value: String, id: AXUIElement, block: Bool) {
        let body = value.replacingOccurrences(of:"\r\n",with:"\n")
        guard !body.isEmpty else { return }
        bytes += body.utf8.count
        guard bytes <= (readingEarlier ? 32 : 2) * Guard.maxText else { failure = .rejected; return }
        if block { parts.append(.paragraph) }
        parts.append(.text(body,id))
        if block { parts.append(.paragraph) }
    }
    private mutating func isNew(_ id: AXUIElement) -> Bool {
        guard let before else {
            // Baseline needs identity only, never the old text.
            tail.append(id)
            if tail.count == 12 { stopped = true }
            return false
        }
        if before.tail.contains(where:{ CFEqual($0,id) }) {
            previousCount += 1
            // A transient status beside an unchanged footer is not a turn.
            // Cross it only while we have seen no response or speaker controls.
            let hasEvidence = parts.contains { part in
                switch part { case .user, .assistant, .edit, .finish, .copy, .messageCopy: return true; default: return false }
            }
            if (hasEvidence && parts.contains(where:{ $0.body != nil })) || previousCount >= before.tail.count {
                stopped = true
            } else { parts.removeAll(); bubbles.removeAll(); discardedParts += 1 }
            return false
        }
        return true
    }
    private mutating func appendSpeaker(_ kind: ChatPart) {
        parts.append(kind)
        guard case .user = kind, !readingEarlier else { return }
        // A follow-up can land between the two reads needed to save an
        // answer. Only the original, already verified panel can look one
        // turn back. Discard the entire newer turn, including its controls.
        if let retainedBubble, sawStop, !followedByUser,
           !parts.contains(where:{ part in
               if case let .text(_,node) = part { return CFEqual(node,retainedBubble) }
               return false
           }) {
            parts.removeAll()
            bubbles.removeAll()
            discardedParts += 1
            observedStop = false
            followedByUser = true
            return
        }
        stopped = true
    }
    private mutating func visit<N: ChatElement>(_ node: N, depth: Int, inline: Bool) where N.Child == N {
        guard !stopped, failure == nil else { return }
        guard depth <= (readingEarlier ? 48 : 32), budget > 0, Date() < deadline,
              !readingEarlier || !Task.isCancelled else { failure = .limit; return }
        budget -= 1
        guard let info = node.traits else { failure = .noPage; return }
        let role = info.role
        guard !info.hidden, !info.editable,
              !["AXLandmarkNavigation","AXLandmarkComplementary","AXLandmarkBanner","AXLandmarkContentInfo",
                "AXApplicationAlert","AXSearchField","AXSecureTextField"].contains(info.subrole) else { return }
        if info.protected { failure = .rejected; return }
        // The desktop renderer also exposes a screen-reader announcement
        // with only the newest *delta* of the reply. It is never a message.
        if before?.workColumn == true && ["AXApplicationStatus","AXStatus"].contains(info.subrole) { return }
        if role == "AXButton" {
            if before != nil { control(node.chatLabel()) }
            return
        }
        if ["AXProgressIndicator","AXBusyIndicator"].contains(role) {
            if before?.workColumn == true { observedStop = true }
            else if before != nil { failure = .streaming }
            return
        }
        if info.collapsed || role == "AXDisclosureTriangle" {
            if before != nil { parts.append(.activity) }
            return
        }
        let heading = role == "AXHeading"
        let leaf = ["AXStaticText","AXText"].contains(role)
        if leaf || heading {
            guard isNew(node.identity) else { return }
            var value = node.chatValue() ?? ""
            if value.isEmpty { value = node.chatLabel() }
            // Some renderers put only the speaker label in the heading's
            // single static text child. Don't take values from arbitrary groups.
            if heading && value.isEmpty, let children = node.childrenInChat, children.count == 1,
               let first = children.first, let t = first.traits, t.role == "AXStaticText",
               !t.protected, !t.hidden, !t.editable {
                value = first.chatValue() ?? first.chatLabel()
            }
            let caption = clean(value)
            if before?.workColumn == true, !inline, Self.workActivity(caption) {
                parts.append(.activity)
                return
            }
            let staticLabel = !inline && ["you said:","chatgpt said:","codex said:","claude responded:","claude said:"].contains(caption.lowercased())
            if heading || staticLabel, let (kind,body) = speaker(caption) {
                text(body,id:node.identity,block:true)
                appendSpeaker(kind)
                return
            }
            if !value.isEmpty {
                text(value,id:node.identity,block:!inline || heading)
                return
            }
            if leaf { return }
        }
        // No access to other web areas, sidebars, fields, dialogs or controls.
        guard ["AXGroup","AXGenericElement","AXScrollArea","AXList","AXListItem","AXArticle",
               "AXSection","AXParagraph","AXLink","AXHeading","AXToolbar","AXDocument","AXLayoutArea",
               "AXCode","AXPreformattedText","AXSplitGroup"].contains(role) else { return }
        let descendants = node.childrenInChat
        if let descendants, descendants.count > 2000 { failure = .limit; return }
        let container = ["AXArticle","AXGroup","AXSection","AXListItem","AXGenericElement"].contains(role)
        if container && (descendants?.isEmpty ?? true) {
            // A label-only bubble can be the entire message. Give it the
            // same pre-send identity check as a normal heading or text leaf.
            guard isNew(node.identity) else { return }
        }
        let label = before != nil && container ? node.chatLabel() : ""
        if !label.isEmpty && Self.activity(label.lowercased()) { parts.append(.activity); return }
        let marked = label.isEmpty ? nil : speaker(label)
        guard let children = descendants, !children.isEmpty else {
            if let (kind,body) = marked, !body.isEmpty {
                text(body,id:node.identity,block:true)
                appendSpeaker(kind)
            }
            return
        }
        if before != nil && ["AXArticle","AXListItem"].contains(role) { parts.append(.messageBoundary) }
        let paragraph = ["AXParagraph","AXListItem","AXCode","AXPreformattedText","AXHeading"].contains(role)
        if paragraph && before != nil { parts.append(.paragraph) }
        let start = parts.count, generation = discardedParts
        for child in children.reversed() {
            visit(child,depth:depth+1,inline:inline || paragraph || role == "AXLink")
            if stopped || failure != nil { return }
        }
        // A previous footer may have cleared the parts while walking this
        // container. Its label cannot be evidence for the new turn.
        guard generation == discardedParts else { return }
        if paragraph && before != nil { parts.append(.paragraph) }
        if before != nil && ["AXArticle","AXListItem"].contains(role) { parts.append(.messageBoundary) }
        if before != nil && container && marked == nil && !inline && !readingEarlier { rememberBubble(from:start) }
        if let (kind,body) = marked {
            if !body.isEmpty && !parts[start...].contains(where:{ $0.body != nil }) {
                text(body,id:node.identity,block:true)
            }
            appendSpeaker(kind)
        }
    }

    private func joined(_ slice: ArraySlice<ChatPart>) -> String {
        var value = "", gap = false
        for part in slice {
            if case .paragraph = part { gap = true }
            if let text = part.body {
                if gap && !value.isEmpty && !value.hasSuffix("\n") && !text.hasPrefix("\n") {
                    // The desktop renderer splits ordinary sentences around
                    // inline code, links, emphasis, and animated words. Keep
                    // literal whitespace at those edges instead of injecting
                    // a blank line on either side of an inline token.
                    let inline = before?.workColumn == true && (
                        value.last?.isWhitespace == true || text.first?.isWhitespace == true ||
                        text.first.map { ",.;:!?)]}".contains($0) } == true)
                    if !inline { value += "\n\n" }
                }
                value += text
                gap = false
            }
        }
        return clean(value)
    }

    // Extract only public, explicitly labelled assistant text after the
    // matched prompt. A tool row closes a message. Its contents cannot open
    // another message, even if the row is expanded.
    private func publicMessages() -> [String] {
        let order = Array(parts.reversed())
        guard let user = order.lastIndex(where:{ if case .user = $0 { return true }; return false }) else { return [] }
        var messages = [String]()
        var start: Int?
        func finish(_ end: Int) {
            if let from = start {
                let body = joined(order[from..<end])
                if AssistantTimeline.allowed(body) { messages.append(body) }
            }
            start = nil
        }
        for i in order.indices.dropFirst(user+1) {
            switch order[i] {
            case .assistant: finish(i); start = i+1
            case .text,.paragraph,.messageBoundary: continue
            default: finish(i)
            }
        }
        finish(order.endIndex)
        return messages
    }

    // Reopening a chat rebuilds even its user bubbles. Read role-delimited
    // turns in the verified message column, independent of the current input.
    // Unmatched text lives only in this pass and never enters the project.
    struct HistoryRead {
        var rows: [ChatHistoryTurn] = []
        var userNodes: [AXUIElement] = []
        var lastUser: AXUIElement?
        var lastPrompt: String?
        var limited = false
        var speakers = 0
        var busy = false
    }

    static func history<N: ChatElement>(_ roots: [N], page: AXUIElement, stop: Bool,
                                        deadline: Date) -> HistoryRead where N.Child == N {
        var scan = ChatScan()
        scan.before = ChatBaseline(page:page,route:nil,tail:[],workColumn:true)
        scan.readingEarlier = true
        scan.budget = 24000
        scan.deadline = deadline
        for root in roots {
            scan.visit(root,depth:0,inline:false)
            if scan.failure != nil || Task.isCancelled { break }
        }
        guard !Task.isCancelled, scan.failure == nil || scan.failure == .limit else { return HistoryRead() }
        let order = Array(scan.parts.reversed())
        let starts = order.indices.filter { if case .user = order[$0] { return true }; return false }
        var read = HistoryRead(limited:scan.failure != nil,speakers:starts.count,busy:scan.observedStop)
        for (index,start) in starts.enumerated() {
            let followed = index+1 < starts.count
            let end = followed ? starts[index+1] : order.count
            let body = order[(start+1)..<end].prefix { item in
                switch item { case .text,.paragraph,.messageBoundary: return true; default: return false }
            }
            guard let part = body.first(where:{ $0.body != nil }), case let .text(_,node) = part else { continue }
            let question = scan.joined(body)
            read.userNodes.append(node)
            if !followed { read.lastUser = node; read.lastPrompt = question }
            guard ChatHistoryTurn.allowed(question) else { continue }
            // Another user turn is a boundary for an older, explicitly
            // labelled reply, even when its hover actions are no longer mounted.
            // The last answer still needs completion controls and no Stop.
            if !followed && (stop || scan.observedStop) { continue }
            var turn = ChatScan()
            turn.before = scan.before
            turn.readingEarlier = true
            turn.followedByUser = followed
            turn.parts = Array(order[start..<end].reversed())
            let sample = turn.match(question,route:nil)
            let messages = turn.publicMessages()
            var answer = sample.wholeUserBubble ? sample.answer : nil
            // Archived Work turns can have a separate Copy control for
            // each assistant update. Live matching rejects multiple action
            // rows. For a bounded, older turn the last *labelled* message
            // can still be identified without joining across any controls.
            if followed, answer == nil,
               let heading = order[start..<end].lastIndex(where:{ if case .assistant = $0 { return true }; return false }) {
                let tail = order[(heading+1)..<end]
                if let last = tail.lastIndex(where:{ $0.body != nil }),
                   !tail.contains(where:{ if case .activity = $0 { return true }; return false }),
                   !tail[...last].contains(where:\.isControl),
                   let message = messages.last, message == turn.joined(tail[...last]) {
                    answer = message
                }
            }
            guard let text = answer, ChatHistoryTurn.allowed(text),
                  !text.hasSuffix("…"), !text.hasSuffix("...") else {
                // An intervening user message can interrupt an agent. Keep
                // the submitted prompt, without fabricating a final answer.
                if followed, sample.wholeUserBubble {
                    read.rows.append(ChatHistoryTurn(prompt:question,answer:nil))
                }
                continue
            }
            var timeline = AssistantTimeline()
            timeline.observe(messages)
            read.rows.append(ChatHistoryTurn(prompt:question,answer:text,updates:timeline.updates(before:text)))
        }
        return read
    }

    static func earlier<N: ChatElement>(_ root: N, anchor: WorkTranscript, prompt: String,
                                        deadline: Date) -> [ChatHistoryTurn] where N.Child == N {
        guard CFEqual(root.identity,anchor.region) else { return [] }
        let read = history([root],page:anchor.page,stop:true,deadline:deadline)
        guard let last = read.lastUser, CFEqual(last,anchor.bubble), let question = read.lastPrompt,
              ChatHistoryTurn.normalized(question) == ChatHistoryTurn.normalized(prompt) else { return [] }
        return read.rows
    }
    // Some desktop layouts have no speaker headings. Keep the boundaries of
    // the innermost message groups with a trailing action bar. A Copy inside
    // a code block or text following the controls cannot terminate a message.
    private mutating func rememberBubble(from start: Int) {
        guard start < parts.count, bubbles.last.map({ $0.lowerBound < start }) ?? true else { return }
        let slice = parts[start...]
        guard let firstText = slice.firstIndex(where:{ $0.body != nil }),
              slice[..<firstText].contains(where:\.isControl),
              !slice[firstText...].contains(where:\.isControl) else { return }
        for part in slice {
            switch part {
            case .user, .assistant, .activity: return
            default: break
            }
        }
        bubbles.append(start..<parts.count)
        // Work can show just a copy icon under the user's bubble. Stop
        // before old turns even if AX remounted them after the submission.
        if let submitted {
            let hasEdit = slice.contains { if case .edit = $0 { return true }; return false }
            let hasFeedback = slice.contains { if case .finish = $0 { return true }; return false }
            if hasEdit || (!hasFeedback && comparable(joined(Array(slice.reversed())[...])) == comparable(submitted)) {
                stopped = true
            }
        }
    }

    private func pairedBubbles(_ target: String, route: String?) -> DesktopReplySample? {
        // Reverse traversal finds the latest complete group first.
        guard bubbles.count == 2 else { return nil }
        let a = bubbles[0], q = bubbles[1]
        let answer = parts[a], question = parts[q]
        func outside(_ part: ChatPart) -> Bool {
            switch part { case .paragraph, .messageBoundary: return false; default: return true }
        }
        guard !parts[..<a.lowerBound].contains(where:outside),
              !parts[q.upperBound...].contains(where:outside),
              !answer.contains(where:{ if case .edit = $0 { return true }; return false }),
              !question.contains(where:{ if case .finish = $0 { return true }; return false }),
              question.contains(where:\.isControl),
              let first = question.last(where:{ $0.body != nil }),
              case let .text(_,anchor) = first,
              comparable(joined(Array(question.reversed())[...])) == target else { return nil }
        let gap = parts[a.upperBound..<q.lowerBound]
        // A known activity divider may follow progress commentary. Never
        // cross another speaker, answer control or unbounded text after it.
        if let edge = gap.firstIndex(where:outside) {
            guard case .activity = gap[edge] else { return nil }
            for part in gap {
                switch part {
                case .activity, .text, .paragraph, .messageBoundary: break
                default: return nil
                }
            }
        }
        let explicit = answer.contains { part in
            switch part { case .finish, .messageCopy: return true; default: return false }
        }
        let pairedAction = question.contains { if case .edit = $0 { return true }; return sawStop && $0.isCopy }
        let separatedCopy = pairedAction && answer.contains(where:\.isCopy) &&
            (!gap.contains(where:outside) || (before?.workColumn == true && composerFinished))
        guard explicit || separatedCopy else { return nil }
        let body = joined(Array(answer.reversed())[...])
        guard !body.isEmpty else { return nil }
        var result = DesktopReplySample(.checking,user:anchor,answer:body,route:route)
        result.wholeUserBubble = true
        return result
    }

    private func match(_ prompt: String, route: String?) -> DesktopReplySample {
        let order = Array(parts.reversed())
        let target = comparable(prompt)
        guard !target.isEmpty else { return DesktopReplySample(.noPrompt) }
        guard order.contains(where:{ $0.body != nil }) else { return DesktopReplySample(.noText) }
        if let pair = pairedBubbles(target,route:route) { return pair }
        // Only the latest speaker turn is eligible. When labels are absent
        // the prompt must be the very first new text after the baseline.
        let from = order.lastIndex { if case .user = $0 { return true }; return false }
        let start = from.map { $0+1 } ?? 0
        var anchor: AXUIElement?, end: Int?
        for i in start..<order.count {
            if case .assistant = order[i] { break }
            if order[i].isControl && anchor != nil { break }
            guard case let .text(_,id) = order[i] else { continue }
            if anchor == nil { anchor = id }
            let soFar = comparable(joined(order[start...i]))
            if soFar == target { end = i; break }
            if !target.hasPrefix(soFar) { break }
        }
        guard let anchor, let end else { return DesktopReplySample(.noPrompt) }
        let rest = order[(end+1)...]
        // A prompt prefix is not a complete user turn even if a valid
        // assistant heading and its action row appear later in the tree.
        if before?.workColumn == true, let next = rest.first(where: { part in
            if case .paragraph = part { return false }
            return true
        }), next.body != nil { return DesktopReplySample(.noPrompt,route:route) }
        func result(_ reason: DesktopReplyStatus, _ answer: String? = nil) -> DesktopReplySample {
            var sample = DesktopReplySample(reason,user:anchor,answer:answer,route:route)
            for part in rest {
                switch part {
                case .paragraph: continue
                case .edit: sample.wholeUserBubble = true
                case .messageCopy: sample.wholeUserBubble = before?.workColumn == true || from != nil
                case .assistant, .copy, .messageBoundary: sample.wholeUserBubble = from != nil
                default: break
                }
                break
            }
            if reason == .noAnswer && from != nil && rest.allSatisfy({ if case .paragraph = $0 { return true }; return false }) {
                sample.wholeUserBubble = true
            }
            if before?.workColumn == true, let q = bubbles.last, parts[q].contains(where:\.isCopy),
               comparable(joined(Array(parts[q].reversed())[...])) == target {
                sample.wholeUserBubble = true
            }
            if before?.workColumn == true, sample.wholeUserBubble,
               reason == .noFinish || reason == .noAnswer {
                // Only a speaker heading or the submitted bubble's own
                // actions can begin a live preview. Never cross a tool row.
                let heading = rest.lastIndex { if case .assistant = $0 { return true }; return false }
                var action = rest.firstIndex { part in
                    switch part { case .messageCopy,.copy,.edit: return true; default: return false }
                }
                // An unlabelled update can follow both actions on the
                // submitted prompt. Consume only that adjacent pair. Never
                // search past another message, activity or finish control.
                if heading == nil, let first = action, first+1 < rest.endIndex {
                    switch (rest[first],rest[first+1]) {
                    case (.edit,.messageCopy),(.edit,.copy),(.messageCopy,.edit),(.copy,.edit):
                        action = first+1
                    default: break
                    }
                }
                if let start = heading ?? action {
                    let body = rest[(start+1)...].prefix { part in
                        switch part { case .text,.paragraph,.messageBoundary: return true; default: return false }
                    }
                    let preview = joined(body)
                    if !preview.isEmpty { sample.preview = preview }
                }
            }
            return sample
        }
        guard let firstBody = rest.firstIndex(where:{ $0.body != nil }) else { return result(.noAnswer) }
        // Work can keep the progress paragraphs, tool summary and final
        // text in ONE article. Only the section after the last activity
        // delimiter may be a reply. Tool actions do not end a turn.
        if before?.workColumn == true,
           let summary = rest.lastIndex(where:{ if case .activity = $0 { return true }; return false }) {
            let prefix = rest[..<firstBody]
            let marked = from != nil || prefix.contains(where:\.isControl) ||
                prefix.contains(where:{ if case .assistant = $0 { return true }; return false })
            let final = rest[(summary+1)...]
            guard marked, let last = final.lastIndex(where:{ $0.body != nil }) else { return result(.noAnswer) }
            let controls = final[(last+1)...]
            let complete = controls.contains { if case .finish = $0 { return true }; return false }
            let prior = followedByUser && from != nil && final[..<last].contains { if case .assistant = $0 { return true }; return false }
            guard complete || prior || ((composerFinished || readingEarlier) && controls.contains(where:\.isCopy)) else { return result(.noFinish) }
            let body = final[...last]
            guard !body.contains(where:\.isControl),
                  !rest[..<summary].contains(where:{ if case .finish = $0 { return true }; return false }) else {
                return result(.ambiguous)
            }
            var answer = body
            if let heading = body.lastIndex(where:{ if case .assistant = $0 { return true }; return false }),
               body[..<heading].contains(where:{ $0.body != nil }) {
                // Several progress messages can follow the last tool row.
                // Only split at explicit assistant labels in one user turn.
                guard from != nil, sawStop || readingEarlier,
                      let first = body.firstIndex(where:{ $0.body != nil }),
                      body[..<first].contains(where:{ if case .assistant = $0 { return true }; return false })
                    else { return result(.ambiguous) }
                answer = body[heading...]
            }
            let text = joined(answer)
            return text.isEmpty ? result(.noAnswer) : result(.checking,text)
        }
        let labels = rest.indices.filter { if case .assistant = order[$0] { return true }; return false }
        if let first = labels.first, let last = labels.last, first != last,
           order[first..<last].contains(where:{ $0.body != nil }) {
            // A completed assistant message has its own action row. An
            // earlier commentary heading without actions is provisional.
            guard before?.workColumn == true, sawStop || readingEarlier,
                  !order[first..<last].contains(where: { $0.isControl }) else { return result(.ambiguous) }
        }
        let boundary = labels.last.map { $0+1 } ?? firstBody
        let body = order[boundary...]
        guard let last = body.lastIndex(where:{ $0.body != nil }) else { return result(.noAnswer) }
        let buttons = order[(last+1)...]
        let confirmed = buttons.contains { if case .finish = $0 { return true }; return false }
        let copy = buttons.contains(where:\.isCopy)
        let userActions = order[(end+1)..<firstBody]
        let edit = userActions.contains { if case .edit = $0 { return true }; return false }
        // In the cloud desktop renderer the send control can reappear
        // between updates. A labeled reply needs its trailing actions too.
        let completedAtComposer = before?.workColumn != true && composerFinished && !labels.isEmpty && (from != nil || edit)
        let workPair = before?.workColumn == true && composerFinished && userActions.contains(where:\.isCopy)
        let prior = followedByUser && from != nil && !labels.isEmpty
        guard confirmed || prior || completedAtComposer || (copy && (!labels.isEmpty || edit || workPair)) else { return result(.noFinish) }
        if labels.isEmpty {
            // Once the app exposes distinct controlled bubbles, never fall
            // back to joining their text across an unverified gap.
            if bubbles.count >= 2 && from == nil { return result(.ambiguous) }
            let separateMessages = userActions.filter { if case .messageBoundary = $0 { return true }; return false }.count >= 2
            let separated = userActions.contains(where:\.isControl) || (separateMessages && confirmed)
            guard separated, !rest.contains(where:{ if case .activity = $0 { return true }; return false })
                else { return result(.ambiguous) }
        }
        // Multiple answers, progress segments and tool panels cannot be merged.
        for part in order[boundary...last] {
            switch part {
            case .activity, .finish, .edit, .copy, .messageCopy, .user: return result(.ambiguous)
            default: break
            }
        }
        let answer = joined(order[boundary...last])
        guard !answer.isEmpty else { return result(.ambiguous) }
        return result(.checking,answer)
    }

    // Replay the matcher's decisions without saving message text or
    // identifiers. Each character is a fixed role, action or boundary.
    private func layoutCodes(_ prompt: String) -> [String] {
        guard parts.count <= 256 else { return ["shape=oversize"] }
        let target = comparable(prompt)
        var code = ""
        for index in parts.indices {
            if bubbles.contains(where:{ $0.lowerBound == index }) { code += "[" }
            switch parts[index] {
            case .user: code += "u"
            case .assistant: code += "a"
            case .edit: code += "e"
            case .copy: code += "c"
            case .messageCopy: code += "m"
            case .finish: code += "f"
            case .paragraph: code += "p"
            case .messageBoundary: code += "b"
            case .activity: code += "w"
            case let .text(text,_): code += comparable(text) == target ? "q" : "t"
            }
            if bubbles.contains(where:{ $0.upperBound == index+1 }) { code += "]" }
        }
        return ["shape1=" + code, "sawStop=\(sawStop)", "composerFinished=\(composerFinished)",
                "insideStop=\(observedStop)"]
    }

    #if TESTING
    static func replayLayout(_ layout: [String]) -> DesktopReplySample? {
        guard let line = layout.first(where:{ $0.hasPrefix("shape1=") }), line.count <= 780 else { return nil }
        let marker = AXUIElementCreateApplication(9850)
        var scan = ChatScan()
        scan.before = ChatBaseline(page:marker,route:nil,tail:[],workColumn:true)
        scan.sawStop = layout.contains("sawStop=true")
        scan.composerFinished = layout.contains("composerFinished=true")
        var begin: Int?
        for c in line.dropFirst("shape1=".count) {
            switch c {
            case "[": guard begin == nil else { return nil }; begin = scan.parts.count
            case "]":
                guard let lo = begin, lo < scan.parts.count else { return nil }
                scan.bubbles.append(lo..<scan.parts.count)
                begin = nil
            case "u": scan.parts.append(.user)
            case "a": scan.parts.append(.assistant)
            case "e": scan.parts.append(.edit)
            case "c": scan.parts.append(.copy)
            case "m": scan.parts.append(.messageCopy)
            case "f": scan.parts.append(.finish)
            case "p": scan.parts.append(.paragraph)
            case "b": scan.parts.append(.messageBoundary)
            case "w": scan.parts.append(.activity)
            case "q","t": scan.parts.append(.text(c == "q" ? "Prompt" : "Text",marker))
            default: return nil
            }
            guard scan.parts.count <= 256 else { return nil }
        }
        guard begin == nil else { return nil }
        var sample = scan.match("Prompt",route:nil)
        if layout.contains("stop=true") || layout.contains("insideStop=true") {
            sample.stopControl = true
            sample.answer = nil
            sample.status = .streaming
        }
        return sample
    }
    #endif

    // Roots arrive nearest the editor first. A partial tree never counts as a
    // completed reply. Use the same bounds for preview, tests and recording.
    static func inspect<N: ChatElement>(_ roots: [N], page: AXUIElement, route: String?,
                                        before: ChatBaseline?, prompt: String?, deadline: Date,
                                        composerFinished: Bool = false, sawStop: Bool = false,
                                        retainedBubble: AXUIElement? = nil) -> DesktopReplySample where N.Child == N {
        if let before, !before.matches(page,route:route) { return DesktopReplySample(.changed) }
        var scan = ChatScan()
        scan.before = before
        scan.retainedBubble = retainedBubble
        if before?.workColumn == true { scan.submitted = prompt }
        scan.composerFinished = composerFinished
        scan.sawStop = sawStop
        scan.deadline = deadline
        for node in roots {
            scan.visit(node,depth:0,inline:false)
            if scan.stopped || scan.failure != nil { break }
        }
        if let status = scan.failure {
            var result = DesktopReplySample(status,route:route)
            result.stopControl = scan.observedStop
            return result
        }
        if Date() >= deadline { return DesktopReplySample(.limit) }
        if before == nil {
            return DesktopReplySample(.waiting,baseline:ChatBaseline(page:page,route:route,tail:scan.tail))
        }
        guard let prompt else { return DesktopReplySample(.noPrompt) }
        var result = scan.match(prompt,route:route)
        if scan.followedByUser {
            // Never infer a completed answer from a new prompt alone. The
            // original user node, exact text, both roles and trailing
            // actions must all survive in the same mounted turn.
            guard let retainedBubble, let anchor = result.user,
                  CFEqual(anchor,retainedBubble), result.wholeUserBubble,
                  scan.parts.contains(where:{ if case .user = $0 { return true }; return false }),
                  scan.parts.contains(where:{ if case .assistant = $0 { return true }; return false })
                  else { return DesktopReplySample(.noPrompt,route:route) }
        }
        if before?.workColumn == true && result.wholeUserBubble && result.user != nil {
            result.visibleMessages = scan.publicMessages()
        }
        if before?.workColumn == true { result.layout = scan.layoutCodes(prompt) }
        if retainedBubble != nil, result.status == .checking {
            // Without a composer we cannot see Stop. A generic Copy needs
            // a second boundary from the next, separately labelled turn.
            let buttons = scan.parts.prefix { $0.body == nil }
            if !buttons.contains(where:{ if case .finish = $0 { return true }; return false }) &&
               !(scan.followedByUser && buttons.contains(where:\.isCopy)) {
                result.answer = nil
                result.status = .noFinish
            }
        }
        if scan.observedStop {
            result.stopControl = true
            result.route = route
            result.status = .streaming
            result.answer = nil
        }
        return result
    }
}

// Keep pane discovery testable independently of the frontmost-app checks.
// The navigation surface and other conversations are never fallback roots.
protocol ChatHierarchy: ChatElement {
    var parentInChat: Child? { get }
    var chatBounds: CGRect? { get }
    var pageURL: URL? { get }
}
extension AXUIElement: ChatHierarchy {
    var parentInChat: AXUIElement? { child("AXParent") }
    var chatBounds: CGRect? { rect }
    var pageURL: URL? { url("AXURL") }
}

private struct ChatLayout<N: ChatHierarchy> where N.Child == N {
    let editor: N
    let window: AXUIElement
    let appID: String
    let before: ChatBaseline?
    let prompt: String?
    let sawStop: Bool
    let deadline: Date
    var candidates: [N] = []
    var stop = false, ready = false
    var remaining = 90

    // Only structural information is used to pick a pane. A separate native
    // list must be above, aligned with, and wide enough to contain the editor.
    private func aligned(_ rect: CGRect, _ field: CGRect) -> Bool {
        guard field.width >= 64, rect.height >= 80, rect.width >= 140,
              rect.minY < field.minY - 35, rect.maxY <= field.maxY + 24,
              rect.minX <= field.midX && rect.maxX >= field.midX else { return false }
        let overlap = min(rect.maxX,field.maxX) - max(rect.minX,field.minX)
        return overlap >= 0.65 * min(rect.width,field.width)
    }
    private func excluded(_ t: ChatTraits) -> Bool {
        t.hidden || t.protected || t.editable || t.collapsed ||
        ["AXLandmarkNavigation","AXLandmarkComplementary","AXLandmarkBanner","AXLandmarkContentInfo",
         "AXDialog","AXApplicationAlert","AXSecureTextField","AXSearchField"].contains(t.subrole)
    }
    // Search only the adjacent containers. Never ask for text or descend
    // through a list just to discover whether it is a chat.
    private mutating func consider(_ node: N, field: CGRect?, depth: Int) {
        guard remaining > 0, Date() < deadline else { remaining = -1; return }
        remaining -= 1
        guard let traits = node.traits, !excluded(traits) else { return }
        if traits.role == "AXButton" {
            if before != nil {
                switch node.chatLabel().lowercased() {
                case "stop","stop generating","stop streaming","stop response","stop answering","stop turn": stop = true
                case "send","send message","send prompt","submit message": ready = true
                default: break
                }
            }
            return
        }
        if ["AXScrollArea","AXList","AXDocument"].contains(traits.role) ||
            ["AXApplicationLog","AXDocumentArticle"].contains(traits.subrole) {
            if let field, let frame = node.chatBounds, aligned(frame,field) {
                candidates.append(node)
            }
            return
        }
        guard depth > 0, ["AXGroup","AXGenericElement","AXSplitGroup","AXSection","AXToolbar"].contains(traits.role),
              let children = node.childrenInChat, children.count <= 10 else { return }
        for item in children { consider(item,field:field,depth:depth-1) }
    }

    private func permitted(_ url: URL) -> Bool {
        let hosts = appID == Policy.codexID ? ["chatgpt.com","www.chatgpt.com","chat.openai.com"] : ["claude.ai","www.claude.ai"]
        return (url.scheme == "https" && hosts.contains(url.host?.lowercased() ?? "") &&
                url.user == nil && url.password == nil && (url.port == nil || url.port == 443)) ||
               (appID == Policy.codexID ? ["app","codex","chatgpt"] : ["app","claude"]).contains(url.scheme ?? "")
    }

    mutating func read() -> DesktopReplySample {
        guard appID == Policy.codexID || appID == Policy.claudeID else { return DesktopReplySample(.unsafePage) }
        var node = editor, page: N?, web = false, insideMain = false
        var roots = [N](), brokenPath = false, inToolbar = false
        let field = editor.chatBounds
        for _ in 0..<32 {
            guard Date() < deadline else { return DesktopReplySample(.limit) }
            guard let parent = node.parentInChat, let t = parent.traits, !t.hidden, !t.protected,
                  !["AXDialog","AXSheet","AXApplication","AXMenu"].contains(t.role),
                  !["AXLandmarkNavigation","AXLandmarkComplementary","AXDialog"].contains(t.subrole)
            else { return DesktopReplySample(.noAncestry) }
            if t.role == "AXToolbar" { inToolbar = true }
            let isWindow = t.role == "AXWindow"
            if isWindow && !CFEqual(window,parent.identity) { return DesktopReplySample(.changed) }
            if !insideMain {
                if let siblings = parent.childrenInChat, siblings.count <= 2000,
                   let index = siblings.firstIndex(where:{ CFEqual(node.identity,$0.identity) }) {
                    // A native split view and a web flex layout can expose the
                    // conversation after the editor in accessibility order.
                    let preceding = siblings[..<index].reversed()
                    if siblings.count <= 16 {
                        for adjacent in Array(preceding.prefix(6)) + Array(siblings[(index+1)...].prefix(6)) {
                            consider(adjacent,field:field,depth:2)
                        }
                    }
                    if remaining < 0 || Date() >= deadline { return DesktopReplySample(.limit) }
                    if candidates.count > 1 { return DesktopReplySample(.ambiguous) }
                    if !isWindow { roots.append(contentsOf:preceding) }
                } else { brokenPath = true }
                insideMain = t.subrole == "AXLandmarkMain" || !candidates.isEmpty
            }
            if isWindow || t.role == "AXWebArea" {
                page = parent
                web = !isWindow
                break
            }
            node = parent
        }
        guard let page else { return DesktopReplySample(.noAncestry) }
        let url = web ? page.pageURL : nil
        if let url, !permitted(url) { return DesktopReplySample(.unsafePage) }
        let route = ChatBaseline.route(url)
        if let before, !before.matches(page.identity,route:route) { return DesktopReplySample(.changed) }
        if let pane = candidates.first {
            if let old = before?.pane, !CFEqual(old,pane.identity), route == nil || before?.route != route {
                return DesktopReplySample(.changed)
            }
            roots = [pane]
        } else {
            // Without geometry use the ordered, composer-scoped web path.
            // Never substitute a native window or an unrelated scroll view.
            guard web, !inToolbar, before?.pane == nil else { return DesktopReplySample(.noPane) }
            guard !brokenPath else { return DesktopReplySample(.noAncestry) }
        }
        if web && page.pageURL != url { return DesktopReplySample(.changed) }
        if stop {
            var sample = DesktopReplySample(.streaming,route:route)
            sample.stopControl = true
            return sample
        }
        guard !roots.isEmpty || before == nil else { return DesktopReplySample(.noPane) }
        var result = ChatScan.inspect(roots,page:page.identity,route:route,before:before,prompt:prompt,
                                      deadline:deadline,composerFinished:sawStop && ready,sawStop:sawStop)
        result.baseline?.pane = candidates.first?.identity
        if web && page.pageURL != url { return DesktopReplySample(.changed) }
        return result
    }
}

enum DesktopChatReader {
    static func inspect<N: ChatHierarchy>(_ editor: N, window: AXUIElement, appID: String, before: ChatBaseline?,
                                          prompt: String?, sawStop: Bool = false) -> DesktopReplySample where N.Child == N {
        if appID == Policy.claudeID, before == nil || before?.claudeCount != nil,
           let page = ClaudeConversation<N>.page(of:editor) {
            var chat = ClaudeConversation<N>()
            if let result = chat.read(page:page,before:before,prompt:prompt) { return result }
        }
        if before?.claudeCount != nil { return DesktopReplySample(.disconnected) }
        var layout = ChatLayout(editor:editor,window:window,appID:appID,before:before,prompt:prompt,
                                sawStop:sawStop,deadline:Date().addingTimeInterval(0.65))
        return layout.read()
    }
    static func read(_ key: FieldID, before: ChatBaseline?, prompt: String?, sawStop: Bool,
                     returning: FieldID? = nil) -> DesktopReplySample {
        guard AXIsProcessTrusted(), [Policy.codexID,Policy.claudeID].contains(key.context),
              let window = key.composer?.window else { return DesktopReplySample(.notFocused) }
        let app = AXUIElementCreateApplication(key.pid)
        AXUIElementSetMessagingTimeout(app,0.10)
        func belongsToWindow(_ element: AXUIElement) -> Bool {
            if let owner = element.child("AXWindow") { return CFEqual(owner,window) }
            var node: AXUIElement? = element
            for _ in 0..<36 {
                guard let current = node else { break }
                if CFEqual(current,window) { return true }
                node = current.child("AXParent")
            }
            return false
        }
        if key.context == Policy.claudeID, let before, before.claudeCount != nil {
            // Claude rebuilds the editor when switching from /new to /chat.
            // Follow the original web area while its window is still open.
            let page = ClaudeConversation<AXUIElement>.page(of:key.field) ?? before.page
            func anchored() -> Bool {
                guard !IsSecureEventInputEnabled(),
                      NSRunningApplication(processIdentifier:key.pid)?.bundleIdentifier == Policy.claudeID,
                      let windows = app.attr("AXWindows") as? [AXUIElement],
                      windows.contains(where:{ CFEqual($0,window) }) else { return false }
                return belongsToWindow(page)
            }
            guard anchored() else { return DesktopReplySample(.disconnected) }
            var chat = ClaudeConversation<AXUIElement>()
            let sample = chat.read(page:page,before:before,prompt:prompt)
            guard anchored() else { return DesktopReplySample(.disconnected) }
            return sample ?? DesktopReplySample(.noPane)
        }
        if key.context == Policy.codexID, let before, before.workColumn, let prompt,
           let location = key.composer {
            func windowOpen() -> Bool {
                guard !IsSecureEventInputEnabled(),
                      NSRunningApplication(processIdentifier:key.pid)?.bundleIdentifier == Policy.codexID,
                      let windows = app.attr("AXWindows") as? [AXUIElement] else { return false }
                return windows.contains(where:{ CFEqual($0,window) })
            }
            func fromEditor(_ editor: AXUIElement) -> DesktopReplySample? {
                guard let traits = editor.traits, !traits.hidden, !traits.protected, !editor.protected,
                      belongsToWindow(editor) else { return nil }
                let result = WorkConversation.read(editor,window:window,frame:window.rect,
                                                   before:before,prompt:prompt,sawStop:sawStop)
                guard windowOpen(), belongsToWindow(editor) else { return nil }
                return result
            }
            guard windowOpen() else { return DesktopReplySample(.disconnected) }
            let original = fromEditor(key.field)
            if let original, original.user != nil ||
                ![.disconnected,.changed,.noColumn,.noAlignedPane,.noPrompt,.noText,.streaming].contains(original.status) {
                return original
            }
            // The original transcript can still be mounted after the input
            // is replaced. Never borrow another chat's Stop or Send controls.
            if let link = before.transcript, belongsToWindow(link.region), belongsToWindow(link.page),
               let pending = WorkConversation.retained(page:link.page,region:link.region,before:before,
                                                       prompt:prompt,sawStop:sawStop),
               windowOpen(), belongsToWindow(link.region),
               pending.status == .checking || pending.stopControl { return pending }
            // The old field may have been invalidated while the user was
            // away. Reopening this tab need not focus its input.
            func replacement() -> FieldID? {
                if let returning, returning != key, key.matchesReturningEditor(returning,allowRedraw:true) {
                    return returning
                }
                guard [.disconnected,.noColumn,.noAlignedPane].contains(original?.status ?? .disconnected),
                      let editor = WorkConversation.returningEditor(window:window,location:location,
                          route:before.route,identifier:{ $0.string("AXDOMIdentifier") ?? $0.string("AXIdentifier") }),
                      !CFEqual(key.field,editor) else { return nil }
                let place = ComposerLocation(window:window,role:location.role,identifier:location.identifier,bounds:editor.rect)
                return FieldID(pid:key.pid,field:editor,context:key.context,composer:place)
            }
            if windowOpen(), let key = replacement(), var resumed = fromEditor(key.field) {
                // A different chat may have reused the identical layout.
                // Its activity alone cannot vouch for the original prompt.
                guard resumed.user != nil, resumed.wholeUserBubble else { return DesktopReplySample(.left) }
                resumed.resumedEditor = key
                resumed.layout?.append("reopened=true")
                return resumed
            }
            if before.transcript != nil, let original, original.user == nil,
               [.noPrompt,.noText,.streaming].contains(original.status) { return DesktopReplySample(.left) }
            return original ?? DesktopReplySample(.left)
        }
        func focused() -> Bool {
            guard !IsSecureEventInputEnabled(),
                  NSRunningApplication(processIdentifier:key.pid)?.bundleIdentifier == key.context else { return false }
            guard let front = NSWorkspace.shared.frontmostApplication,
                  front.bundleIdentifier == key.context, front.processIdentifier == key.pid,
                  let current = app.child("AXFocusedWindow"), CFEqual(current,window),
                  let control = app.child("AXFocusedUIElement") ?? current.child("AXFocusedUIElement"),
                  !control.protected, let host = control.editingHost(composer:true,native:false),
                  CFEqual(host,key.field), !host.protected else { return false }
            return true
        }
        guard focused() else { return DesktopReplySample(.notFocused) }
        if key.context == Policy.codexID, before == nil || before?.workColumn == true {
            let sample = WorkConversation.read(key.field,window:window,frame:window.rect,
                                               before:before,prompt:prompt,sawStop:sawStop)
            guard focused() else { return DesktopReplySample(.notFocused) }
            return sample
        }
        let primary = inspect(key.field,window:window,appID:key.context,before:before,prompt:prompt,sawStop:sawStop)
        guard focused() else { return DesktopReplySample(.notFocused) }
        let result = DDReplyRecovery.read(primary,app:app,key:key,window:window,
                                          before:before,prompt:prompt,sawStop:sawStop)
        guard focused() else { return DesktopReplySample(.notFocused) }
        return result
    }
}

import AppKit
import ApplicationServices

// This adapter only runs after the recorder has verified an opted-in chat.
// It does not use the system-wide AX object, click, read a clipboard or take an image.
struct DDReplySurface {
    let pane: AXUIElement
    let tail: [AXUIElement]
    enum Origin { case adjacent, points }
    let origin: Origin
}

protocol DDVisibleNode: ChatHierarchy {
    var visibleItems: [Child]? { get }
    var historyItems: [Child]? { get }
    func rangedText() -> String?
}
extension DDVisibleNode {
    var historyItems: [Child]? { nil }
}

extension AXUIElement: DDVisibleNode {
    // Ask a scoped list about its complete rows. AXChildren sometimes
    // returns just the currently rendered subset. Never concatenate the
    // different projections of a list, which would duplicate its messages.
    var historyItems: [AXUIElement]? {
        for name in ["AXRows","AXChildrenInNavigationOrder","AXContents"] {
            if let all = attr(name) as? [AXUIElement], !all.isEmpty, all.count <= 2000 { return all }
        }
        return nil
    }
    var visibleItems: [AXUIElement]? {
        // Children of a virtualized list can be absent from AXChildren.
        // An advertised empty visible list is authoritative.
        if let visible = attr("AXVisibleChildren") as? [AXUIElement] { return visible }
        if let rows = attr("AXVisibleRows") as? [AXUIElement] { return rows }
        if let children = childrenInChat, !children.isEmpty { return children }
        if let contents = attr("AXContents") as? [AXUIElement], !contents.isEmpty { return contents }
        return attr("AXChildrenInNavigationOrder") as? [AXUIElement]
    }

    func rangedText() -> String? {
        // Called on a new, non-editable text leaf, never the window or transcript.
        guard let count = attr("AXNumberOfCharacters") as? Int, (1...65536).contains(count) else { return nil }
        var range = CFRange(location: 0, length: count)
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(self, "AXStringForRange" as CFString, parameter, &value) == .success,
              let s = value as? String, s.utf16.count == count else { return nil }
        return s
    }
}

func ddReplyExcluded(_ t: ChatTraits) -> Bool {
    t.hidden || t.protected || t.editable || t.collapsed ||
    ["AXLandmarkNavigation","AXLandmarkComplementary","AXLandmarkBanner","AXLandmarkContentInfo",
     "AXDialog","AXApplicationAlert","AXSearchField","AXSecureTextField"].contains(t.subrole) ||
    ["AXDialog","AXSheet","AXMenu","AXMenuBar","AXPopUpButton","AXDrawer","AXTextField",
     "AXTextArea","AXSecureTextField","AXTabGroup"].contains(t.role)
}

// Use the ordinary turn matcher on a second, visible-only projection. Never
// use a container's aggregate value as a reply. Position and size are AX points.
struct DDVisibleSlice<N: DDVisibleNode>: ChatElement where N.Child == N {
    let node: N
    let clip: CGRect
    // Inside the verified conversation, prefer mounted message children.
    // The sent prompt can be just above the viewport by the time a long
    // answer finishes. Never widen the column to include adjacent panes.
    var mounted = false
    // An identified transcript list defines its own scope. Electron often
    // supplies unusable child frames, while the native text remains readable.
    var semanticList = false
    var historyMode = false
    var identity: AXUIElement { node.identity }
    var traits: ChatTraits? {
        guard var t = node.traits else { return nil }
        if t.protected { return t }
        if mounted && t.role == "AXDisclosureTriangle" && !t.hidden && !t.editable {
            return ChatTraits(role:"AXDisclosureTriangle")
        }
        // AXExpanded is not uniformly meaningful on Electron group nodes.
        // Leave actual disclosures collapsed; ordinary wrappers can expose children.
        if mounted { t.collapsed = false }
        if ddReplyExcluded(t) { t.hidden = true; return t }
        if !semanticList, let r = node.chatBounds, !r.isEmpty, r.width > 1, r.height > 1,
           !r.intersects(clip) &&
            !(mounted && (historyMode || r.maxY <= clip.minY) && r.maxX > clip.minX && r.minX < clip.maxX) {
            t.hidden = true
            return t
        }
        switch t.role {
        case "AXTable", "AXOutline": return ChatTraits(role:"AXList",subrole:t.subrole)
        case "AXRow": return ChatTraits(role:"AXListItem",subrole:t.subrole)
        case "AXCell", "AXLayoutItem", "AXUnknown", "AXWebApplication": return ChatTraits(role:"AXGroup",subrole:t.subrole)
        default: return t
        }
    }
    var childrenInChat: [Self]? {
        let all = mounted ? node.childrenInChat : nil
        var children = (all?.isEmpty == false ? all : node.visibleItems) ?? []
        if historyMode, let info = node.traits,
           ["AXList","AXTable","AXOutline","AXScrollArea","AXDocument"].contains(info.role),
           let rows = node.historyItems, rows.count > children.count {
            var matched = 0
            for item in rows where matched < children.count {
                if CFEqual(item.identity,children[matched].identity) { matched += 1 }
            }
            if matched == children.count { children = rows }
        }
        guard !children.isEmpty else { return nil }
        // ChatScan rejects oversized walks. Do not silently read a suffix.
        return children.prefix(2001).map { Self(node:$0,clip:clip,mounted:mounted,semanticList:semanticList,historyMode:historyMode) }
    }
    func chatLabel() -> String { node.chatLabel() }
    func chatValue() -> String? {
        // Prefer literal AXValue for inline runs to preserve spaces.
        // Description-only native lists still use AXDescription.
        if let text = node.chatValue(), !text.isEmpty { return text }
        if semanticList, node.traits?.role == "AXStaticText" {
            let description = node.chatLabel()
            if !description.isEmpty { return description }
        }
        return node.rangedText()
    }
}

enum DDReplyLocator {
    enum Search<N: DDVisibleNode> where N.Child == N {
        case found(DDVisibleSlice<N>)
        case unavailable(DesktopReplyStatus)
    }

    // An empty contenteditable can have a zero-width text rect. Only its
    // small enclosing form on the same input path may stand in for it.
    static func inputRect<N: DDVisibleNode>(_ editor: N, page: AXUIElement,
                                                     frame: CGRect) -> CGRect? where N.Child == N {
        let raw = editor.chatBounds
        if let raw, raw.width >= 64, raw.height > 0 { return raw }
        var node = editor
        for _ in 0..<5 {
            guard let parent = node.parentInChat, !CFEqual(parent.identity,page),
                  let info = parent.traits, !ddReplyExcluded(info),
                  ["AXGroup","AXSection","AXGenericElement","AXLayoutArea","AXToolbar"].contains(info.role)
            else { return nil }
            if let r = parent.chatBounds, r.width >= 120, r.height >= 14,
               r.height <= min(240,frame.height * 0.4), r.midY > frame.midY,
               raw.map({ r.contains(CGPoint(x:$0.midX,y:$0.midY)) }) ?? true { return r }
            node = parent
        }
        return nil
    }

    // In a web flex layout the conversation can follow the composer in
    // accessibility order. Hit tests can also land on the web area itself.
    // Walk *up* the verified input path, looking at the frames of its direct
    // siblings only. Never search the rest of the window for matching text.
    static func adjacent<N: DDVisibleNode>(editor: N, page: AXUIElement, frame: CGRect,
                                          deadline: Date) -> Search<N> where N.Child == N {
        guard let field = inputRect(editor,page:page,frame:frame),
              frame.contains(CGPoint(x:field.midX,y:field.midY)) else { return .unavailable(.noColumn) }
        let column = CGRect(x:field.minX-40,y:frame.minY,width:field.width+80,
                            height:max(0,field.minY-frame.minY-2)).intersection(frame)
        guard column.height >= 90 else { return .unavailable(.noColumn) }
        var child = editor, remaining = 72
        var candidate: DDVisibleSlice<N>?
        for _ in 0..<32 {
            guard Date() < deadline else { return .unavailable(.paneLimit) }
            guard let parent = child.parentInChat, let t = parent.traits, !ddReplyExcluded(t) else {
                return .unavailable(.noAncestry)
            }
            let atPage = CFEqual(parent.identity,page)
            if !atPage && ["AXWindow","AXWebArea","AXApplication"].contains(t.role) {
                return .unavailable(.changed)
            }
            // Prefer the real path. Some virtualized views expose only
            // visible rows. In either case require the child's membership.
            var nodes = parent.childrenInChat
            if (nodes?.count ?? 0) > 2000 { return .unavailable(.paneLimit) }
            if nodes?.contains(where:{ CFEqual($0.identity,child.identity) }) != true {
                nodes = parent.visibleItems
            }
            guard let nodes, nodes.count <= 2000,
                  let index = nodes.firstIndex(where:{ CFEqual($0.identity,child.identity) }) else {
                return .unavailable(.noAncestry)
            }
            guard nodes.count - 1 <= remaining else { return .unavailable(.paneLimit) }
            remaining -= nodes.count - 1
            for (i,item) in nodes.enumerated() where i != index {
                guard Date() < deadline else { return .unavailable(.paneLimit) }
                guard let info = item.traits, !ddReplyExcluded(info),
                      ["AXGroup","AXGenericElement","AXSection","AXLayoutArea","AXScrollArea",
                       "AXList","AXDocument","AXTable","AXOutline"].contains(info.role),
                      let r = item.chatBounds, r.width >= max(120,field.width * 0.65),
                      r.minX <= field.midX, r.maxX >= field.midX,
                      abs(r.midX - field.midX) <= max(64,field.width * 0.30),
                      r.minY < field.minY - 85, r.maxY >= field.minY - 205,
                      r.maxY <= field.maxY + 120 else { continue }
                let clip = r.intersection(column)
                guard clip.height >= 85, clip.width >= field.width * 0.65 else { continue }
                // A qualifying branch at two levels can mean a split view.
                // It must never be resolved by reading both sets of messages.
                if let prior = candidate, !CFEqual(prior.identity,item.identity) {
                    return .unavailable(.ambiguous)
                }
                candidate = DDVisibleSlice(node:item,clip:clip)
            }
            if atPage {
                guard let candidate else { return .unavailable(.noAlignedPane) }
                return .found(candidate)
            }
            child = parent
        }
        return .unavailable(.paneLimit)
    }

    // Probe inside the editor column, strictly above the field. All usable
    // points must agree on one pane *and* lead to the existing chat page.
    // A hit on an unrelated window, side panel or child app cannot be a root.
    static func find<N: DDVisibleNode>(editor: N, page: AXUIElement, frame: CGRect, deadline: Date,
                                      hit: (CGPoint) -> N?) -> DDVisibleSlice<N>? where N.Child == N {
        guard let field = editor.chatBounds, field.width >= 100, field.height >= 8,
              frame.contains(CGPoint(x:field.midX,y:field.midY)) else { return nil }
        let column = CGRect(x:field.minX-32,y:frame.minY,width:field.width+64,
                            height:max(0,field.minY-frame.minY-2)).intersection(frame)
        guard column.width > 100, column.height >= 110 else { return nil }
        var result: DDVisibleSlice<N>?
        var levels = Set<Int>()
        for (i, spec) in [(0.50,52.0),(0.29,131.0),(0.72,223.0),(0.50,305.0)].enumerated() {
            let point = CGPoint(x:field.minX+field.width*CGFloat(spec.0),y:field.minY-CGFloat(spec.1))
            guard column.contains(point), Date() < deadline else { continue }
            guard let leaf = hit(point) else { continue }
            var current: N? = leaf, panel: N?, group: N?, reached = false
            for _ in 0..<28 {
                guard let item = current, Date() < deadline else { break }
                if CFEqual(item.identity,page) { reached = true; break }
                guard !CFEqual(item.identity,editor.identity),
                      let t = item.traits, !ddReplyExcluded(t),
                      !["AXApplication","AXWindow","AXWebArea"].contains(t.role) else { break }
                let scrolling = ["AXScrollArea","AXList","AXTable","AXOutline","AXDocument"].contains(t.role)
                let grouping = ["AXGroup","AXSection","AXGenericElement","AXLayoutArea"].contains(t.role)
                if (scrolling || grouping), let r = item.chatBounds, r.contains(point),
                   r.height >= 98, r.width >= field.width*0.70, r.width <= max(field.width*1.8,field.width+170),
                   abs(r.midX-field.midX) < field.width*0.28, r.minY < field.minY-90,
                   r.maxY >= field.minY-175, r.maxY <= field.maxY+80 {
                    if scrolling || t.subrole == "AXApplicationLog" { panel = item }
                    else if (r.maxY <= field.minY+4 || t.subrole == "AXLandmarkMain") && r.height >= 145 { group = item }
                }
                current = item.parentInChat
            }
            guard reached, let item = panel ?? group, let bounds = item.chatBounds else { continue }
            if let prior = result, !CFEqual(prior.identity,item.identity) { return nil }
            result = DDVisibleSlice(node:item,clip:bounds.intersection(column))
            levels.insert(i)
        }
        guard Date() < deadline, levels.count >= 2 else { return nil }
        return result
    }
}

enum DDReplyRecovery {
    static func read(_ initial: DesktopReplySample, app: AXUIElement, key: FieldID,
                     window: AXUIElement, before: ChatBaseline?, prompt: String?,
                     sawStop: Bool) -> DesktopReplySample {
        guard key.context == Policy.codexID, let base = before ?? initial.baseline else { return initial }
        guard before == nil || [.noText,.noPane,.noPrompt].contains(initial.status) else { return initial }
        func routeOK() -> Bool {
            guard let t = base.page.traits, !t.hidden, !t.protected else { return false }
            if t.role == "AXWindow" { return CFEqual(base.page,window) && base.route == nil }
            guard t.role == "AXWebArea" else { return false }
            return ChatBaseline.route(base.page.pageURL) == base.route
        }
        return inspect(initial,editor:key.field,frame:window.rect,before:before,prompt:prompt,sawStop:sawStop,
                       routeOK:routeOK) { p -> AXUIElement? in
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app,Float(p.x),Float(p.y),&hit) == .success,
                  let hit else { return nil }
            var owner: pid_t = 0
            guard AXUIElementGetPid(hit,&owner) == .success, owner == key.pid else { return nil }
            return hit
        }
    }

    // Run both the pre-send and post-send paths through the same locator.
    // A missing pre-send surface may be retried only while still composing.
    static func inspect<N: DDVisibleNode>(_ initial: DesktopReplySample, editor: N, frame: CGRect?,
                                          before: ChatBaseline?, prompt: String?, sawStop: Bool,
                                          routeOK: () -> Bool, hit: (CGPoint) -> N?) -> DesktopReplySample where N.Child == N {
        guard let base = before ?? initial.baseline else { return initial }
        if before != nil {
            guard [.noText,.noPane,.noPrompt].contains(initial.status) else { return initial }
            guard base.rendered != nil else {
                return initial.status == .noPrompt ? initial : DesktopReplySample(base.surfaceIssue)
            }
        }
        var result = initial
        func problem(_ code: DesktopReplyStatus) -> DesktopReplySample {
            if before != nil { return DesktopReplySample(code) }
            result.baseline?.surfaceIssue = code
            return result
        }
        let until = Date().addingTimeInterval(before == nil ? 0.48 : 0.65)
        guard let frame else { return problem(.noColumn) }
        guard routeOK() else { return DesktopReplySample(.changed) }
        let region: DDVisibleSlice<N>
        let origin: DDReplySurface.Origin
        let prior = before?.rendered?.origin
        let lookup: DDReplyLocator.Search<N> = prior == .points ? .unavailable(.noVisiblePane) :
            DDReplyLocator.adjacent(editor:editor,page:base.page,frame:frame,deadline:until)
        switch lookup {
        case let .found(slice):
            region = slice
            origin = .adjacent
        case let .unavailable(code):
            guard prior != .adjacent, ![.ambiguous,.changed,.paneLimit].contains(code),
                  let slice = DDReplyLocator.find(editor:editor,page:base.page,frame:frame,deadline:until,hit:hit) else {
                return problem(Date() >= until ? .paneLimit : code)
            }
            region = slice
            origin = .points
        }
        if before == nil {
            // The existing scanner's baseline collects identities only.
            let sampled = ChatScan.inspect([region],page:base.page,route:base.route,before:nil,
                                           prompt:nil,deadline:until)
            guard routeOK() else { return DesktopReplySample(.changed) }
            guard let snapshot = sampled.baseline else { return problem(sampled.status == .limit ? .paneLimit : sampled.status) }
            result.baseline?.rendered = DDReplySurface(pane:region.identity,tail:snapshot.tail,origin:origin)
            return result
        }
        guard let saved = base.rendered, CFEqual(saved.pane,region.identity), routeOK() else {
            return DesktopReplySample(.changed)
        }
        let old = ChatBaseline(page:base.page,route:base.route,tail:saved.tail)
        let sample = ChatScan.inspect([region],page:base.page,route:base.route,before:old,
                                      prompt:prompt,deadline:until,sawStop:sawStop)
        guard routeOK() else { return DesktopReplySample(.changed) }
        return sample.status == .noText ? DesktopReplySample(.noVisibleText) : sample
    }
}

// ChatGPT and local Codex share a bundle. Treat the focused composer as
// the entry point for each observation. A conversation can be a stack of
// sibling articles or groups on either side of the form in AX order.
// Rebuild the column on every read. No scrolling, clicking or whole-window
// text search. An empty initial view is a valid state for a new chat.
enum WorkConversation {
    static func openHistory(pid: pid_t, editor: FieldID?, pairs: [RecordedChat],
                            previous: WorkPageMark?, refresh: Bool = false) -> WorkVisit {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.10)
        func foreground() -> Bool {
            guard !Task.isCancelled, AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
                  let front = NSWorkspace.shared.frontmostApplication else { return false }
            return front.processIdentifier == pid && front.bundleIdentifier == Policy.codexID
        }
        guard !pairs.isEmpty, foreground(), let window = app.child("AXFocusedWindow"),
              window.attr("AXMinimized") as? Bool != true else { return WorkVisit() }
        let input: AXUIElement?
        if let editor, editor.pid == pid, editor.context == Policy.codexID,
           let form = editor.composer, CFEqual(form.window,window),
           let focus = app.child("AXFocusedUIElement"), CFEqual(focus,editor.field),
           let frame = editor.field.rect, let rect = window.rect, frame.midY > rect.midY {
            input = editor.field
        } else {
            input = returningEditor(window:window,location:nil,route:nil,
                                    identifier:{ $0.string("AXDOMIdentifier") ?? $0.string("AXIdentifier") })
        }
        guard foreground(), let input, !input.protected, let traits = input.traits,
              !traits.hidden, !traits.protected else { return WorkVisit() }
        let visit = opened(input,window:window.identity,frame:window.rect,pairs:pairs,previous:previous,refresh:refresh)
        guard foreground(), let current = app.child("AXFocusedWindow"), CFEqual(current,window) else { return WorkVisit() }
        return visit
    }

    static func opened<N: DDVisibleNode>(_ editor: N, window: AXUIElement, frame: CGRect?,
                                        pairs: [RecordedChat], previous: WorkPageMark?, refresh: Bool = false) -> WorkVisit where N.Child == N {
        guard !pairs.isEmpty else { return WorkVisit() }
        var result = WorkVisit()
        let sample = read(editor,window:window,frame:frame,before:nil,prompt:nil,sawStop:false) { page,roots,route,stop in
            let panels = roots.map { DDVisibleSlice(node:$0.node,clip:$0.clip,mounted:true,semanticList:$0.semanticList,historyMode:true) }
            func stamp() -> WorkPageMark? {
                let probe = ChatScan.inspect(panels,page:page.identity,route:route,before:nil,prompt:nil,
                                             deadline:Date().addingTimeInterval(0.8))
                guard let tail = probe.baseline?.tail, !tail.isEmpty else { return nil }
                var nodes = panels.map(\.identity) + tail
                // The outer wrappers often survive a scroll while their
                // first messages change. Check the leading path as well.
                var first = panels.last
                for _ in 0..<18 {
                    guard let item = first, let t = item.traits, !ddReplyExcluded(t),
                          !["AXStaticText","AXText","AXHeading","AXButton"].contains(t.role),
                          let head = item.childrenInChat?.first else { break }
                    nodes.append(head.identity)
                    first = head
                }
                return WorkPageMark(page:page.identity,route:route,elements:nodes,at:Date(),
                                    region:panels.first?.identity,generating:stop,leadingY:first?.node.chatBounds?.minY.rounded())
            }
            guard var mark = stamp() else { return }
            if !refresh, let previous, mark.matches(previous), mark.at.timeIntervalSince(previous.at) < 8 {
                result = WorkVisit(outcome:.unchanged,mark:previous)
                return
            }
            // A live response only disqualifies the newest turn. Earlier
            // exchanges remain available for a long-running agent task.
            guard !Task.isCancelled else { return }
            let read = ChatScan.history(panels,page:page.identity,stop:stop,deadline:Date().addingTimeInterval(8))
            guard !Task.isCancelled, let end = stamp(), mark.matches(end) else { return }
            let previousBatch = previous.flatMap { mark.sameConversationSurface($0) ? $0.context : nil }
            let continuation = previousBatch?.extending(read.rows,pairs:pairs)
            let batch = continuation ?? ChatHistoryBatch.opened(read.rows,pairs:pairs)
            mark.context = batch
            if batch != nil { mark.userNodes = read.userNodes }
            result = WorkVisit(outcome:batch != nil ? .matched : read.rows.isEmpty ? .empty : .unmatched,
                               mark:mark,batch:batch,speakers:read.speakers,completed:read.rows.filter{$0.answer != nil}.count,
                               linked:batch.map { $0.turns.count + 1 + $0.following.count } ?? 0,
                               generating:stop || read.busy,limited:read.limited,extended:continuation != nil)
        }
        return sample.status == .waiting ? result : WorkVisit()
    }

    // Only the explicit "Load older pages" command may move a chat. Use
    // native scrolling on an already matched conversation. Never synthesize
    // keystrokes, move the pointer, activate a window or change selection.
    static func olderPages(pid: pid_t, pairs: [RecordedChat], previous: WorkPageMark?) async -> WorkVisit {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.10)
        guard let window = app.child("AXFocusedWindow") else { return WorkVisit() }
        var visit = openHistory(pid:pid,editor:nil,pairs:pairs,previous:previous,refresh:true)
        guard visit.outcome == .matched, visit.batch?.anchor.answer != nil else {
            return WorkVisit(notice:"Open the selected chat with a saved exchange in view, then try again.")
        }
        let deadline = Date().addingTimeInterval(55)
        for _ in 0..<45 {
            guard !Task.isCancelled, Date() < deadline, let mark = visit.mark else { break }
            guard !visit.generating else {
                visit.notice = "Wait for the current reply to finish before loading older pages."
                break
            }
            guard moveEarlier(mark,pid:pid,app:app,window:window) else {
                visit.notice = "No more pages available through automatic scrolling. Scroll up manually or read a local export for gaps."
                break
            }
            var advanced = false
            for _ in 0..<3 {
                try? await Task.sleep(nanoseconds:550_000_000)
                guard !Task.isCancelled, Date() < deadline else { return visit }
                let next = openHistory(pid:pid,editor:nil,pairs:pairs,previous:mark)
                if next.outcome == .unchanged || next.outcome == .unavailable { continue }
                guard next.extended, next.outcome == .matched, let after = next.mark,
                      after.sameConversationSurface(mark) else {
                    visit.notice = "Stopped where the older page could no longer be verified."
                    return visit
                }
                visit = next
                advanced = true
                break
            }
            if !advanced {
                visit.notice = "No additional messages appeared. A local export can fill gaps."
                break
            }
        }
        if visit.notice == nil { visit.notice = "Scan limit reached. Load older pages again to continue." }
        return visit
    }

    private static func moveEarlier(_ mark: WorkPageMark, pid: pid_t, app: AXUIElement, window: AXUIElement) -> Bool {
        guard let region = mark.region, let frame = window.rect, let panel = region.rect,
              frame.intersects(panel), !mark.userNodes.isEmpty else { return false }
        func valid() -> Bool {
            guard !Task.isCancelled, AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
                  let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier == pid, front.bundleIdentifier == Policy.codexID,
                  let focused = app.child("AXFocusedWindow"), CFEqual(focused,window),
                  window.attr("AXMinimized") as? Bool != true,
                  let parent = region.child("AXWindow"), CFEqual(parent,window),
                  ChatBaseline.route(mark.page.pageURL) == mark.route else { return false }
            return true
        }
        guard valid() else { return false }
        let top = max(frame.minY,panel.minY)
        // Keep at least one complete overlapping exchange whenever possible.
        let earlier = mark.userNodes.prefix(3).filter { item in
            guard let r = item.rect else { return false }
            return !r.isEmpty && r.maxY < top && r.maxX > panel.minX && r.minX < panel.maxX
        }
        guard let target = earlier.dropFirst().first ?? earlier.first ?? mark.userNodes.first else { return false }
        var path = [AXUIElement](), cursor: AXUIElement? = target
        while let node = cursor, path.count < 48 {
            guard var info = node.traits else { return false }
            if info.role == "AXGroup" || info.role == "AXGenericElement" { info.collapsed = false }
            guard !ddReplyExcluded(info) else { return false }
            path.append(node)
            if CFEqual(node,region) { break }
            cursor = node.child("AXParent")
        }
        guard let root = path.last, CFEqual(root,region) else { return false }
        if !earlier.isEmpty {
            for item in path.prefix(4) where !CFEqual(item,region) {
                var actions: CFArray?
                if AXUIElementCopyActionNames(item,&actions) == .success,
                   (actions as? [String])?.contains("AXScrollToVisible") == true, valid(),
                   AXUIElementPerformAction(item,"AXScrollToVisible" as CFString) == .success { return true }
            }
        }
        // Only a scrollbar belonging to the verified message pane is
        // eligible. Leave the app alone if it exposes no such control.
        for node in path.reversed() {
            guard let bar = node.child("AXVerticalScrollBar"), bar.traits?.role == "AXScrollBar",
                  let bounds = node.rect, bounds.height > frame.height * 0.35,
                  let value = bar.attr("AXValue") as? Double, value.isFinite, value > 0, value <= 1,
                  let owner = bar.child("AXWindow"), CFEqual(owner,window), valid() else { continue }
            guard bar.writable("AXValue"), valid() else { continue }
            let amount = NSNumber(value:max(0,value-0.025))
            return AXUIElementSetAttributeValue(bar,"AXValue" as CFString,amount) == .success
        }
        return false
    }

    private static func allowed(_ url: URL?) -> Bool {
        guard let url else { return true }
        if ["app","chatgpt","codex"].contains(url.scheme ?? "") { return true }
        return url.scheme == "https" && url.user == nil && url.password == nil &&
            (url.port == nil || url.port == 443) &&
            ["chatgpt.com","www.chatgpt.com","chat.openai.com"].contains(url.host?.lowercased() ?? "")
    }

    static func earlier(key: FieldID, anchor: WorkTranscript, prompt: String, route: String?) -> [ChatHistoryTurn] {
        guard key.context == Policy.codexID, let window = key.composer?.window else { return [] }
        let app = AXUIElementCreateApplication(key.pid)
        AXUIElementSetMessagingTimeout(app,0.10)
        func attached() -> Bool {
            guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
                  NSRunningApplication(processIdentifier:key.pid)?.bundleIdentifier == key.context,
                  let windows = app.attr("AXWindows") as? [AXUIElement],
                  windows.contains(where:{ CFEqual($0,window) }),
                  let info = anchor.page.traits, !ddReplyExcluded(info) else { return false }
            let url = anchor.page.pageURL
            guard allowed(url), ChatBaseline.route(url) == route else { return false }
            var child = anchor.region
            for _ in 0..<48 {
                guard let parent = child.parentInChat else { return false }
                if CFEqual(parent,anchor.page) {
                    if CFEqual(parent,window) { return true }
                    if let holder = parent.child("AXWindow") { return CFEqual(holder,window) }
                    var node = parent
                    for _ in 0..<24 {
                        guard let outer = node.parentInChat else { return false }
                        if CFEqual(outer,window) { return true }
                        node = outer
                    }
                    return false
                }
                guard let t = parent.traits, !t.hidden, !t.editable, !t.protected,
                      !["AXLandmarkNavigation","AXLandmarkComplementary","AXDialog"].contains(t.subrole) else { return false }
                child = parent
            }
            return false
        }
        guard attached() else { return [] }
        let slice = DDVisibleSlice(node:anchor.region,clip:anchor.column,mounted:true,semanticList:anchor.semanticList)
        let result = ChatScan.earlier(slice,anchor:anchor,prompt:prompt,deadline:Date().addingTimeInterval(3))
        return attached() ? result : []
    }

    // The input can disappear independently of the messages. Re-read only
    // the previously verified message container, never a replacement panel
    // or the entire page. Validate the exact same user node again at the end.
    static func retained<N: DDVisibleNode>(page: N, region: N, before: ChatBaseline,
                                          prompt: String, sawStop: Bool) -> DesktopReplySample? where N.Child == N {
        guard let link = before.transcript, CFEqual(link.page,page.identity),
              CFEqual(link.region,region.identity), let traits = region.traits, !ddReplyExcluded(traits),
              let pageTraits = page.traits, !ddReplyExcluded(pageTraits) else { return nil }
        let url = page.pageURL
        let route = ChatBaseline.route(url)
        guard allowed(url), route == before.route else { return nil }
        let slice = DDVisibleSlice(node:region,clip:link.column,mounted:true,semanticList:link.semanticList)
        let basis = ChatBaseline(page:link.page,route:route,tail:before.tail,
                                 windowOnly:before.windowOnly,workColumn:true)
        var sample = ChatScan.inspect([slice],page:link.page,route:route,before:basis,prompt:prompt,
                                      deadline:Date().addingTimeInterval(0.75),sawStop:sawStop,
                                      retainedBubble:link.bubble)
        guard sample.wholeUserBubble, let user = sample.user, CFEqual(user,link.bubble),
              page.pageURL == url else { return nil }
        sample.transcript = link
        sample.layout?.append("retained=true")
        return sample
    }

    // A tab switch can destroy the editor. Locate a replacement by role,
    // identifier and position without looking at any field's value or moving
    // focus. The normal transcript reader still has to prove the actual turn.
    static func returningEditor<N: DDVisibleNode>(window: N, location: ComposerLocation?, route: String?,
                                                  identifier: (N) -> String?) -> N? where N.Child == N {
        guard location.map({ CFEqual(window.identity,$0.window) }) ?? true,
              let frame = window.chatBounds else { return nil }
        let end = Date().addingTimeInterval(0.45)
        var budget = 180
        var found: N?
        var ambiguous = false
        let containers = Set(["AXWindow","AXWebArea","AXGroup","AXGenericElement","AXSection","AXScrollArea",
                              "AXLayoutArea","AXSplitGroup","AXWebApplication","AXUnknown","AXDocument"])
        func visit(_ node: N, depth: Int) {
            guard !ambiguous, budget > 0, Date() < end else { return }
            budget -= 1
            guard var t = node.traits, !t.hidden, !t.protected,
                  !["AXSearchField","AXSecureTextField","AXLandmarkNavigation","AXLandmarkComplementary",
                    "AXDialog","AXApplicationAlert"].contains(t.subrole) else { return }
            if location.map({ t.role == $0.role }) ?? (t.role == "AXTextArea" || t.editable), depth > 0,
               (t.editable || ["AXTextField","AXTextArea"].contains(t.role)) {
                guard let r = node.chatBounds, r.width > 10, r.height > 1,
                      frame.contains(CGPoint(x:r.midX,y:r.midY)), r.midY > frame.midY else { return }
                let candidate = ComposerLocation(window:window.identity,role:t.role,identifier:identifier(node),bounds:r)
                if let location {
                    guard (location.identifier?.isEmpty == false && candidate.identifier == location.identifier) ||
                           location.matches(candidate) else { return }
                } else {
                    guard r.width >= 100, r.maxY >= frame.maxY - min(220,frame.height * 0.36),
                          t.role == "AXTextArea" || candidate.identifier == "prompt-textarea" else { return }
                }
                if let other = found, !CFEqual(other.identity,node.identity) { ambiguous = true }
                else { found = node }
                return
            }
            // AXExpanded can be false on ordinary Electron group wrappers.
            // The native window wraps the web area in additional levels.
            if t.role == "AXGroup" || t.role == "AXGenericElement" { t.collapsed = false }
            guard depth < 48, containers.contains(t.role), !ddReplyExcluded(t) else { return }
            if t.role == "AXWebArea" {
                let url = node.pageURL
                guard allowed(url), route == nil || ChatBaseline.route(url) == route else { return }
            }
            if depth > 0, let r = node.chatBounds, !r.isEmpty, r.maxY < frame.midY { return }
            let children = node.childrenInChat
            guard let nodes = children?.isEmpty == false ? children : node.visibleItems,
                  nodes.count <= 96 else { return }
            for child in nodes.reversed() {
                visit(child,depth:depth+1)
                if budget <= 0 || ambiguous || Date() >= end { break }
            }
        }
        visit(window,depth:0)
        return ambiguous ? nil : found
    }

    static func read<N: DDVisibleNode>(_ editor: N, window: AXUIElement, frame: CGRect?,
                                       before: ChatBaseline?, prompt: String?, sawStop: Bool,
                                       visit: ((N,[DDVisibleSlice<N>],String?,Bool) -> Void)? = nil)
    -> DesktopReplySample where N.Child == N {
        let deadline = Date().addingTimeInterval(before == nil ? 0.85 : 2.0)
        guard let frame else { return DesktopReplySample(.noColumn) }
        var path = [(N,N)]()
        var node = editor, page: N?
        for _ in 0..<32 {
            guard Date() < deadline, let parent = node.parentInChat, let t = parent.traits else {
                return DesktopReplySample(.disconnected)
            }
            guard !t.protected, !t.hidden, !["AXSheet","AXDialog","AXMenu","AXApplication"].contains(t.role),
                  !["AXLandmarkNavigation","AXLandmarkComplementary","AXDialog","AXSearchField"].contains(t.subrole)
                  else { return DesktopReplySample(.unsafePage) }
            path.append((parent,node))
            if t.role == "AXWindow" && !CFEqual(parent.identity,window) { return DesktopReplySample(.changed) }
            if t.role == "AXWebArea" || t.role == "AXWindow" { page = parent; break }
            node = parent
        }
        guard let page else { return DesktopReplySample(.disconnected) }
        let url = page.pageURL
        guard allowed(url) else { return DesktopReplySample(.unsafePage) }
        let route = ChatBaseline.route(url)
        if let before {
            if let expected = before.route, route != expected {
                return DesktopReplySample(route == nil ? .disconnected : .changed)
            }
            if before.windowOnly {
                guard CFEqual(window,before.page) else { return DesktopReplySample(.changed) }
            } else if !CFEqual(before.page,page.identity) && before.route == nil && !before.allowPageRedraw {
                return DesktopReplySample(.changed)
            }
        }
        guard var field = DDReplyLocator.inputRect(editor,page:page.identity,frame:frame),
              frame.contains(CGPoint(x:field.midX,y:field.midY)) else { return DesktopReplySample(.noColumn) }
        // The editable part ends before the model picker, mic and Stop.
        // Use its compact enclosing form to include right-aligned message
        // actions, without expanding to the window or the navigation pane.
        let input = field
        for (node,_) in path.prefix(8) {
            guard !CFEqual(node.identity,page.identity), let rect = node.chatBounds,
                  rect.contains(CGPoint(x:input.midX,y:input.midY)), rect.width > field.width,
                  rect.width <= input.width + 440, rect.height <= min(230,input.height + 105),
                  rect.minX >= input.minX-140, rect.maxY <= input.maxY+95 else { continue }
            field = rect
        }
        let column = CGRect(x:field.minX-30,y:frame.minY,width:field.width+60,
                            height:max(0,field.minY-frame.minY-2)).intersection(frame)
        guard column.height >= 85 else { return DesktopReplySample(.noColumn) }
        var stop = false, ready = false, budget = 190
        var branches = [(N,CGRect)]()
        var branchArea: CGFloat = 0
        var ordered = [N]()
        var lists = [N]()
        var listBudget = 120
        var listAttempts = 0
        var facts = ["work", "list-first"]
        let types = Set(["AXGroup","AXGenericElement","AXArticle","AXSection","AXList","AXListItem",
                         "AXScrollArea","AXDocument","AXLayoutArea","AXTable","AXOutline","AXSplitGroup",
                         "AXStaticText","AXText","AXParagraph","AXHeading","AXButton","AXToolbar",
                         "AXLayoutItem","AXRow","AXCell","AXUnknown","AXWebApplication"])
        // Log only bounded role names and geometry relative to the composer.
        // Never log captions, window titles, absolute coordinates or routes.
        func role(_ t: ChatTraits) -> String {
            types.contains(t.role) || ["AXWebArea","AXWindow","AXTextArea","AXTextField"].contains(t.role) ? t.role : "other"
        }
        func detail(_ sample: DesktopReplySample) -> DesktopReplySample {
            var result = sample
            result.layout = facts + (sample.layout ?? []) + ["roots=\(branches.count)", "ordered=\(ordered.count)",
                "lists=\(lists.count)", "listAttempts=\(listAttempts)",
                "ready=\(ready)", "stop=\(stop)", "prompt=\(sample.user != nil)",
                "whole=\(sample.wholeUserBubble)", "status=\(sample.status.rawValue)"]
            return result
        }

        // The inline Question form can overlap the transcript and repeat
        // an entire paragraph. Inspect its structure only. Its text is
        // ineligible even if its own Send button is ready.
        func isQuestion(_ n: N, depth: Int) -> Bool {
            guard depth > 0, budget > 0, Date() < deadline,
                  let children = n.childrenInChat, children.count <= 14 else { return false }
            for item in children {
                guard budget > 0, Date() < deadline else { return false }
                budget -= 1
                guard let t = item.traits, !t.hidden else { continue }
                if t.editable { return true }
                if t.role == "AXButton" && item.chatLabel().lowercased() == "skip" { return true }
                if ["AXGroup","AXGenericElement","AXSection"].contains(t.role), isQuestion(item,depth:depth-1) {
                    return true
                }
            }
            return false
        }

        func inspectControls(_ n: N, _ t: ChatTraits, depth: Int) {
            guard before != nil || visit != nil, budget > 0, Date() < deadline, !ddReplyExcluded(t) else { return }
            if t.role == "AXButton" {
                let name = n.chatLabel().lowercased().split(separator:"(").first.map(String.init) ?? ""
                switch name.trimmingCharacters(in:.whitespacesAndNewlines) {
                case "stop", "stop generating", "stop response", "stop streaming", "stop answering", "stop turn", "stop working",
                     "stop agent", "stop generation", "stop generating response", "interrupt turn": stop = true
                case "send", "send prompt", "send message", "submit message", "start voice mode", "use voice mode": ready = true
                default: break
                }
                return
            }
            guard depth > 0, ["AXGroup","AXToolbar","AXGenericElement","AXSection"].contains(t.role),
                  let children = n.childrenInChat, children.count <= 12 else { return }
            for child in children {
                budget -= 1
                if let attrs = child.traits { inspectControls(child,attrs,depth:depth-1) }
            }
        }

        // OpenCLI discovers native AXList containers before reading their
        // text. Here the search is confined to eligible siblings of the
        // original composer; navigation, forms and other windows are excluded.
        // Do not guess that the biggest list in the entire window is the chat.
        func discoverLists(_ item: N, depth: Int) {
            guard listBudget > 0, depth <= 9, lists.count < 5, Date() < deadline,
                  var t = item.traits else { return }
            listBudget -= 1
            if t.role != "AXDisclosureTriangle" { t.collapsed = false }
            guard !ddReplyExcluded(t) else { return }
            if let r = item.chatBounds, !r.isEmpty, r.width > 1, r.height > 1 {
                guard r.maxX > column.minX, r.minX < column.maxX,
                      r.minY < field.minY-5 else { return }
            }
            let transcriptRole = ["AXList","AXDocument","AXScrollArea","AXTable","AXOutline"].contains(t.role) ||
                t.subrole == "AXApplicationLog"
            if transcriptRole {
                if !lists.contains(where:{ CFEqual($0.identity,item.identity) }) { lists.append(item) }
                if t.role == "AXList" { return }
            }
            let mounted = item.childrenInChat
            guard transcriptRole || ["AXGroup","AXGenericElement","AXSection","AXArticle","AXLayoutArea",
                   "AXSplitGroup","AXUnknown","AXWebApplication"].contains(t.role),
                  let children = mounted?.isEmpty == false ? mounted : item.visibleItems, children.count <= 80 else { return }
            for child in children.reversed() {
                discoverLists(child,depth:depth+1)
                if listBudget <= 0 || Date() >= deadline { break }
            }
        }

        for (parent,child) in path {
            var siblings = parent.childrenInChat
            if siblings?.contains(where:{ CFEqual($0.identity,child.identity) }) != true {
                siblings = parent.visibleItems
            }
            guard let siblings, let index = siblings.firstIndex(where:{ CFEqual($0.identity,child.identity) }) else {
                return detail(DesktopReplySample(.disconnected))
            }
            guard siblings.count <= budget else { return detail(DesktopReplySample(.paneLimit)) }
            budget -= siblings.count
            if facts.count < 80, let t = parent.traits {
                facts.append("parent " + role(t) + " children=\(siblings.count) editorIndex=\(index)")
            }
            let atWindow = parent.traits?.role == "AXWindow"
            let atMain = parent.traits?.subrole == "AXLandmarkMain"
            var level = [(Int,N,CGRect?)]()
            var levelBranches = [(N,CGRect)]()
            for (i,item) in siblings.enumerated() where i != index {
                guard Date() < deadline, budget >= 0 else { return detail(DesktopReplySample(.paneLimit)) }
                guard var t = item.traits else { continue }
                t.collapsed = false
                let rawRect = item.chatBounds
                // A zero-size AX frame is missing geometry, not evidence
                // that the semantic sibling or its descendants are absent.
                let rect = rawRect.flatMap { r in
                    r.width.isFinite && r.height.isFinite && r.width > 1 && r.height > 1 ? r : nil
                }
                if facts.count < 80 {
                    let geometry = rawRect.map { r in
                        guard r.width.isFinite, r.height.isFinite, r.width < 100000, r.height < 100000 else { return "invalidFrame" }
                        let above = r.minY < field.minY-12
                        let horizontal = r.maxX > column.minX && r.minX < column.maxX
                        return "above=\(above) overlapsX=\(horizontal) width=\(Int(r.width/50)*50) height=\(Int(r.height/50)*50)"
                    } ?? "noFrame"
                    facts.append("  " + role(t) + " " + geometry + " excluded=\(ddReplyExcluded(t))")
                }
                guard !ddReplyExcluded(t), types.contains(t.role) else { continue }
                if t.role == "AXButton" || rect.map({ $0.minY >= field.minY-52 && $0.maxY >= field.minY-5 }) == true {
                    inspectControls(item,t,depth:5)
                }
                if let r = rect {
                    let overlapsX = r.maxX > column.minX && r.minX < column.maxX
                    guard overlapsX, r.minY < field.minY-8,
                          r.maxX >= field.minX, r.minX <= field.maxX,
                          r.width <= column.width + 380 || t.subrole == "AXLandmarkMain" else { continue }
                    if (t.role == "AXGroup" || t.role == "AXSection" || t.role == "AXGenericElement"),
                       abs(r.maxY-field.minY) < 55, r.height < min(440,frame.height * 0.45),
                       isQuestion(item,depth:4) {
                        stop = true
                        continue
                    }
                    // Flat accessibility layouts may put a narrow right-
                    // aligned prompt, text and action controls beside one another.
                    level.append((i,item,r))
                    discoverLists(item,depth:0)
                    if ["AXGroup","AXGenericElement","AXArticle","AXSection","AXList","AXListItem",
                        "AXScrollArea","AXDocument","AXLayoutArea","AXTable","AXOutline","AXSplitGroup","AXUnknown","AXWebApplication"].contains(t.role),
                       r.height >= 48, r.width >= 100, r.intersects(column),
                       (r.width >= min(field.width * 0.35,160) && r.minX <= field.midX && r.maxX >= field.midX ||
                        r.minX >= column.minX-8 && r.maxX <= column.maxX+8) {
                        let clip = column.intersection(r)
                        if clip.height >= 35 { levelBranches.append((item,clip)) }
                    }
                } else if !atWindow, i < index || atMain {
                    // Some renderers expose no frames on the message groups.
                    // Only accept siblings on the authenticated editor path.
                    // The exact sent prompt and completion controls must still match.
                    level.append((i,item,nil))
                    discoverLists(item,depth:0)
                }
            }
            // A small group near the footer must never prevent discovery
            // of a larger conversation higher on the same composer path.
            // Retain one geometric level, not a mix of unrelated levels.
            let coverage = levelBranches.reduce(CGFloat(0)) { $0 + $1.1.width * $1.1.height }
            if coverage > branchArea { branches = levelBranches; branchArea = coverage }
            if !atWindow || !level.isEmpty {
                ordered.append(contentsOf:level.reversed().map { $0.1 })
            }
            if atMain && (branchArea > 0 || !lists.isEmpty) { break }
        }
        branches.sort { $0.1.maxY > $1.1.maxY }
        var overlapping = false
        for (a,b) in zip(branches,branches.dropFirst()) {
            if a.1.intersection(b.1).height > 6 { overlapping = true }
        }
        let roots = (!branches.isEmpty && !overlapping) ?
            branches.map { DDVisibleSlice(node:$0.0,clip:column,mounted:true) } :
            ordered.map { DDVisibleSlice(node:$0,clip:column,mounted:true) }
        if let visit {
            // A list inside the answer can be a bulleted paragraph. Start
            // with the whole aligned message column, never the sidebar or
            // an arbitrary set of unpositioned window siblings.
            let panels: [DDVisibleSlice<N>]
            if !branches.isEmpty && !overlapping {
                panels = roots
            } else if lists.count == 1, let list = lists.first {
                panels = [DDVisibleSlice(node:list,clip:column,mounted:true,semanticList:true)]
            } else { return DesktopReplySample(.noAlignedPane) }
            guard page.pageURL == url else { return DesktopReplySample(.changed) }
            visit(page,panels,route,stop)
            return DesktopReplySample(page.pageURL == url ? .waiting : .changed)
        }
        if roots.isEmpty && lists.isEmpty {
            if before == nil {
                return detail(DesktopReplySample(.waiting,baseline:ChatBaseline(page:window,route:route,tail:[],
                    windowOnly:true,workColumn:true),route:route))
            }
            var sample = DesktopReplySample(stop ? .streaming : .noAlignedPane,route:route)
            sample.stopControl = stop
            return detail(sample)
        }
        let basis = before.map { ChatBaseline(page:page.identity,route:$0.route,tail:$0.tail,
                                              windowOnly:$0.windowOnly,workColumn:true) }
        func inspect(_ slices: [DDVisibleSlice<N>]) -> DesktopReplySample {
            var result = ChatScan.inspect(slices,page:page.identity,route:route,before:basis,prompt:prompt,
                                          deadline:deadline,composerFinished:ready && sawStop,sawStop:sawStop)
            if before != nil, result.wholeUserBubble, let bubble = result.user,
               slices.count == 1, let region = slices.first {
                result.transcript = WorkTranscript(page:page.identity,region:region.identity,bubble:bubble,
                                                   column:column,semanticList:region.semanticList)
            }
            return result
        }
        // The older native accessibility representation can expose entire
        // messages as single static descriptions, without any speaker or
        // copy buttons. Accept only a literal two-message tail in a real
        // list, with the exact newly submitted prompt and an observed
        // generation-to-ready transition. Never flatten arbitrary groups.
        func flatList(_ list: N) -> DesktopReplySample? {
            guard let before, let prompt, list.traits?.role == "AXList", Date() < deadline else { return nil }
            let mounted = list.childrenInChat
            guard let children = mounted?.isEmpty == false ? mounted : list.visibleItems,
                  !children.isEmpty, children.count <= 2000 else { return nil }
            func message(_ item: N) -> (AXUIElement,String)? {
                guard let t = item.traits, !ddReplyExcluded(t), Date() < deadline else { return nil }
                let leaf: N
                if t.role == "AXStaticText" { leaf = item }
                else {
                    let all = item.childrenInChat
                    guard ["AXListItem","AXArticle"].contains(t.role),
                          let rows = all?.isEmpty == false ? all : item.visibleItems, rows.count == 1,
                          let first = rows.first, let a = first.traits, a.role == "AXStaticText", !ddReplyExcluded(a) else { return nil }
                    leaf = first
                }
                guard !before.tail.contains(where:{ CFEqual($0,leaf.identity) || CFEqual($0,item.identity) }) else { return nil }
                let slice = DDVisibleSlice(node:leaf,clip:column,mounted:true,semanticList:true)
                guard let value = slice.chatValue(), value.utf8.count <= Guard.maxText else { return nil }
                let cleaned = value.replacingOccurrences(of:"\r\n",with:"\n").trimmingCharacters(in:.whitespacesAndNewlines)
                guard !cleaned.isEmpty, !Guard.suspect(cleaned) else { return nil }
                return (leaf.identity,cleaned)
            }
            let target = prompt.replacingOccurrences(of:"\r\n",with:"\n").trimmingCharacters(in:.whitespacesAndNewlines)
            guard !target.isEmpty, let last = children.last, let end = message(last) else { return nil }
            if end.1 == target {
                // With only the sent prompt visible, record the anchor, not
                // a response. The watcher verifies this anchor across reads.
                var sample = DesktopReplySample(.noAnswer,user:end.0,route:route)
                sample.wholeUserBubble = true
                return sample
            }
            guard children.count >= 2, let question = message(children[children.count-2]),
                  question.1 == target, !CFEqual(question.0,end.0) else { return nil }
            let complete = !stop && ready && sawStop
            var sample = DesktopReplySample(complete ? .checking : .noFinish,user:question.0,
                                            answer:complete ? end.1 : nil,route:route)
            sample.wholeUserBubble = true
            if !complete { sample.preview = end.1 }
            return sample
        }
        // Use each actual semantic list as an independent transcript
        // candidate. Exact prompt and action-boundary evidence still come
        // from ChatScan; a last text label alone is not an assistant reply.
        var semantic: DesktopReplySample?
        if before != nil {
            for list in lists where Date() < deadline {
                listAttempts += 1
                var candidate = inspect([DDVisibleSlice(node:list,clip:column,mounted:true,semanticList:true)])
                if [.noPrompt,.noText,.noAnswer,.noFinish].contains(candidate.status),
                   let flat = flatList(list) { candidate = flat }
                guard candidate.user != nil else { continue }
                if let previous = semantic, let a = previous.user, let b = candidate.user, !CFEqual(a,b) {
                    return detail(DesktopReplySample(.ambiguous,route:route))
                }
                if semantic == nil || candidate.answer != nil { semantic = candidate }
            }
        }
        var sample: DesktopReplySample
        if let semantic, semantic.answer != nil || (stop && semantic.wholeUserBubble) {
            sample = semantic
        } else if before == nil, lists.count == 1, let list = lists.first {
            listAttempts += 1
            sample = inspect([DDVisibleSlice(node:list,clip:column,mounted:true,semanticList:true)])
            if sample.baseline?.tail.isEmpty != false && !roots.isEmpty { sample = inspect(roots) }
        } else if roots.isEmpty {
            sample = semantic ?? DesktopReplySample(.noAlignedPane,route:route)
        } else {
            sample = inspect(roots)
            if !branches.isEmpty, !overlapping, before != nil, sample.user == nil,
               [.noPrompt,.noText,.noAnswer].contains(sample.status), !ordered.isEmpty, Date() < deadline {
                sample = inspect(ordered.map { DDVisibleSlice(node:$0,clip:column,mounted:true) })
            }
            if sample.user == nil, let semantic { sample = semantic }
        }
        guard page.pageURL == url, Date() < deadline else { return detail(DesktopReplySample(.disconnected)) }
        sample.baseline?.workColumn = true
        if before == nil && sample.baseline?.tail.isEmpty == true {
            sample.baseline = ChatBaseline(page:window,route:route,tail:[],windowOnly:true,workColumn:true)
        }
        if stop {
            sample.stopControl = true
            sample.route = route
            // A previously completed reply cannot establish a fresh echo.
            if sample.status == .checking {
                if before?.windowOnly != true { sample.preview = sample.answer }
                else { sample.wholeUserBubble = false }
            }
            sample.answer = nil
            sample.status = .streaming
        }
        return detail(sample)
    }
}

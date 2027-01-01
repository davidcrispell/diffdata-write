import Foundation
import Darwin

// A local Codex client may only have timestamped rollout events. Filter for direct
// interactive sessions. Never treat arbitrary response_item / role:user blocks as prompts.
enum CodexChannel {
    case desktop, terminal, ignored
    static func classify(_ row: Data, desktopOnly: Bool = false) -> CodexChannel {
        guard let meta = try? JSONSerialization.jsonObject(with:row) as? [String:Any],
              meta["type"] as? String == "session_meta", let header = meta["payload"] as? [String:Any],
              let source = (header["source"] as? String)?.lowercased(),
              header["parent_thread_id"] is String == false,
              header["agent_role"] is String == false else { return .ignored }
        let who = (header["originator"] as? String ?? "").lowercased()
        // Both clients can produce non-interactive rollouts. Older direct
        // sessions omit thread_source.
        if let kind = header["thread_source"], !(kind is NSNull), (kind as? String) != "user" { return .ignored }
        let standalone = ["parent_thread_id","agent_role","forked_from_id"].allSatisfy {
            header[$0] == nil || header[$0] is NSNull
        }
        if desktopOnly {
            // Generic vscode/app_server headers also occur in unrelated IDEs.
            // A desktop trial cannot admit those, terminal turns or forks.
            guard let id = header["id"] as? String, UUID(uuidString:id) != nil,
                  standalone,
                  header["session_id"] == nil || header["session_id"] as? String == id,
                  ["vscode","desktop","codex_desktop","appserver","app_server"].contains(source),
                  ["codex desktop","codex_desktop","codex-desktop"].contains(who) else { return .ignored }
            return .desktop
        }
        if source == "cli" || (source == "vscode" && ["codex-tui","codex_cli_rs"].contains(who)) {
            guard standalone else { return .ignored }
            if let session = header["session_id"], !(session is NSNull) {
                guard let raw = session as? String, let id = UUID(uuidString:raw),
                      (header["id"] as? String).flatMap(UUID.init(uuidString:)) == id else { return .ignored }
            }
            return .terminal
        }
        if ["vscode", "desktop", "codex_desktop", "appserver", "app_server"].contains(source) { return .desktop }
        return .ignored
    }

    static func identify(_ fd: Int32, thread: inout UUID?, desktopOnly: Bool = false) -> CodexChannel {
        // Consult just the metadata line when this file first grows.
        var header = Data()
        while header.count < 262144 {
            var chunk = Data(count:4096)
            let offset = off_t(header.count)
            let read = chunk.withUnsafeMutableBytes { pread(fd,$0.baseAddress,4096,offset) }
            guard read > 0 else { break }
            let bytes = chunk.prefix(read)
            if let i = bytes.firstIndex(of:10) {
                header.append(bytes[..<i])
                if let row = try? JSONSerialization.jsonObject(with:header) as? [String:Any],
                   let meta = row["payload"] as? [String:Any], let key = meta["id"] as? String {
                    thread = UUID(uuidString:key)
                }
                return classify(header,desktopOnly:desktopOnly)
            }
            header.append(bytes)
        }
        return .ignored
    }
    func parse(_ data: Data, since: Date, now: Date) -> Entry? {
        guard self != .ignored, data.range(of:Data("\"user_message\"".utf8)) != nil,
              let event = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              event["type"] as? String == "event_msg",
              let payload = event["payload"] as? [String:Any],
              payload["type"] as? String == "user_message",
              let text = payload["message"] as? String,
              let time = AgentTurn.date(event,since:since,now:now) else { return nil }
        return prompt(text,at:time)
    }
    func prompt(_ text: String, at time: Date) -> Entry? {
        guard self != .ignored, self != .terminal || Tool.allowedPrompt(text) else { return nil }
        let trimmed = text.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        let reserved = ["<environment_context>", "<permissions instructions>", "<turn_aborted>", "<subagent_notification>", "<system", "<developer", "<instructions>", "# agents.md instructions", "<user_instructions>", "<collaboration_mode>", "<automations", "<app-context>"]
        guard !reserved.contains(where:trimmed.hasPrefix), !trimmed.hasPrefix("/") else { return nil }
        let item = Entry(id:UUID(),source:self == .terminal ? Tool.codex.rawValue : Policy.chatName,method:.codex,
                         startedAt:time,updatedAt:time,fragments:[text])
        return item.valid ? item : nil
    }
}

// Desktop and newer CLI rollouts report typed items. Only a completed
// UserMessage is a submission. A response_item with role=user can contain
// injected context, and the same assistant text may occur in three formats.
// Scope this state to one file and one unbroken recording interval.
struct CodexItemTurn {
    typealias Object = [String:Any]
    enum Delivery { case unknown, legacy, items, blocked }
    private(set) var delivery = Delivery.unknown
    private var turnID: String?
    private var users = Set<String>()
    private var prompt: StreamMessage?
    private var finalText: String?
    private var progress = AssistantTimeline()
    var preview: (UUID,String)? {
        guard let id = prompt?.link?.saved, !progress.messages.isEmpty else { return nil }
        return (id,progress.messages.joined(separator:"\n\n"))
    }

    mutating func start(_ payload: Object, channel: CodexChannel, eligible: Bool) {
        self = Self()
        guard eligible else { delivery = .blocked; return }
        if let attribution = payload["turn_attribution"] as? Object,
           let trigger = attribution["turn_trigger"] as? String,
           !["composer","edit_user_message"].contains(trigger),
           !(channel == .terminal && trigger == "user") {
            delivery = .blocked
            return
        }
        turnID = payload["turn_id"] as? String
    }

    mutating func interrupt() { self = Self(); delivery = .blocked }
    mutating func selectLegacy() { if delivery == .unknown { delivery = .legacy } }

    mutating func item(_ payload: Object, channel: CodexChannel, thread: UUID?, date: Date?) -> StreamMessage? {
        guard delivery != .blocked, delivery != .legacy,
              let item = payload["item"] as? Object,
              let kind = item["type"] as? String,
              kind == "UserMessage" || kind == "AgentMessage" else { return nil }
        guard let turnID, !turnID.isEmpty, turnID == payload["turn_id"] as? String,
              let thread, let raw = payload["thread_id"] as? String, UUID(uuidString:raw) == thread,
              let date else { interrupt(); return nil }
        if kind == "UserMessage" {
            delivery = .items
            guard let id = item["id"] as? String, !id.isEmpty else { interrupt(); return nil }
            guard users.insert(id).inserted else { return nil }
            // A steering message replaces the pending parent even if it is
            // sensitive or contains no text. Never fall back to an older one.
            prompt = nil
            finalText = nil
            progress = AssistantTimeline()
            guard let parts = item["content"] as? [Object] else { return nil }
            let texts = parts.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            let text = texts.joined(separator:"\n")
            guard let entry = channel.prompt(text,at:date) else { return nil }
            let message = StreamMessage(entry:entry,thread:thread,link:TurnLink())
            prompt = message
            return message
        }
        guard let prompt, date >= prompt.entry.updatedAt else { return nil }
        finalText = nil
        guard let phase = item["phase"] as? String, phase == "final_answer" || phase == "commentary",
              AgentTurn.visible(item), AgentTurn.visible(payload),
              let parts = item["content"] as? [Object], !parts.isEmpty,
              parts.allSatisfy({ $0["type"] as? String == "Text" && $0["text"] is String && AgentTurn.visible($0) })
        else { return nil }
        let body = parts.compactMap { $0["text"] as? String }.joined()
        if phase == "commentary" { progress.observe([body]) }
        else if AssistantTimeline.allowed(body) { finalText = body }
        return nil
    }

    mutating func complete(_ payload: Object, date: Date?) -> StreamMessage? {
        defer { interrupt() }
        // Several "final" messages can precede the end of a steered turn.
        // Wait for completion and require agreement with the last one.
        guard delivery == .items, AgentTurn.visible(payload),
              payload["phase"] as? String != "commentary", payload["channel"] as? String != "commentary",
              let turnID, payload["turn_id"] as? String == turnID,
              let prompt, let date, date >= prompt.entry.updatedAt, let finalText,
              payload["last_agent_message"] == nil || payload["last_agent_message"] as? String == finalText else { return nil }
        let answer = Entry(id:UUID(),source:prompt.entry.source,method:.response,startedAt:date,updatedAt:date,
                           fragments:[finalText],replyTo:prompt.entry.id,progressMessages:progress.updates(before:finalText))
        return answer.valid ? StreamMessage(entry:answer,link:prompt.link) : nil
    }
}

struct SessionFiles {
    private let tool: Tool
    private let policy: Policy
    private let root: URL
    private let since: Date
    private let desktopOnly: Bool
    private var files = [URL: HistoryTail]()
    var progressPreviews: [(UUID,String)] { files.values.compactMap(\.progressPreview) }
    private var lastScan = Date.distantPast
    private(set) var confirmedCLI: Tool?

    init(_ tool: Tool, root: URL, policy: Policy, now: Date, desktopOnly: Bool = false) {
        self.tool = tool
        self.desktopOnly = desktopOnly
        self.policy = policy
        self.root = root
        self.since = now
        scan(initial:true)
    }
    private mutating func scan(initial: Bool) {
        guard let attrs = try? root.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey]),
              attrs.isDirectory == true, attrs.isSymbolicLink != true,
              let listing = FileManager.default.enumerator(at:root,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey],
                                                           options:[.skipsHiddenFiles,.skipsPackageDescendants]) else { return }
        for case let url as URL in listing {
            if tool == .claude {
                // Only top-level project transcripts. Never descend into
                // tool-results, subagents or session attachment folders.
                if listing.level >= 2 { listing.skipDescendants() }
                guard listing.level == 2, UUID(uuidString:url.deletingPathExtension().lastPathComponent) != nil else { continue }
            } else if !url.lastPathComponent.hasPrefix("rollout-") { continue }
            guard url.pathExtension == "jsonl", files[url] == nil,
                  let attr = try? url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey]),
                  attr.isRegularFile == true, attr.isSymbolicLink != true else { continue }
            files[url] = HistoryTail(tool,at:url,now:since,session:true,newFile:!initial,desktopOnly:desktopOnly)
        }
    }
    mutating func poll(allowTerminal: Bool, now: Date = Date(), drain: Bool = false) -> [StreamMessage] {
        if drain || now.timeIntervalSince(lastScan) >= 2.0 {
            lastScan = now
            scan(initial:false)
        }
        var entries = [StreamMessage]()
        for url in Array(files.keys) {
            var s = stat()
            guard lstat(url.path,&s) == 0, (s.st_mode & S_IFMT) == S_IFREG else {
                if errno == ENOENT { files.removeValue(forKey:url) }
                continue
            }
            guard files[url]?.mayHaveChanged(s) == true else { continue }
            let additions = files[url]!.messages(policy:policy,now:now,drain:drain)
            entries += additions.filter { policy.collectReplies || $0.entry.source != Tool.codex.rawValue || allowTerminal }
        }
        if entries.contains(where:{ $0.entry.source == tool.rawValue && !$0.requiresHistory && !$0.entry.method.isReply }) {
            confirmedCLI = tool
        }
        return entries.sorted { $0.entry.updatedAt < $1.entry.updatedAt }
    }
}

// One field observation can precede or follow the submission in a local session.
// Match each pair once. Two identical user submissions still remain two records.
struct PromptPairs {
    private struct Seen { let id: UUID; let source: String; let text: String; let method: Entry.Method; let at: Date }
    private var recent = [Seen]()
    private var paired = Set<UUID>()
    mutating func clear() { recent.removeAll(); paired.removeAll() }
    enum Action { case store, skip, confirm(UUID) }
    mutating func match(_ entry: Entry, now: Date = Date()) -> Action {
        let submitted = (entry.source == Policy.chatName && entry.method == .codex) ||
            (entry.source == "Claude" && entry.method == .claude)
        guard entry.source == Policy.chatName || entry.source == "Claude",
              entry.fragments.count == 1, submitted || (entry.method == .field && entry.edit?.fullPrompt == true) else { return .store }
        if paired.contains(entry.id) { return .skip }
        recent.removeAll { $0.id == entry.id || now.timeIntervalSince($0.at) > 30 }
        let text = entry.text.trimmingCharacters(in:.whitespacesAndNewlines)
        if let i = recent.firstIndex(where: { $0.source == entry.source && $0.method != entry.method && $0.text == text }) {
            let other = recent.remove(at:i)
            paired.insert(entry.id)
            paired.insert(other.id)
            return submitted ? .confirm(other.id) : .skip
        }
        recent.append(Seen(id:entry.id,source:entry.source,text:text,method:entry.method,at:now))
        return .store
    }
}

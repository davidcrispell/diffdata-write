import Foundation
import Darwin

enum Tool: String, CaseIterable, Codable {
    case codex = "Codex CLI"
    case claude = "Claude Code"
    var folder: String { self == .codex ? ".codex" : ".claude" }
    var path: URL {
        let env = ProcessInfo.processInfo.environment[self == .codex ? "CODEX_HOME" : "CLAUDE_CONFIG_DIR"]
        let root = env.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil } ??
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(folder)
        return root.appendingPathComponent("history.jsonl")
    }
    static func allowedPrompt(_ prompt: String) -> Bool {
        let text = prompt.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        return !["/", "!", "<system-", "<command-", "<task-notification>", "<local-command",
                 "<teammate-message", "<environment_context>", "<turn_aborted>", "<subagent_notification>",
                 "<permissions instructions>", "# agents.md instructions", "[request interrupted by user"]
            .contains(where:text.hasPrefix)
    }
    // Claude Code writes user-role records for hooks and generated summaries,
    // too. Apply the same filter to a history row and a direct session prompt.
    // Older clients omit origin. An absent entrypoint still needs corroboration
    // from history before a transcript can be attributed to the CLI.
    static func directClaudePrompt(_ row: [String:Any]) -> Bool {
        if let client = row["entrypoint"], !(client is NSNull), client as? String != "cli" { return false }
        if let origin = row["origin"], !(origin is NSNull) {
            let kind = (origin as? [String:Any])?["kind"] as? String ?? origin as? String
            guard kind == "human" || kind == "user" else { return false }
        }
        let flags = ["isMeta","isSynthetic","isApiErrorMessage","isSidechain","isCompactSummary","isVisibleInTranscriptOnly"]
        let links = ["agentId","agentName","toolUseResult","sourceToolAssistantUUID","sourceToolUseID","parentToolUseID"]
        return !flags.contains { row[$0] as? Bool == true } &&
            links.allSatisfy { row[$0] == nil || row[$0] is NSNull }
    }
    func parse(_ data: Data, since: Date, now: Date) -> Entry? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["role"] == nil, object["type"] == nil, object["message"] == nil,
              self != .claude || Self.directClaudePrompt(object),
              let time = object[self == .codex ? "ts" : "timestamp"] as? NSNumber,
              let prompt = object[self == .codex ? "text" : "display"] as? String else { return nil }
        let stamp = Date(timeIntervalSince1970: time.doubleValue / (self == .codex ? 1 : 1000))
        let boundary = (self == .codex ? floor(since.timeIntervalSince1970) : floor(since.timeIntervalSince1970 * 1000) / 1000)
        guard stamp.timeIntervalSince1970 >= boundary, stamp <= now.addingTimeInterval(2),
              Self.allowedPrompt(prompt) else { return nil }
        // No session identifiers, attachments, expanded paste data, tool results, or paths.
        let e = Entry(id: UUID(), source: rawValue, method: .prompt, startedAt: stamp, updatedAt: stamp, fragments: [prompt])
        return e.valid ? e : nil
    }
}

// Offset is reset to EOF at every Start/Resume. Only parse complete new lines.
struct HistoryTail {
    let tool: Tool
    let url: URL
    let since: Date
    private let session: Bool
    private let desktopOnly: Bool
    private var channel: CodexChannel?
    private var turn = AgentTurn()
    private var codexItems = CodexItemTurn()
    var progressPreview: (UUID,String)? {
        guard !warning else { return nil }
        return codexItems.delivery == .items ? codexItems.preview : turn.preview
    }
    private var inode: ino_t?
    private var offset: off_t = 0
    private var pending = Data()
    private var oversize = false
    private(set) var available = false
    private(set) var warning = false
    init(_ tool: Tool, at path: URL? = nil, now: Date = Date(), session: Bool = false, newFile: Bool = false,
         desktopOnly: Bool = false) {
        self.session = session
        self.desktopOnly = desktopOnly
        if desktopOnly { codexItems.interrupt() }
        self.tool = tool
        url = path ?? tool.path
        since = now
        var info = stat()
        if lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG {
            inode = info.st_ino
            offset = newFile ? 0 : info.st_size
            available = true
        } else if errno != ENOENT { warning = true }
    }
    func mayHaveChanged(_ info: stat) -> Bool {
        info.st_size != offset || inode != info.st_ino || warning
    }
    mutating func poll(now: Date = Date(), drain: Bool = false) -> [Entry] {
        messages(now:now,drain:drain).map(\.entry)
    }
    private mutating func codexLine(_ data: Data, channel: CodexChannel, policy: Policy, now: Date) -> StreamMessage? {
        guard (channel == .desktop && policy.chats) ||
              (channel == .terminal && policy.tools.contains(.codex)) else { return nil }
        guard policy.collectReplies else {
            guard channel == .terminal || policy.useEvents else { return nil }
            return channel.parse(data,since:since,now:now).map { StreamMessage(entry:$0) }
        }
        // Never decode the model input or tool outputs to find messages.
        // Preserve the old reader for legacy event_msg.user_message files.
        if data.range(of:Data("\"event_msg\"".utf8)) != nil {
            guard let row = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else {
                turn.reset(); codexItems.interrupt(); return nil
            }
            if row["type"] as? String == "event_msg", let payload = row["payload"] as? [String:Any] {
                func date(_ start: Date) -> Date? { AgentTurn.date(row,since:start,now:now) }
                switch payload["type"] as? String {
                case "task_started","turn_started":
                    turn.reset()
                    if desktopOnly {
                        guard let attribution = payload["turn_attribution"] as? [String:Any],
                              let trigger = attribution["turn_trigger"] as? String,
                              ["composer","edit_user_message"].contains(trigger)
                        else { codexItems.interrupt(); return nil }
                    }
                    codexItems.start(payload,channel:channel,eligible:date(since) != nil)
                case "turn_aborted","task_aborted","turn_failed","error":
                    codexItems.interrupt(); turn.reset()
                case "user_message":
                    codexItems.selectLegacy()
                case "item_completed":
                    guard AgentTurn.visible(row) else { codexItems.interrupt(); turn.reset(); return nil }
                    return codexItems.item(payload,channel:channel,thread:turn.thread,date:date(since))
                case "task_complete","turn_complete":
                    if codexItems.delivery == .items {
                        guard AgentTurn.visible(row) else { codexItems.interrupt(); return nil }
                        return codexItems.complete(payload,date:date(since))
                    }
                default: break
                }
            }
        }
        guard !desktopOnly, codexItems.delivery == .legacy || codexItems.delivery == .unknown else { return nil }
        return turn.consume(data,tool:.codex,channel:channel,policy:policy,since:since,now:now)
    }
    private mutating func oversizedLine() {
        turn.reset()
        // Multi-megabyte tool outputs, image inputs and compactions are
        // common between typed items. Skip only known non-event envelopes.
        // Unknown large rows may hide a new prompt and break the link.
        let prefix = String(decoding:pending.prefix(384),as:UTF8.self)
        let envelope = #"^\{\s*"timestamp"\s*:\s*"[0-9T:.\-+Z]+"\s*,\s*("ordinal"\s*:\s*\d+\s*,\s*)?"type"\s*:\s*"(response_item|compacted)"\s*,"#
        if prefix.range(of:envelope, options:.regularExpression) == nil { codexItems.interrupt() }
    }
    private mutating func parseLine(_ line: Data, policy: Policy?, now: Date) -> StreamMessage? {
        if session {
            if tool == .codex, let channel, let policy {
                return codexLine(line,channel:channel,policy:policy,now:now)
            }
            if let policy, policy.collectReplies {
                if tool == .claude && turn.thread == nil {
                    turn.thread = UUID(uuidString:url.deletingPathExtension().lastPathComponent)
                }
                return turn.consume(line,tool:tool,channel:channel,policy:policy,since:since,now:now)
            }
            guard let e = channel?.parse(line,since:since,now:now) else { return nil }
            return StreamMessage(entry:e)
        }
        guard let e = tool.parse(line,since:since,now:now) else { return nil }
        var thread: UUID?
        if policy?.collectReplies == true, let obj = try? JSONSerialization.jsonObject(with:line) as? [String:Any] {
            thread = (obj[tool == .claude ? "sessionId" : "session_id"] as? String).flatMap(UUID.init(uuidString:))
        }
        return StreamMessage(entry:e,thread:thread)
    }
    mutating func messages(policy: Policy? = nil, now: Date = Date(), drain: Bool = false) -> [StreamMessage] {
        let fd = open(url.path, O_RDONLY | (desktopOnly ? O_NOFOLLOW_ANY : O_NOFOLLOW) | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { available = false; warning = errno != ENOENT; return [] }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), !desktopOnly || info.st_nlink == 1 else { warning = true; return [] }
        available = true
        if inode != nil && (info.st_ino != inode || info.st_size < offset) || warning {
            // Rewritten history might contain older, including paused, messages.
            inode = info.st_ino; offset = info.st_size; pending.removeAll(); oversize = false; channel = nil
            turn = AgentTurn(); codexItems = CodexItemTurn()
            warning = false
            return []
        }
        inode = info.st_ino
        guard info.st_size > offset else { return [] }
        if session && tool == .codex && channel == nil {
            let detected = CodexChannel.identify(fd,thread:&turn.thread,desktopOnly:desktopOnly)
            if detected != .ignored || info.st_size >= 262144 { channel = detected }
        }
        if desktopOnly && channel != .desktop {
            // A partial header may be completed on the next write. Do not
            // consume session bodies before identifying the desktop client.
            offset = info.st_size
            return []
        }
        if session && tool == .codex && channel == .ignored {
            offset = info.st_size
            pending.removeAll()
            return []
        }
        var result = [StreamMessage]()
        // Keep the high-water mark fixed, including when draining just before export.
        repeat {
            let size = Int(min(512 * 1024, info.st_size - offset))
            var data = Data(count: size)
            let position = offset
            let got = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, size, position) }
            guard got > 0 else { warning = got < 0; break }
            offset += off_t(got)
            for piece in data.prefix(got).split(separator: 10, omittingEmptySubsequences: false).dropLast() {
                if !oversize { pending.append(piece) }
                if !oversize && pending.count <= 262144 {
                    if let item = parseLine(pending,policy:policy,now:now) { result.append(item) }
                } else if !oversize { oversizedLine() }
                pending.removeAll(keepingCapacity: false)
                oversize = false
            }
            let end = data.prefix(got)
            let start = end.lastIndex(of: 10).map { $0 + 1 } ?? end.startIndex
            let tail = end[start...]
            if !oversize { pending.append(tail) }
            if pending.count > 262144 { oversizedLine(); pending.removeAll(); oversize = true }
        } while drain && offset < info.st_size
        return result
    }
}

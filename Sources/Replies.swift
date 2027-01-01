import Foundation

// These objects live only for one recording interval. A response carries the
// same link as its actual triggering prompt, even across separate file reads.
// The vault ID may differ after matching a draft or CLI history observation.
final class TurnLink {
    var saved: UUID?
    var conversation: UUID?
}

struct StreamMessage {
    let entry: Entry
    var thread: UUID? = nil
    var link: TurnLink? = nil
    var requiresHistory = false
}

// Resolve history/session duplicates once, in either arrival order. A
// session ID is an in-memory guard against conflating parallel terminals.
struct HistoryMatches {
    enum Action {
        case save
        case reuse(UUID)
        case wait
        case confirm(TurnLink, Entry?)
    }
    private struct Seen {
        let id: UUID
        let awaitingHistory: TurnLink?
        var earlyAnswer: Entry?
        let thread: UUID?
        let tool: String
        let fromHistory: Bool
        let text: String
        let at: Date
    }
    private var recent = [Seen]()
    mutating func expire(at now: Date) {
        recent.removeAll { now.timeIntervalSince($0.at) > 30 }
    }
    // Some Claude transcripts omit the client type. Only a matching CLI
    // history submission can confirm those. The transcript can arrive first.
    mutating func waitForHistory(_ answer: Entry, link: TurnLink) {
        if let i = recent.firstIndex(where:{ $0.awaitingHistory === link }) {
            recent[i].earlyAnswer = answer
        }
    }
    mutating func match(_ item: StreamMessage) -> Action {
        let e = item.entry
        guard Tool.allCases.contains(where:{ $0.rawValue == e.source }),
              e.method == .prompt || e.method == .codex || e.method == .claude else { return .save }
        let history = e.method == .prompt
        let text = e.text.trimmingCharacters(in:.whitespacesAndNewlines)
        let candidates = recent.indices.filter { i in
            let p = recent[i]
            if item.requiresHistory || p.awaitingHistory != nil {
                guard let thread = item.thread, p.thread == thread else { return false }
            }
            return p.tool == e.source && history != p.fromHistory && p.text == text &&
                abs(p.at.timeIntervalSince(e.startedAt)) <= 5 &&
                (p.thread == nil || item.thread == nil || p.thread == item.thread)
        }
        let exact = candidates.first { item.thread != nil && recent[$0].thread == item.thread }
        if let i = exact ?? (candidates.count == 1 ? candidates.first : nil) {
            let prior = recent.remove(at:i)
            if let link = prior.awaitingHistory { return .confirm(link,prior.earlyAnswer) }
            return .reuse(prior.id)
        }
        recent.append(Seen(id:e.id,awaitingHistory:item.requiresHistory ? item.link : nil,
                           thread:item.thread,tool:e.source,fromHistory:history,text:text,at:e.startedAt))
        if recent.count > 256 { recent.removeFirst() }
        return item.requiresHistory ? .wait : .save
    }
}

// Per-file state. Never join prompts and answers by "most recent app" or
// timestamps. History, role tags, tool I/O and reasoning are not replies.
struct AgentTurn {
    typealias Object = [String:Any]
    private struct Pending {
        let id: UUID
        let source: String
        let time: Date
        let link: TurnLink
        var tentative: String?
        var messageID: String?
        var progress = AssistantTimeline()

        // Keep only public narration associated with this prompt. A tool
        // boundary disqualifies the preceding text as a final answer.
        mutating func recordProgress() {
            if let tentative { progress.observe([tentative]) }
            tentative = nil
            messageID = nil
        }

        // Claude Code can append several blocks with the same message ID,
        // then issue an empty stop record. A new message never inherits text.
        mutating func update(_ text: String?, id: String?) {
            if let id, !id.isEmpty, let messageID, !messageID.isEmpty, id != messageID {
                recordProgress()
            }
            defer { messageID = id }
            guard let id, !id.isEmpty, messageID == id, let previous = tentative else {
                tentative = text
                return
            }
            guard let text, !text.isEmpty else { return }
            if text.hasPrefix(previous) { tentative = text }
            else if !previous.hasPrefix(text) { tentative = previous + "\n" + text }
        }
    }
    var preview: (UUID,String)? {
        guard let current, let id = current.link.saved, !current.progress.messages.isEmpty else { return nil }
        return (id,current.progress.messages.joined(separator:"\n\n"))
    }
    private var current: Pending?
    private var turnID: String?
    private var lastUser: String?
    var thread: UUID?

    mutating func reset() { current = nil; turnID = nil }

    private mutating func begin(_ entry: Entry, requiresHistory: Bool = false) -> StreamMessage? {
        current = nil
        guard entry.valid else { return nil }
        let link = TurnLink()
        current = Pending(id:entry.id,source:entry.source,time:entry.updatedAt,link:link)
        return StreamMessage(entry:entry,thread:thread,link:link,requiresHistory:requiresHistory)
    }

    private mutating func finish(_ text: String?, at date: Date) -> StreamMessage? {
        defer { reset() }
        guard let p = current, let text, date >= p.time else { return nil }
        let e = Entry(id:UUID(),source:p.source,method:.response,startedAt:date,updatedAt:date,
                      fragments:[text],replyTo:p.id,progressMessages:p.progress.updates(before:text))
        return e.valid ? StreamMessage(entry:e,link:p.link) : nil
    }

    // Message text sent to a tool or hidden from the conversation is never
    // public narration, even when its outer record says "assistant".
    static func visible(_ message: Object) -> Bool {
        if let recipient = message["recipient"], !(recipient is NSNull), recipient as? String != "all" { return false }
        if let channel = message["channel"] as? String, !["commentary","final"].contains(channel) { return false }
        if let phase = message["phase"] as? String, !["commentary","final_answer"].contains(phase) { return false }
        let metadata = message["metadata"] as? Object
        return message["hidden"] as? Bool != true && message["isVisibleInTranscriptOnly"] as? Bool != true &&
            message["isMeta"] as? Bool != true && message["isSynthetic"] as? Bool != true &&
            metadata?["is_visually_hidden_from_conversation"] as? Bool != true &&
            metadata?["is_user_system_message"] as? Bool != true
    }

    private static func text(_ content: Any?, type: String) -> String? {
        guard let parts = content as? [Object] else { return nil }
        let values = parts.compactMap { $0["type"] as? String == type && visible($0) ? $0["text"] as? String : nil }
        return values.isEmpty ? nil : values.joined(separator:"\n")
    }

    mutating func consume(_ data: Data, tool: Tool, channel: CodexChannel?, policy: Policy,
                          since: Date, now: Date) -> StreamMessage? {
        guard policy.collectReplies, let row = try? JSONSerialization.jsonObject(with:data) as? Object,
              let type = row["type"] as? String else { reset(); return nil }
        if type == "session_meta" { reset(); return nil }
        if tool == .codex {
            guard let channel, (channel == .desktop && policy.chats) ||
                  (channel == .terminal && policy.tools.contains(.codex)),
                  let payload = row["payload"] as? Object else { return nil }
            let kind = payload["type"] as? String
            if type == "event_msg", kind == "user_message" {
                current = nil
                if let id = payload["turn_id"] as? String { turnID = id }
                guard let prompt = channel.parse(data,since:since,now:now) else { return nil }
                return begin(prompt)
            }
            if type == "event_msg", ["task_started","turn_started"].contains(kind) {
                reset()
                turnID = payload["turn_id"] as? String
                return nil
            }
            guard current != nil else { return nil }
            if let id = payload["turn_id"] as? String, let turnID, id != turnID { reset(); return nil }
            if let id = payload["thread_id"] as? String, let thread, UUID(uuidString:id) != thread { reset(); return nil }
            if type == "event_msg", ["turn_aborted","task_aborted","turn_failed","error"].contains(kind) { reset(); return nil }
            if (type == "response_item" && ["function_call","custom_tool_call","function_call_output","custom_tool_call_output","local_shell_call"].contains(kind)) ||
                (type == "event_msg" && ["exec_command_begin","mcp_tool_call_begin","patch_apply_begin"].contains(kind)) {
                // A progress message preceding tool work is never the legacy final.
                current?.tentative = nil
                return nil
            }
            let agent = type == "event_msg" && kind == "agent_message"
            let message = type == "response_item" && kind == "message" && payload["role"] as? String == "assistant"
            let complete = type == "event_msg" && (kind == "task_complete" || kind == "turn_complete")
            guard agent || message || complete else { return nil }
            guard let date = Self.date(row,since:since,now:now), let start = current?.time, date >= start else { reset(); return nil }
            guard Self.visible(row), Self.visible(payload) else {
                if complete { reset() } else { current?.tentative = nil }
                return nil
            }
            if complete {
                guard payload["phase"] as? String != "commentary", payload["channel"] as? String != "commentary"
                else { reset(); return nil }
                return finish(payload["last_agent_message"] as? String ?? current?.tentative,at:date)
            }
            let phase = payload["phase"] as? String
            let body = agent ? payload["message"] as? String : Self.text(payload["content"],type:"output_text")
            if phase == "final_answer" { return finish(body,at:date) }
            if phase == "commentary" || (phase == nil && payload["channel"] as? String == "commentary") {
                if let body { current?.progress.observe([body]) }
                current?.tentative = nil
                return nil
            }
            // An unphased legacy message requires an explicit completion.
            current?.tentative = phase == nil ? body : nil
            return nil
        }

        guard row["isSidechain"] as? Bool != true, !(row["agentId"] is String),
              !(row["agentName"] is String) else { return nil }
        let message = row["message"] as? Object
        if (row["isMeta"] as? Bool == true && type != "system") || row["isSynthetic"] as? Bool == true ||
           row["isApiErrorMessage"] as? Bool == true || message?["model"] as? String == "<synthetic>" {
            if type == "user" || type == "assistant" { reset() }
            return nil
        }
        let blocks = message?["content"] as? [Object]
        if type == "user", blocks?.contains(where:{ $0["type"] as? String == "tool_result" }) == true {
            current?.tentative = nil
            return nil
        }
        if type == "user" {
            reset()
            let client = row["entrypoint"] as? String
            let desktop = ["claude-desktop","desktop"].contains(client)
            guard desktop ? policy.claudeDesktop : policy.tools.contains(.claude),
                  desktop || Tool.directClaudePrompt(row),
                  row["toolUseResult"] == nil,
                  message?["role"] as? String == "user",
                  let date = Self.date(row,since:since,now:now),
                  let text = message?["content"] as? String ?? Self.text(blocks,type:"text"),
                  Tool.allowedPrompt(text) else { return nil }
            if let id = row["uuid"] as? String {
                guard id != lastUser else { return nil }
                lastUser = id
            }
            let session = (row["sessionId"] as? String).flatMap(UUID.init(uuidString:))
            if let session, let thread, thread != session { return nil }
            thread = session ?? thread
            let e = Entry(id:UUID(),source:desktop ? "Claude" : Tool.claude.rawValue,method:.claude,
                          startedAt:date,updatedAt:date,fragments:[text])
            return begin(e,requiresHistory:client == nil)
        }
        guard current != nil else { return nil }
        if current?.source == Tool.claude.rawValue, let client = row["entrypoint"],
           !(client is NSNull), client as? String != "cli" { reset(); return nil }
        if let id = row["sessionId"] as? String, let thread, UUID(uuidString:id) != thread { reset(); return nil }
        if type == "system" {
            if row["subtype"] as? String == "turn_duration",
               let date = Self.date(row,since:since,now:now) { return finish(current?.tentative,at:date) }
            if ["compact_boundary","api_error","turn_aborted"].contains(row["subtype"] as? String) { reset() }
            return nil
        }
        guard type == "assistant", let message, message["role"] as? String == "assistant",
              Self.visible(row), Self.visible(message) else { return nil }
        guard let date = Self.date(row,since:since,now:now), let start = current?.time, date >= start else { reset(); return nil }
        let stop = message["stop_reason"] as? String
        let text = message["content"] as? String ?? Self.text(blocks,type:"text")
        let id = message["id"] as? String
        if stop == "tool_use" || blocks?.contains(where:{ $0["type"] as? String == "tool_use" }) == true {
            // Claude Code may split a single tool-bound message into
            // thinking, public text and tool_use rows, each marked tool_use.
            if let text { current?.update(text,id:id) }
            current?.recordProgress()
            return nil
        }
        current?.update(text,id:id)
        guard (current?.tentative?.utf8.count ?? 0) <= Guard.maxText else { reset(); return nil }
        if stop == "end_turn" || stop == "stop_sequence" { return finish(current?.tentative,at:date) }
        if stop != nil { reset(); return nil }
        return nil
    }

    static func date(_ row: Object, since: Date, now: Date) -> Date? {
        guard let raw = row["timestamp"] as? String,
              let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds:true).parse(raw))
                    ?? (try? Date.ISO8601FormatStyle().parse(raw)),
              date >= since, date <= now.addingTimeInterval(2) else { return nil }
        return date
    }
}

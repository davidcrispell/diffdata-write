import Foundation
import Darwin

// A local Codex client may only have timestamped rollout events. Filter for direct
// interactive sessions. Never treat arbitrary response_item / role:user blocks as prompts.
enum CodexChannel {
    case desktop, terminal, ignored
    static func classify(_ row: Data) -> CodexChannel {
        guard let meta = try? JSONSerialization.jsonObject(with:row) as? [String:Any],
              meta["type"] as? String == "session_meta", let header = meta["payload"] as? [String:Any],
              let source = (header["source"] as? String)?.lowercased(),
              header["parent_thread_id"] is String == false,
              header["agent_role"] is String == false else { return .ignored }
        let who = (header["originator"] as? String ?? "").lowercased()
        if source == "cli" || (source == "vscode" && ["codex-tui","codex_cli_rs"].contains(who)) { return .terminal }
        if ["vscode", "desktop", "codex_desktop", "appserver", "app_server"].contains(source) { return .desktop }
        return .ignored
    }

    static func identify(_ fd: Int32) -> CodexChannel {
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
                return classify(header)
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
              let rawDate = event["timestamp"] as? String else { return nil }
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        guard let time = fmt.date(from:rawDate) ?? ISO8601DateFormatter().date(from:rawDate),
              time >= since, time <= now.addingTimeInterval(2) else { return nil }
        let trimmed = text.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        let reserved = ["<environment_context>", "<permissions instructions>", "<turn_aborted>", "<subagent_notification>", "<system", "<developer", "<instructions>", "# agents.md instructions", "<user_instructions>", "<collaboration_mode>", "<automations", "<app-context>"]
        guard !reserved.contains(where:trimmed.hasPrefix), !trimmed.hasPrefix("/") else { return nil }
        let item = Entry(id:UUID(),source:self == .terminal ? Tool.codex.rawValue : Policy.chatName,method:.codex,
                         startedAt:time,updatedAt:time,fragments:[text])
        return item.valid ? item : nil
    }
}

struct CodexSessions {
    private let root: URL
    private let since: Date
    private var files = [URL: HistoryTail]()
    private var lastScan = Date.distantPast

    init(root: URL, now: Date) {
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
            guard url.lastPathComponent.hasPrefix("rollout-"), url.pathExtension == "jsonl",
                  files[url] == nil, let attr = try? url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey]),
                  attr.isRegularFile == true, attr.isSymbolicLink != true else { continue }
            files[url] = HistoryTail(.codex,at:url,now:since,session:true,newFile:!initial)
        }
    }
    mutating func poll(allowTerminal: Bool, now: Date = Date(), drain: Bool = false) -> [Entry] {
        if drain || now.timeIntervalSince(lastScan) >= 2.0 {
            lastScan = now
            scan(initial:false)
        }
        var entries = [Entry]()
        for url in Array(files.keys) {
            var s = stat()
            guard lstat(url.path,&s) == 0, (s.st_mode & S_IFMT) == S_IFREG else {
                if errno == ENOENT { files.removeValue(forKey:url) }
                continue
            }
            guard files[url]?.mayHaveChanged(s) == true else { continue }
            let additions = files[url]!.poll(now:now,drain:drain)
            entries += additions.filter { $0.source != Tool.codex.rawValue || allowTerminal }
        }
        return entries.sorted { $0.updatedAt < $1.updatedAt }
    }
}

// One field observation can precede or follow the submission in a local session.
// Match each pair once. Two identical user submissions still remain two records.
struct PromptPairs {
    private struct Seen { let id: UUID; let text: String; let method: Entry.Method; let at: Date }
    private var recent = [Seen]()
    private var paired = Set<UUID>()
    mutating func clear() { recent.removeAll(); paired.removeAll() }
    enum Action { case store, skip, confirm(UUID) }
    mutating func match(_ entry: Entry, now: Date = Date()) -> Action {
        guard entry.source == Policy.chatName, entry.method == .field || entry.method == .codex,
              entry.fragments.count == 1, entry.method == .codex || entry.edit?.basis.wholeComposer == true else { return .store }
        if paired.contains(entry.id) { return .skip }
        recent.removeAll { $0.id == entry.id || now.timeIntervalSince($0.at) > 30 }
        let text = entry.text.trimmingCharacters(in:.whitespacesAndNewlines)
        if let i = recent.firstIndex(where: { $0.method != entry.method && $0.text == text }) {
            let other = recent.remove(at:i)
            paired.insert(entry.id)
            paired.insert(other.id)
            return entry.method == .codex ? .confirm(other.id) : .skip
        }
        recent.append(Seen(id:entry.id,text:text,method:entry.method,at:now))
        return .store
    }
}

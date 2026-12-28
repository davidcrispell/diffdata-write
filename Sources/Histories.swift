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
    func parse(_ data: Data, since: Date, now: Date) -> Entry? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["role"] == nil, object["type"] == nil, object["message"] == nil,
              let time = object[self == .codex ? "ts" : "timestamp"] as? NSNumber,
              let prompt = object[self == .codex ? "text" : "display"] as? String else { return nil }
        let stamp = Date(timeIntervalSince1970: time.doubleValue / (self == .codex ? 1 : 1000))
        let boundary = (self == .codex ? floor(since.timeIntervalSince1970) : floor(since.timeIntervalSince1970 * 1000) / 1000)
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard stamp.timeIntervalSince1970 >= boundary, stamp <= now.addingTimeInterval(2),
              !trimmed.hasPrefix("/"), !trimmed.hasPrefix("!"), !trimmed.hasPrefix("<system-"),
              !trimmed.hasPrefix("<command-"), !trimmed.hasPrefix("<task-notification>"),
              !trimmed.hasPrefix("<local-command"), !trimmed.hasPrefix("<teammate-message>") else { return nil }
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
    private var channel: CodexChannel?
    private var inode: ino_t?
    private var offset: off_t = 0
    private var pending = Data()
    private var oversize = false
    private(set) var available = false
    private(set) var warning = false
    init(_ tool: Tool, at path: URL? = nil, now: Date = Date(), session: Bool = false, newFile: Bool = false) {
        self.session = session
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
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { available = false; warning = errno != ENOENT; return [] }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid() else { warning = true; return [] }
        available = true
        if inode != nil && (info.st_ino != inode || info.st_size < offset) || warning {
            // Rewritten history might contain older, including paused, messages.
            inode = info.st_ino; offset = info.st_size; pending.removeAll(); oversize = false; channel = nil
            warning = false
            return []
        }
        inode = info.st_ino
        guard info.st_size > offset else { return [] }
        if session && channel == nil {
            let detected = CodexChannel.identify(fd)
            if detected != .ignored || info.st_size >= 262144 { channel = detected }
        }
        var result = [Entry]()
        // Keep the high-water mark fixed, including when draining just before export.
        repeat {
            let size = Int(min(512 * 1024, info.st_size - offset))
            var data = Data(count: size)
            let position = offset
            let got = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, size, position) }
            guard got > 0 else { warning = got < 0; break }
            offset += off_t(got)
            for piece in data.prefix(got).split(separator: 10, omittingEmptySubsequences: false).dropLast() {
                pending.append(piece)
                if !oversize && pending.count <= 262144 {
                    let entry = session ? channel?.parse(pending,since:since,now:now) : tool.parse(pending,since:since,now:now)
                    if let entry { result.append(entry) }
                }
                pending.removeAll(keepingCapacity: false)
                oversize = false
            }
            let end = data.prefix(got)
            let start = end.lastIndex(of: 10).map { $0 + 1 } ?? end.startIndex
            let tail = end[start...]
            if !oversize { pending.append(tail) }
            if pending.count > 262144 { pending.removeAll(); oversize = true }
        } while drain && offset < info.st_size
        return result
    }
}

import Foundation
import CryptoKit
import Darwin

// The documented Codex hooks are a push interface, not a screen reader.
// Only a hash of the submitted prompt and the final assistant text are used.
// All transient files belong to one active recording interval.
struct CodexHookInbox {
    private struct Lease: Codable {
        let interval: UUID
        let pid: Int32
        let started: Date
        let heartbeat: Date
    }
    struct Submission: Codable {
        let promptHash: String
        let at: Date
        let verifiedDesktop: Bool
    }
    struct Completion: Codable {
        let submission: Submission
        let at: Date
        let text: String

        func parent(in entries: [Entry], since: Date) -> UUID? {
            guard submission.at >= since, at >= submission.at else { return nil }
            let matches = entries.filter { entry in
                entry.source == Policy.chatName && entry.canHaveReply && !entry.method.isEarlier &&
                    entry.updatedAt >= since && abs(entry.updatedAt.timeIntervalSince(submission.at)) <= 15 &&
                    (submission.verifiedDesktop || entry.method == .field) &&
                    CodexHookInbox.promptHash(entry.text) == submission.promptHash
            }
            // Identical prompts in concurrent threads are ambiguous. Never guess.
            return matches.count == 1 ? matches.first?.id : nil
        }
    }
    static let events = ["UserPromptSubmit", "Stop", "Interrupt"]
    private static let fm = FileManager.default
    private let root: URL
    private let lease: Lease
    private var refreshed: Date
    var since: Date { lease.started }
    private var directory: URL { root.appendingPathComponent(lease.interval.uuidString, isDirectory:true) }
    private static func location(_ base: URL) -> URL { base.appendingPathComponent("CodexHookInbox",isDirectory:true) }
    private static func digest(_ value: String) -> String {
        SHA256.hash(data:Data(value.utf8)).map { String(format:"%02x",$0) }.joined()
    }
    static func promptHash(_ value: String) -> String {
        digest(value.trimmingCharacters(in:.whitespacesAndNewlines).precomposedStringWithCanonicalMapping)
    }
    private static func isPrivate(_ path: URL, directory: Bool) -> Bool {
        var info = stat()
        return lstat(path.path,&info) == 0 && info.st_uid == getuid() &&
            (info.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG) &&
            (info.st_mode & 0o077) == 0
    }
    private static func decode<T: Decodable>(_ type: T.Type, from path: URL, limit: Int = 524288) -> T? {
        let fd = open(path.path,O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd,&info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              (info.st_mode & 0o077) == 0, info.st_size > 0, info.st_size <= limit,
              let data = try? file.readToEnd() else { return nil }
        return try? JSONDecoder().decode(type,from:data)
    }
    private static func write<T: Encodable>(_ value: T, to path: URL) throws {
        try JSONEncoder().encode(value).write(to:path,options:.atomic)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:path.path)
    }
    init(base: URL, now: Date = Date()) throws {
        root = Self.location(base)
        try Vault.makePrivate(root)
        guard Self.isPrivate(root,directory:true) else { throw CocoaError(.fileWriteNoPermission) }
        // Discard only our previous interval, including after a crash; never
        // replay completions from a paused or previous recording.
        if let old = Self.decode(Lease.self,from:root.appendingPathComponent("Active.json")) {
            let oldDir = root.appendingPathComponent(old.interval.uuidString)
            if Self.isPrivate(oldDir,directory:true) { try? Self.fm.removeItem(at:oldDir) }
        }
        lease = Lease(interval:UUID(),pid:getpid(),started:now,heartbeat:now)
        refreshed = now
        try Vault.makePrivate(directory)
        try Self.write(lease,to:root.appendingPathComponent("Active.json"))
    }
    mutating func refresh(now: Date = Date()) {
        guard now.timeIntervalSince(refreshed) >= 2 else { return }
        let current = Lease(interval:lease.interval,pid:lease.pid,started:lease.started,heartbeat:now)
        if (try? Self.write(current,to:root.appendingPathComponent("Active.json"))) != nil { refreshed = now }
    }
    func close() {
        let active = root.appendingPathComponent("Active.json")
        if Self.decode(Lease.self,from:active)?.interval == lease.interval {
            try? Self.fm.removeItem(at:active)
        }
        try? Self.fm.removeItem(at:directory)
    }
    func pending() -> Bool {
        (try? Self.fm.contentsOfDirectory(atPath:directory.path))?.contains(where:{ $0.hasSuffix(".prompt") }) == true
    }
    func completions(now: Date = Date()) -> [(URL,Completion)] {
        guard let paths = try? Self.fm.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil) else { return [] }
        return paths.filter { $0.pathExtension == "reply" }.compactMap { path in
            guard let event = Self.decode(Completion.self,from:path), event.at <= now.addingTimeInterval(2),
                  event.submission.at >= since, event.at >= event.submission.at,
                  now.timeIntervalSince(event.at) <= 30 else { try? Self.fm.removeItem(at:path); return nil }
            return (path,event)
        }
    }

    // Invoked only by a reviewed command hook. No transcript contents beyond
    // the optional session metadata header, no raw event log, no network.
    static func accept(_ data: Data, base: URL, now: Date = Date()) {
        let root = location(base)
        guard isPrivate(root,directory:true),
              let current = decode(Lease.self,from:root.appendingPathComponent("Active.json")),
              current.started <= now, abs(now.timeIntervalSince(current.heartbeat)) < 10,
              kill(current.pid,0) == 0,
              let obj = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              let event = obj["hook_event_name"] as? String, events.contains(event),
              let session = obj["session_id"] as? String, !session.isEmpty, session.utf8.count <= 256,
              let turn = obj["turn_id"] as? String, !turn.isEmpty, turn.utf8.count <= 256 else { return }
        let dir = root.appendingPathComponent(current.interval.uuidString,isDirectory:true)
        guard isPrivate(dir,directory:true) else { return }
        let key = digest(session + "\n" + turn)
        let promptFile = dir.appendingPathComponent(key + ".prompt")
        let replyFile = dir.appendingPathComponent(key + ".reply")
        switch event {
        case "UserPromptSubmit":
            guard let prompt = obj["prompt"] as? String, Tool.allowedPrompt(prompt),
                  !prompt.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  prompt.utf8.count <= Guard.maxText, !Guard.suspect(prompt) else { return }
            var desktop = false
            if let path = obj["transcript_path"] as? String, path.hasPrefix("/") {
                let fd = open(path,O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                if fd >= 0 {
                    defer { Darwin.close(fd) }
                    var info = stat()
                    guard fstat(fd,&info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else { return }
                    var thread: UUID?
                    switch CodexChannel.identify(fd,thread:&thread) {
                    case .terminal: return
                    case .desktop: desktop = true
                    case .ignored:
                        // If the file has a recognizable non-desktop session, reject it.
                        // An unavailable or not-yet-created transcript may still be paired
                        // with a unique actually recorded desktop composer submission.
                        if thread != nil { return }
                    }
                }
            }
            try? write(Submission(promptHash:promptHash(prompt),at:now,verifiedDesktop:desktop),to:promptFile)
        case "Interrupt":
            try? fm.removeItem(at:promptFile)
            try? fm.removeItem(at:replyFile)
        case "Stop":
            guard let prompt = decode(Submission.self,from:promptFile),
                  prompt.at >= current.started, prompt.at <= now else { return }
            defer { try? fm.removeItem(at:promptFile) }
            guard let answer = obj["last_assistant_message"] as? String,
                  !answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  answer.utf8.count <= Guard.maxText, !Guard.suspect(answer) else { return }
            try? write(Completion(submission:prompt,at:now,text:answer),to:replyFile)
        default: break
        }
    }
    static func run() {
        // No hook output can affect or extend the conversation.
        defer { print("{}") }
        let limit = 2 * 1024 * 1024
        var data = Data()
        while data.count <= limit {
            guard let part = try? FileHandle.standardInput.read(upToCount:min(65536,limit + 1 - data.count)) else { break }
            if part.isEmpty { break }
            data.append(part)
        }
        guard !data.isEmpty, data.count <= limit else { return }
        accept(data,base:Vault.base)
    }

    // Register user-owned hooks only when explicitly requested. Preserve every
    // unrelated handler, and let Codex review/trust the new definitions.
    static func install(executable: String, config: URL, remove: Bool = false) throws {
        let home = config.deletingLastPathComponent()
        if !fm.fileExists(atPath:home.path) { try Vault.makePrivate(home) }
        var object = [String:Any]()
        var info = stat()
        if lstat(config.path,&info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), info.st_size <= 2*1024*1024,
                  let parsed = try JSONSerialization.jsonObject(with:Data(contentsOf:config)) as? [String:Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            object = parsed
        } else if errno != ENOENT { throw CocoaError(.fileReadNoPermission) }
        var hooks = [String:Any]()
        if let existing = object["hooks"] {
            guard let dictionary = existing as? [String:Any] else { throw CocoaError(.fileReadCorruptFile) }
            hooks = dictionary
        }
        let command = "'" + executable.replacingOccurrences(of:"'",with:"'\\''") + "' --codex-reply-hook"
        for event in events {
            var groups = [[String:Any]]()
            if let existing = hooks[event] {
                guard let parsed = existing as? [[String:Any]] else { throw CocoaError(.fileReadCorruptFile) }
                groups = parsed
            }
            // Remove only our exact prior command, not any other user hook.
            groups = try groups.compactMap { group in
                guard let handlers = group["hooks"] as? [[String:Any]] else { throw CocoaError(.fileReadCorruptFile) }
                let rest = handlers.filter { !($0["type"] as? String == "command" && $0["command"] as? String == command) }
                if rest.isEmpty && rest.count != handlers.count { return nil }
                var copy = group; copy["hooks"] = rest; return copy
            }
            if !remove {
                groups.append(["hooks":[["type":"command","command":command,"timeout":event == "Interrupt" ? 3 : 5]]])
            }
            if groups.isEmpty { hooks.removeValue(forKey:event) } else { hooks[event] = groups }
        }
        object["hooks"] = hooks
        let data = try JSONSerialization.data(withJSONObject:object,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes])
        try data.write(to:config,options:.atomic)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:config.path)
    }
}

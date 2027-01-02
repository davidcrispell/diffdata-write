import Foundation
import Darwin

enum Guard {
    static let maxText = 65536
    // Treat labels as hints only. Secure controls are excluded by role before reading a value.
    static func sensitive(_ label: String) -> Bool {
        label.range(of: #"(?i)(pass(word|phrase|code|wd)|secure.?text|secret|one.?time|verification|auth(en(tication)?)?.?code|login|log.?in|sign.?in|credit.?card|card.?number|security.?code|api.?key|private.?key|access.?token|recovery|mnemonic|seed.?phrase|bank.?account|routing.?number|social.?security|\b(pin|otp|cvc|cvv|ssn|totp|2fa|mfa|search)\b)"#, options: .regularExpression) != nil
    }
    static func suspect(_ text: String) -> Bool {
        let pattern = #"(?i)(-----BEGIN [A-Z ]*PRIVATE KEY|\b(?:sk[-_]|gh[pousr]_|github_pat_|xox[baprs]-|AKIA|AIza)[a-zA-Z0-9_\-]{10,}|\bBearer\s+[A-Za-z0-9._~+/=-]{10,}|\b[\w.-]*(?:password|passwd|passphrase|secret|api[_.-]?key|token|private[_.-]?key)["']?\s*[:=]|\b\d{3}-\d{2}-\d{4}\b|(?:\d[ -]?){13,19}\b|^\s*\d{4,8}\s*$)"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }
    static func allowedApp(_ id: String) -> Bool {
        let lower = id.lowercased()
        let restricted = ["diffdata.write", "terminal", "iterm", "alacritty", "ghostty", "warp-terminal", "kitty", "wezterm", "1password", "onepassword", "keychain", "bitwarden", "dashlane", "lastpass", "password", "keepass", "authenticator", "systempreferences", "systemsettings", "securityagent", "loginwindow", "safari", "chrome", "chromium", "firefox", "brave.browser", "edgemac", "thebrowser.browser", "vivaldi", "operasoftware", "orion", "duckduckgo", "browsercompany"]
        return !id.isEmpty && !restricted.contains { lower.contains($0) }
    }
}

// A public assistant update can grow across many AX reads and disappear
// completely when the next one starts. Track the richest version in order.
// This state is in memory until the reply passes the normal completion checks.
struct AssistantTimeline {
    private(set) var messages = [String]()
    private var keys = [String]()
    private var bytes = 0
    static let limit = 2 * 1024 * 1024
    static func allowed(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= Guard.maxText && !Guard.suspect(text)
    }
    static func key(_ text: String) -> String {
        text.split(whereSeparator:\.isWhitespace).joined(separator:" ")
    }
    mutating func observe(_ snapshot: [String]) {
        var cursor = 0
        let incoming = snapshot.filter(Self.allowed)
        let words = incoming.map(Self.key)
        for (index,value) in incoming.enumerated() {
            let normalized = words[index]
            guard !normalized.isEmpty else { continue }
            if let i = keys[cursor...].firstIndex(of:normalized) { cursor = i + 1; continue }
            // The pane can remount an older update ahead of one we saw
            // live. Use the next shared message as its position in the turn.
            let remaining = keys[cursor...]
            if !remaining.isEmpty, index + 1 < words.count,
               let next = words[(index+1)...].lazy.compactMap({ remaining.firstIndex(of:$0) }).first {
                if bytes + value.utf8.count <= Self.limit {
                    messages.insert(value,at:next)
                    keys.insert(normalized,at:next)
                    bytes += value.utf8.count
                    cursor = next+1
                }
                continue
            }
            // Only the unfinished tail can be a prefix of a later snapshot.
            if cursor < keys.count, let old = keys.last,
               old.hasPrefix(normalized) || normalized.hasPrefix(old) {
                let last = keys.count - 1
                let size = bytes - messages[last].utf8.count + value.utf8.count
                if normalized.count > old.count && size <= Self.limit {
                    messages[last] = value
                    keys[last] = normalized
                    bytes = size
                }
            } else if bytes + value.utf8.count <= Self.limit {
                messages.append(value)
                keys.append(normalized)
                bytes += value.utf8.count
            }
            cursor = keys.count
        }
    }
    func updates(before final: String) -> [String]? {
        let answer = Self.key(final)
        var result = messages
        if let last = keys.last, answer.hasPrefix(last) || last.hasPrefix(answer) { result.removeLast() }
        return result.isEmpty ? nil : result
    }
    // Both readers can see a Codex desktop turn. Keep a single ordered
    // timeline when a local session confirms a previously visible reply.
    static func merged(_ visible: [String]?, _ logged: [String]?, before final: String) -> [String]? {
        guard let visible else { return logged }
        guard let logged else { return visible }
        var combined = Self()
        combined.observe(visible)
        combined.observe(logged)
        return combined.updates(before:final)
    }
    static func valid(_ list: [String]) -> Bool {
        !list.isEmpty && list.reduce(0,{ $0 + $1.utf8.count }) <= limit && list.allSatisfy(allowed)
    }
}

struct Entry: Identifiable, Codable, Equatable {
    enum Method: String, Codable {
        case field = "focused_field_change"
        case prompt = "prompt_history"
        case docs = "docs_visual_change"
        case codex = "codex_user_prompt"
        case claude = "claude_code_user_prompt"
        case response = "agent_session_reply"
        case visibleResponse = "visible_agent_reply"
        case earlierPrompt = "chatgpt_history_prompt"
        case earlierReply = "chatgpt_history_reply"
        case speech = "local_speech_recognition"
        case shared = "shared_text"

        var isReply: Bool { self == .response || self == .visibleResponse || self == .earlierReply }
        var isEarlier: Bool { self == .earlierPrompt || self == .earlierReply }

        var label: String {
            switch self {
            case .field: return "Field edit"
            case .prompt: return "Submitted prompt"
            case .docs: return "Visual estimate"
            case .codex, .claude: return "Submitted chat"
            case .response, .visibleResponse: return "Agent reply"
            case .earlierPrompt: return "Earlier prompt"
            case .earlierReply: return "Earlier reply"
            case .speech: return "Transcript"
            case .shared: return "Shared text"
            }
        }
    }

    let id: UUID
    let source: String
    let method: Method
    let startedAt: Date
    let updatedAt: Date
    // Disjoint insertions remain separate. Never fill a gap with existing text.
    let fragments: [String]
    var edit: EditSummary? = nil
    // Only a local Entry ID. No provider session or message IDs enter the vault.
    var replyTo: UUID? = nil
    var userAttached: Bool? = nil
    var audio: AudioOrigin? = nil
    var shared: SharedOrigin? = nil
    var history: ChatHistoryOrigin? = nil
    var conversationId: UUID? = nil
    var progressMessages: [String]? = nil
    // Additional context found after a live reply was saved must be
    // reviewable without changing the selection of that original reply.
    struct RecoveredUpdates: Codable, Equatable {
        let id: UUID
        let via: ChatHistoryOrigin.Via
        let messages: [String]
    }
    var recoveredUpdates: RecoveredUpdates? = nil
    var allUpdates: [String]? { recoveredUpdates?.messages ?? progressMessages }
    var text: String { fragments.joined(separator: "\n") }
    // Derive the plain-text response at the point of use. In particular,
    // never persist a second copy of unchecked history in the live reply.
    func fullResponse(excluding excluded: Set<UUID> = []) -> String? {
        guard method.isReply, fragments.count == 1, let parent = replyTo,
              !excluded.contains(id), !excluded.contains(parent),
              history.map({ !excluded.contains($0.before) }) ?? true else { return nil }
        let updates: [String]?
        if let recoveredUpdates, !excluded.contains(recoveredUpdates.id) {
            updates = recoveredUpdates.messages
        } else {
            updates = progressMessages
        }
        guard let updates else { return text }
        return (updates + [text]).joined(separator:"\n\n")
    }
    var canHaveReply: Bool {
        switch method {
        case .prompt, .codex, .claude, .earlierPrompt: return true
        case .field:
            return (source == "Claude" || source == Policy.chatName) && edit?.fullPrompt == true &&
                edit?.end == .cleared && edit?.interruption == nil && fragments.count == 1
        default: return false
        }
    }
    var valid: Bool {
        if progressMessages != nil || recoveredUpdates != nil {
            let cli = method == .response && (source == Tool.claude.rawValue || source == Tool.codex.rawValue)
            let desktop = source == Policy.chatName || (source == "Claude" && !method.isEarlier)
            guard method.isReply, userAttached != true, cli || desktop,
                  recoveredUpdates == nil || source == Policy.chatName,
                  progressMessages.map(AssistantTimeline.valid) ?? true,
                  recoveredUpdates.map({ $0.id != id && AssistantTimeline.valid($0.messages) }) ?? true else { return false }
        }
        if let history {
            guard source == Policy.chatName, conversationId != nil, history.before != id,
                  history.offset < 0 || (history.offset == 1 && replyTo == history.before) || history.offset > 1,
                  fragments.count == 1, edit == nil, userAttached == nil else { return false }
        }
        if let shared {
            guard method == .shared, shared.valid(source:source), edit == nil, audio == nil,
                  history == nil, replyTo == nil, conversationId == nil, userAttached == nil,
                  fragments.count == 1, updatedAt >= startedAt else { return false }
        } else if method == .shared { return false }
        return method.isEarlier == (history != nil) &&
        (method == .speech) == (audio != nil) &&
        (audio == nil || (edit == nil && userAttached == nil && fragments.count == 1 &&
            audio?.label == source && updatedAt >= startedAt)) &&
        method.isReply == (replyTo != nil) && replyTo != id &&
        !fragments.isEmpty && fragments.count <= 512 && text.utf8.count <= Guard.maxText &&
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !Guard.suspect(text)
    }
}

struct Vault {
    let directory: URL
    static var base: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DiffData Write", isDirectory: true)
    }
    static func makePrivate(_ dir: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let a = try fm.attributesOfItem(atPath: dir.path)
        guard a[.type] as? FileAttributeType == .typeDirectory, a[.ownerAccountID] as? UInt32 == getuid() else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    }
    init(base: URL = Vault.base) throws {
        directory = base.appendingPathComponent("Entries", isDirectory: true)
        try Self.makePrivate(base)
        try Self.makePrivate(directory)
    }
    var encoder: JSONEncoder {
        let e = JSONEncoder()
        let format = Date.ISO8601FormatStyle(includingFractionalSeconds:true)
        e.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            try value.encode(format.format(date))
        }
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }
    // Only new observations made under an accepted Focus setup have a
    // seven-day lifetime. Switching setups never changes an older row's term.
    private func path(_ id: UUID, focus: Bool = false) -> URL {
        directory.appendingPathComponent(id.uuidString + (focus ? ".focus.json" : ".json"))
    }
    static func focusID(_ file: URL) -> UUID? {
        guard file.lastPathComponent.hasSuffix(".focus.json") else { return nil }
        return UUID(uuidString:String(file.lastPathComponent.dropLast(".focus.json".count)))
    }
    func all() throws -> [Entry] { try Self.readEntries(in:directory) }
    static func readEntries(in directory:URL) throws -> [Entry] {
        let decoder = JSONDecoder()
        let precise = Date.ISO8601FormatStyle(includingFractionalSeconds:true)
        let legacy = Date.ISO8601FormatStyle()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer()
            let stamp = try value.decode(String.self)
            if let date = (try? precise.parse(stamp)) ?? (try? legacy.parse(stamp)) { return date }
            throw DecodingError.dataCorruptedError(in:value,debugDescription:"Unreadable capture time")
        }
        var modified = [UUID:Date]()
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        let entries = try urls.compactMap { url -> Entry? in
            guard url.pathExtension == "json", let id = Self.focusID(url) ?? UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isRegularFile == true,
                  try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { return nil }
            let entry = try decoder.decode(Entry.self, from: Data(contentsOf: url))
            guard entry.id == id else { throw CocoaError(.fileReadCorruptFile) }
            modified[id] = try url.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate
            return entry
        }
        return entries.sorted { a,b in
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            let m = modified[a.id] ?? a.updatedAt, n = modified[b.id] ?? b.updatedAt
            if m != n { return m > n }
            return a.id.uuidString > b.id.uuidString
        }
    }
    func put(_ entry: Entry, focus: Bool = false) throws {
        guard entry.valid else { throw CocoaError(.fileWriteInvalidFileName) }
        let limited = path(entry.id,focus:true)
        let url = focus || FileManager.default.fileExists(atPath:limited.path) ? limited : path(entry.id)
        try encoder.encode(entry).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    func remove(_ id: UUID) throws {
        for url in [path(id),path(id,focus:true)] where FileManager.default.fileExists(atPath:url.path) {
            try FileManager.default.removeItem(at:url)
        }
    }
    func export(_ entries: [Entry], to url: URL) throws {
        try export(records:WritingRecord.group(entries),to:url)
    }
    func export(records: [WritingRecord], to url: URL) throws {
        var out = Data()
        let codec = encoder
        for record in records.reversed() {
            out.append(try codec.encode(record))
            out.append(10)
        }
        try out.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

// Accessibility reports UTF-16 offsets. A field's contents and selection stay in memory.
// Only spans that can be explained by a local edit at the previous selection become eligible.
struct Snapshot {
    let value: String
    let selection: NSRange
    // Only the elapsed activity time already used by the chat reader.
    // Nil means we cannot distinguish a delayed signal from another poll.
    static let recentActivityWindow: TimeInterval = 0.85
    var activityAge: TimeInterval? = nil
    var inferredCaret = false
    // The focused Signal editor reported both an empty Quill state and a
    // zero count before its AX ancestry was verified in this very read.
    var signalStartedEmpty = false
    var valid: Bool {
        let length = value.utf16.count
        return length <= 250_000 && selection.location >= 0 && selection.location <= length &&
            selection.length >= 0 && selection.length <= length - selection.location
    }

    // Contenteditable controls can expose their empty paragraph as text.
    // Only subtract a suffix actually seen in an otherwise empty composer.
    // Ordinary whitespace, interior line breaks and punctuation are writing.
    var emptyMarker: String? {
        guard valid, value.utf16.count <= 4,
              value.utf16.allSatisfy({ [10,13,0x200b,0xfeff].contains($0) }) else { return nil }
        return value
    }
    func removingMarker(_ marker: String?) -> Snapshot {
        guard valid, let marker else { return self }
        if emptyMarker != nil { return Snapshot(value:"",selection:NSRange(location:0,length:0),inferredCaret:inferredCaret) }
        guard !marker.isEmpty, value.hasSuffix(marker) else { return self }
        let text = String(value.dropLast(marker.count))
        let start = min(selection.location,text.utf16.count)
        return Snapshot(value:text,selection:NSRange(location:start,length:min(NSMaxRange(selection),text.utf16.count)-start),
                        inferredCaret:inferredCaret)
    }
}

struct FieldDraft {
    private(set) var old: Snapshot
    private(set) var spans = [NSRange]()
    private(set) var id = UUID()
    private(set) var start: Date?
    private(set) var last: Date?
    private(set) var blocked = false
    let source: String
    private var marker: String?
    private let firstLetter: Character?
    private(set) var basis: EditSummary.Basis
    private(set) var revisions = 0
    private(set) var lastEditAtClear = false
    init(_ initial: Snapshot, source: String) {
        let padding = Policy.isChat(source) ? initial.emptyMarker : nil
        marker = padding
        basis = padding == nil ? .insertion : .draft
        old = initial.removingMarker(padding)
        self.source = source
        if source == Policy.chatName, !initial.inferredCaret, initial.valid,
           (0...Snapshot.recentActivityWindow).contains(initial.activityAge ?? .infinity),
           initial.selection == NSRange(location:initial.value.utf16.count,length:0),
           initial.value.utf16.count <= 2, initial.value.count == 1,
           let letter = initial.value.first, letter.isLetter || letter.isNumber {
            firstLetter = letter
        } else { firstLetter = nil }
    }
    // This is a hypothesis for the opted-in reply matcher only. An
    // insertion on its own is never a finalized desktop agent prompt.
    func candidateForVisibleMatch(_ saved: Entry) -> Entry? {
        guard saved.id == id, saved.source == Policy.chatName,
              saved.method == .field, saved.edit?.basis == .insertion, saved.edit?.end == .cleared,
              saved.edit?.interruption == nil, saved.fragments.count == 1, !blocked,
              spans.count == 1, saved.fragments == fragments, saved.valid else { return nil }
        // A composer can be mounted with a non-empty initial value which is
        // fully replaced while typing. Keep the original insertion untouched
        // until we see the same complete, new user bubble with a stable reply.
        // Never borrow characters from unobserved text on either side.
        let span = spans[0]
        let prefix = old.value.utf16.prefix(span.location)
        let suffix = old.value.utf16.dropFirst(NSMaxRange(span))
        let padding: (UInt16) -> Bool = { [9,10,13,32,0x200b,0xfeff,0xfffc].contains($0) }
        if prefix.allSatisfy(padding), suffix.allSatisfy(padding) {
            var candidate = saved
            candidate.edit?.visibleWhole = true
            return candidate
        }
        guard let firstLetter, revisions >= 3, saved.text.count >= 4,
              span.location == String(firstLetter).utf16.count, NSMaxRange(span) == old.value.utf16.count,
              old.value.utf16.elementsEqual((String(firstLetter)+saved.text).utf16) else { return nil }
        var edit = saved.edit
        edit?.visibleInitial = true
        let hypothesis = Entry(id:id,source:source,method:.field,startedAt:saved.startedAt,
                               updatedAt:saved.updatedAt,fragments:[old.value],edit:edit)
        return hypothesis.valid ? hypothesis : nil
    }
    enum Result { case unchanged, changed, boundary, rejected }
    func matches(_ raw: Snapshot, after prior: Snapshot? = nil) -> Bool {
        let before = prior?.removingMarker(marker) ?? old
        return raw.valid && before.value.utf16.elementsEqual(raw.removingMarker(marker).value.utf16)
    }
    func growsAtEnd(_ raw: Snapshot, after previous: Snapshot? = nil, limit: Int) -> Bool {
        guard raw.valid, raw.selection.length == 0 else { return false }
        let before = previous?.removingMarker(marker) ?? old
        let next = raw.removingMarker(marker)
        let a = before.value.utf16, b = next.value.utf16
        return before.valid && before.selection.length == 0 && (1...limit).contains(b.count-a.count) &&
            b.starts(with:a) && b.count - next.selection.location <= 4
    }

    // A prefix check on normalized values keeps a real blank line but
    // ignores the empty paragraph marker already observed in this editor.
    func appendsToPending(_ raw: Snapshot, after previous: Snapshot) -> Bool {
        guard (isChat && (basis.wholeComposer || revisedSpan(in:raw.removingMarker(marker)) != nil))
                || Policy.isDocumentEditor(source),
              measuredChange(raw,after:previous) == .addition else { return false }
        let next = raw.removingMarker(marker)
        let prior = previous.removingMarker(marker)
        return (nearComposerEnd(next) || next.selection.location == next.value.utf16.count) &&
            next.value.utf16.starts(with:prior.value.utf16)
    }

    // A stalled activity reading can also coincide with a backspace. Only
    // keep a provisional deletion inside text already attributed to this edit.
    func deletesOwnTail(_ raw: Snapshot, limit: Int) -> Bool {
        let next = raw.removingMarker(marker)
        let n = next.value.utf16.count, length = old.value.utf16.count
        guard next.valid, old.valid, !next.value.isEmpty, next.selection.length == 0,
              old.selection.length == 0, old.selection.location == length, next.selection.location == n,
              let span = spans.last, NSMaxRange(span) == length, n >= span.location,
              (1...limit).contains(length-n) else { return false }
        return old.value.utf16.starts(with:next.value.utf16)
    }

    // A longer wait is only for an established run of edits at the end of
    // this composer. It cannot be used to start a draft or cross its baseline.
    func hasActiveTail(at now: Date) -> Bool {
        guard revisions >= 3, let last, (0...1.2).contains(now.timeIntervalSince(last)),
              spans.count == 1, let owned = spans.first, owned.length >= 8 else { return false }
        let end = old.value.utf16.count
        return NSMaxRange(owned) == end && old.selection == NSRange(location:end,length:0)
    }
    func correctsOwnTail(_ raw: Snapshot) -> Bool {
        let next = raw.removingMarker(marker)
        let a = old.value.utf16, b = next.value.utf16
        guard let owned = spans.last, NSMaxRange(owned) == a.count, owned.length >= 4,
              b.count == a.count, next.selection == NSRange(location:b.count,length:0) else { return false }
        let unchanged = a.commonPrefixCount(with:b)
        return unchanged >= owned.location && (1...3).contains(a.count - unchanged)
    }

    private var isChat: Bool { Policy.isChat(source) }

    // Rich composers can count line separators differently in the AX value and
    // caret. Only use this hint for a proven tail change in the same field.
    // An off-by-one caret is common even without a visible newline.
    private func nearComposerEnd(_ value: Snapshot) -> Bool {
        guard isChat, value.valid, value.selection.length == 0 else { return false }
        let distance = value.value.utf16.count - value.selection.location
        if distance <= 1 { return true }
        guard distance <= 32 else { return false }
        var budget = 1
        for unit in value.value.utf16 where unit == 10 || unit == 13 || unit == 0x200b {
            budget += 1
            if budget >= distance { return true }
        }
        return false
    }

    // In a prefilled chat, the last placeholder can turn into the first
    // typed character without increasing the reported length. The observed
    // prefix belongs to the baseline, even after the placeholder disappears.
    private func replacesEndMarker(_ next: Snapshot) -> NSRange? {
        let a = old.value.utf16, b = next.value.utf16
        guard basis == .insertion, revisions == 0, spans.isEmpty,
              nearComposerEnd(old), nearComposerEnd(next), a.count >= 5,
              let marker = a.last, [10,13,0x200b,0xfeff].contains(marker), b.last != marker,
              (1...12).contains(b.count - a.count + 1),
              a.commonPrefixCount(with:b) == a.count - 1 else { return nil }
        let range = NSRange(location:a.count-1,length:b.count-a.count+1)
        guard let indices = Range(range,in:next.value),
              next.value[indices].utf16.contains(where:{ ![10,13,0x200b,0xfeff].contains($0) }) else { return nil }
        return range
    }

    private struct Edit {
        let start, right, end: Int
        var kind: ComposerRetry.Change {
            start == right ? .addition : start == end ? .deletion : .correction
        }
    }

    // Count only new text past the real caret. The rest of the document
    // must be unchanged on both sides, even when typing above older notes.
    func completionRemainder(_ next: Snapshot) -> Int? {
        guard Policy.isDocumentEditor(source), old.valid, next.valid,
              !old.inferredCaret, !next.inferredCaret, old.selection.length == 0, next.selection.length == 0,
              !blocked else { return nil }
        let start = old.selection.location, caret = next.selection.location
        let a = old.value.utf16, b = next.value.utf16
        let end = start + b.count - a.count
        guard (1...32).contains(caret-start), (0...24).contains(end-caret),
              b.prefix(start).elementsEqual(a.prefix(start)),
              b.dropFirst(end).elementsEqual(a.dropFirst(start)) else { return nil }
        return end-caret
    }
    func hasSuggestion(_ next: Snapshot, at now: Date) -> Bool {
        guard Policy.isDocumentEditor(source), let last, (0...0.5).contains(now.timeIntervalSince(last)),
              (1...3).contains(next.selection.location - old.selection.location),
              spans.contains(where:{ NSMaxRange($0) == old.selection.location }) else { return false }
        return (completionRemainder(next) ?? 0) > 0
    }

    // A provisional last letter can be corrected before the next input
    // timestamp. Both readings must be literal appends to the same, already
    // established draft. Only the newer reading can ever be committed.
    func revisesPendingLetter(from prior: Snapshot, to next: Snapshot) -> Bool {
        guard Policy.isDocumentEditor(source), matchesNotifiedEdit(prior), matchesNotifiedEdit(next),
              old.selection.location == old.value.utf16.count,
              (1...12).contains(prior.selection.location-old.selection.location),
              (0...3).contains(next.selection.location-prior.selection.location),
              let last = prior.value.last, last.isLetter, !next.value.isEmpty else { return false }
        let head = prior.value.dropLast()
        return next.value.starts(with:head) && next.value.dropFirst(head.count).first?.isLetter == true
    }

    // A space can capitalize the previous word before the coarse input
    // clock advances. Compare just the word that was observed growing.
    // The full candidate still has to be an edit of the original baseline.
    func capitalizedAppend(from prior: Snapshot, to next: Snapshot) -> Bool {
        let a = prior.value.utf16, b = next.value.utf16
        guard Policy.isDocumentEditor(source), !prior.inferredCaret, !next.inferredCaret,
              prior.selection == NSRange(location:a.count,length:0),
              next.selection == NSRange(location:b.count,length:0),
              (1...4).contains(b.count-a.count) else { return false }
        let start = a.commonPrefixCount(with:b)
        guard (1...32).contains(a.count-start),
              let i = Range(NSRange(location:start,length:a.count-start),in:prior.value),
              let j = Range(NSRange(location:start,length:a.count-start),in:next.value) else { return false }
        let word = prior.value[i], revised = next.value[j]
        return word.allSatisfy(\.isLetter) && word.first?.isLowercase == true &&
            revised.first?.isUppercase == true && word.dropFirst() == revised.dropFirst() &&
            word.lowercased() == revised.lowercased() &&
            next.value[j.upperBound...].first?.isWhitespace == true
    }

    // In a document, the same paragraph may be edited for hours. Reconcile
    // the last two complete values rather than stitching together samples.
    // The new caret resolves ties in repeated text. Without one, require a
    // unique insertion/deletion or a local correction inside our own span.
    private func documentEdit(from prior: Snapshot, to next: Snapshot) -> Edit? {
        guard prior.valid, next.valid, next.selection.length == 0 else { return nil }
        let a = prior.value.utf16, b = next.value.utf16
        let prefix = a.commonPrefixCount(with:b)
        let delta = b.count - a.count
        guard delta != 0 || prefix < a.count, abs(delta) <= Guard.maxText else { return nil }
        let selection = prior.selection
        let right = next.selection.location - delta
        let selected = !prior.inferredCaret && selection.length > 0
        if !next.inferredCaret, right >= 0, right <= a.count,
           a.dropFirst(right).elementsEqual(b.dropFirst(next.selection.location)) {
            if selected, NSMaxRange(selection) == right, selection.location <= prefix,
               selection.location <= next.selection.location {
                return Edit(start:selection.location,right:right,end:next.selection.location)
            }
            let start = min(prefix,right,next.selection.location)
            // Typing, paste, backspace or forward delete. A jump of the
            // caret is harmless when every pre-existing unit is accounted for.
            if start == right || start == next.selection.location {
                return Edit(start:start,right:right,end:next.selection.location)
            }
        }
        let suffix = a.dropFirst(prefix).reversed().commonPrefixCount(with:b.dropFirst(prefix).reversed())
        let oldEnd = a.count - suffix, newEnd = b.count - suffix
        let result = Edit(start:prefix,right:oldEnd,end:newEnd)
        if selected && selection.location == prefix && NSMaxRange(selection) == oldEnd { return result }
        let intact = prefix + suffix
        if prefix == oldEnd || prefix == newEnd {
            // macOS can insert an apostrophe into a contraction several
            // words back. The caret advances by one even when the user
            // typed nothing at the end of the paragraph in this sample.
            if Policy.isDocumentEditor(source), !prior.inferredCaret, !next.inferredCaret,
               delta == 1, selection.length == 0, next.selection.location == selection.location+1,
               (1...128).contains(selection.location-prefix),
               spans.contains(where:{ $0.location < prefix && NSMaxRange($0) > prefix }),
               let r = Range(NSRange(location:prefix,length:1),in:next.value),
               next.value[r] == "’" || next.value[r] == "'",
               next.value[..<r.lowerBound].last?.isLetter == true,
               next.value[r.upperBound...].first?.isLetter == true {
                return result
            }
            guard next.inferredCaret || next.selection.location == selection.location ||
                    abs(next.selection.location-newEnd) <= 2 else { return nil }
            guard intact > 0 || a.isEmpty || b.isEmpty else { return nil }
            return result
        }
        // Smart punctuation and autocorrect can change a word before
        // either caret sample. Never include an unrelated replacement
        // of a previously open note or spill into untouched text.
        guard spans.contains(where:{ $0.location <= prefix && NSMaxRange($0) >= oldEnd }) else { return nil }
        if capitalizedAppend(from:prior,to:next) { return result }
        // One sample may both correct an earlier word and add a few
        // characters at the caret. Verify the intervening text literally
        // and require both edits to be inside a single already-owned tail.
        if Policy.isDocumentEditor(source), !prior.inferredCaret, !next.inferredCaret,
           selection == NSRange(location:a.count,length:0), next.selection.location == b.count,
           (8...128).contains(a.count-prefix), (1...132).contains(b.count-prefix),
           spans.last.map({ $0.location <= prefix && NSMaxRange($0) == a.count }) == true {
            for length in 1...min(4,b.count-prefix) {
                let same = a.dropFirst(prefix).reversed().commonPrefixCount(
                    with:b.dropFirst(prefix).dropLast(length).reversed())
                if same >= 8, a.count-prefix-same <= 4, b.count-prefix-length-same <= 4 {
                    return Edit(start:prefix,right:a.count,end:b.count)
                }
            }
        }
        guard oldEnd-prefix <= 32, newEnd-prefix <= 48,
              intact >= min(4,min(a.count,b.count)) ||
                (intact > 0 && oldEnd-prefix <= 2 && newEnd-prefix <= 3) else { return nil }
        return result
    }

    // A delayed activity signal must not split an existing prompt in two.
    // Require a real edit to an already observed, fully owned composer.
    // Pre-existing text and unrelated replacements cannot start one here.
    func continuesPrompt(_ raw: Snapshot) -> Bool {
        guard basis.wholeComposer, start != nil, !blocked, old.valid, raw.valid,
              !raw.inferredCaret, raw.selection.length == 0, raw.emptyMarker == nil,
              !matches(raw) else { return false }
        if measuredChange(raw,allowLag:true) != nil || interiorPaste(raw) { return true }
        let a = old.value.utf16, b = raw.removingMarker(marker).value.utf16
        let prefix = a.commonPrefixCount(with:b)
        let suffix = a.dropFirst(prefix).reversed().commonPrefixCount(with:b.dropFirst(prefix).reversed())
        // Clicking elsewhere and editing between polls can move both ends
        // of the selection. Keep the entire later value if the unchanged
        // text anchors that edit at the newly observed caret.
        let unchanged = prefix + suffix
        return unchanged >= 12 && a.count - unchanged <= max(32,a.count/2) &&
            (prefix...(b.count-suffix)).contains(raw.selection.location)
    }

    // AX can report a paired value and selection change before the system's
    // activity age advances. Require an actual caret and exact edit geometry.
    func matchesNotifiedEdit(_ raw: Snapshot) -> Bool {
        guard !old.inferredCaret, !raw.inferredCaret, raw.valid, raw.selection.length == 0,
              raw.emptyMarker == nil, !blocked, Policy.tracksEdits(source) else { return false }
        let next = raw.removingMarker(marker)
        let right = NSMaxRange(old.selection), end = next.selection.location
        guard old.valid, right <= old.value.utf16.count,
              old.value.utf16.count - right == next.value.utf16.count - end else { return false }
        let start = min(old.selection.location,end)
        guard right != end || old.selection.length > 0 else { return false }
        return old.value.utf16.prefix(start).elementsEqual(next.value.utf16.prefix(start)) &&
            old.value.utf16.dropFirst(right).elementsEqual(next.value.utf16.dropFirst(end))
    }

    // Check the actual edit against both the last confirmed value
    // and any candidate already waiting for an activity signal.
    func measuredChange(_ raw: Snapshot, after prior: Snapshot? = nil,
                        limit: Int = Guard.maxText, allowLag: Bool = false) -> ComposerRetry.Change? {
        guard raw.valid, raw.selection.length == 0, !raw.value.isEmpty,
              raw.emptyMarker == nil || Policy.isDocumentEditor(source) else { return nil }
        let before = prior?.removingMarker(marker) ?? old
        let next = raw.removingMarker(marker)
        if Policy.isDocumentEditor(source) {
            guard abs(next.value.utf16.count-before.value.utf16.count) <= limit else { return nil }
            return documentEdit(from:before,to:next)?.kind
        }
        let composerEnd = nearComposerEnd(before) && nearComposerEnd(next)
        // After an insertion in a prefilled composer, an earlier edit
        // may create a second disjoint span. Verify an exact insertion
        // against both snapshots before accepting it for a retry.
        if basis == .insertion, !spans.isEmpty, !next.inferredCaret,
           (1...limit).contains(next.value.utf16.count-before.value.utf16.count),
           documentEdit(from:old,to:next)?.kind == .addition,
           documentEdit(from:before,to:next)?.kind == .addition { return .addition }
        if !basis.wholeComposer, revisedSpan(in:next) == nil {
            // Before the first confirmed span, only a short append
            // beyond the observed end is eligible. Never import prefill.
            guard revisions == 0, spans.isEmpty else { return nil }
            let shortAppend = composerEnd && nearComposerEnd(old) &&
                (1...12).contains(next.value.utf16.count - old.value.utf16.count) &&
                next.value.utf16.starts(with:old.value.utf16)
            guard shortAppend || replacesEndMarker(next) != nil || (old.selection.location == old.value.utf16.count &&
                                  growsAtEnd(raw,limit:12)) else { return nil }
        }
        let a = before.value.utf16, b = next.value.utf16
        let delta = b.count - a.count
        guard abs(delta) <= limit else { return nil }
        let shared = a.commonPrefixCount(with:b)
        let selection = before.selection, caret = next.selection.location
        // Rich text may expose a terminal paragraph marker just after
        // the caret. Recognize that position without stripping any text
        // from a composer whose empty state we did not observe.
        let atMarker = caret + 1 == b.count && b.last.map { [10,13,0x200b,0xfeff].contains($0) } == true
        // AX can report a new value with the previous caret for one
        // frame. Let it wait, but require a settled caret to confirm.
        let lagging = allowLag && delta > 0 && caret == a.count
        if composerEnd {
            if shared == a.count && delta > 0 { return .addition }
            if shared == b.count && delta < 0 { return .deletion }
            if (1...3).contains(a.count - shared), (1...3).contains(b.count - shared),
               shared >= 4, shared >= (spans.last?.location ?? a.count) { return .correction }
            // A placeholder for a blank paragraph may become the first
            // letter without changing the total length.
            if shared >= 4, shared == a.count - 1, (1...12).contains(b.count-shared),
               let last = a.last, [10,13,0x200b,0xfeff].contains(last) { return .correction }
        }
        if selection.length == 0, a.count - selection.location <= 1, caret == b.count || atMarker || lagging {
            if shared == a.count && delta > 0 { return .addition }
            if shared == b.count && delta < 0 { return .deletion }
            if shared >= 4, (1...12).contains(a.count - shared), (1...6).contains(b.count - shared) {
                return .correction
            }
            return nil
        }

        // A single replacement ends at the new caret. Everything after
        // it must still be the exact old suffix, even for repeated words.
        let right = caret - delta
        guard right >= 0, right <= a.count,
              a.dropFirst(right).elementsEqual(b.dropFirst(caret)) else { return nil }
        let start: Int
        if selection.length > 0 {
            guard NSMaxRange(selection) == right, selection.location <= caret,
                  selection.location <= shared else { return nil }
            start = selection.location
        } else {
            start = min(shared, right, caret)
            let removed = right - start, added = caret - start
            if selection.location != right && selection.location != start {
                // A click can land between polls. Only infer a small,
                // one-direction edit with intact text on both sides.
                guard start >= 4, b.count - caret >= 4, removed + added <= 16,
                      removed == 0 || added == 0 else { return nil }
            } else if removed > 0 && added > 0 {
                guard removed <= 12, added <= 12 else { return nil }
            }
        }
        guard start + (b.count - caret) >= 4, start < right || start < caret else { return nil }
        if start == right { return .addition }
        if start == caret { return .deletion }
        return .correction
    }

    // A paste may follow a click between reads. For a long, known draft
    // the new real caret can independently locate it between two literal
    // unchanged sides. The retry still requires renewed activity.
    func interiorPaste(_ raw: Snapshot) -> Bool {
        guard basis.wholeComposer, !raw.inferredCaret, raw.valid,
              raw.selection.length == 0, old.selection.length == 0 else { return false }
        let next = raw.removingMarker(marker)
        let a = old.value.utf16, b = next.value.utf16
        let added = b.count - a.count, end = next.selection.location, start = end - added
        guard (17...Guard.maxText).contains(added), start >= 16, b.count-end >= 16 else { return false }
        return a.prefix(start).elementsEqual(b.prefix(start)) &&
            a.dropFirst(start).elementsEqual(b.dropFirst(end))
    }

    // A cleared Codex composer can already contain the next initial when
    // we read it. Keep the old draft intact until short, independent growth
    // confirms a new one. A prefilled or partially observed draft is ineligible.
    func possibleNextDraft(_ next: Snapshot, at now: Date) -> Bool {
        guard source == Policy.chatName, basis.wholeComposer, !blocked, revisions >= 3,
              let last, now.timeIntervalSince(last) >= 1.2,
              let age = next.activityAge, age.isFinite, age >= 1.2,
              old.value.utf16.count >= 32, !old.inferredCaret, !next.inferredCaret,
              old.selection == NSRange(location:old.value.utf16.count,length:0),
              next.selection == NSRange(location:next.value.utf16.count,length:0),
              next.value.count == 1, next.value.first?.isLetter == true else { return false }
        return !old.value.hasPrefix(next.value) && !old.value.hasSuffix(next.value)
    }

    // A nonempty first read may be a hint or a prefilled draft. Never
    // identify it by length or label, or copy any of it into the new record.
    func couldStartReplacement(_ next: Snapshot) -> Bool {
        guard basis == .insertion, revisions == 0, old.valid, next.valid,
              old.value.utf16.count >= 4, !Guard.suspect(old.value),
              next.value.count == 1, next.value.utf16.count <= 2,
              next.selection == NSRange(location:next.value.utf16.count,length:0),
              !next.value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return false }
        let allSelected = old.selection == NSRange(location:0,length:old.value.utf16.count)
        return allSelected || (old.selection.length == 0 && !old.value.contains(next.value))
    }

    // Called only after the caller verifies app, window, editor and recency.
    // Rebuilding an editor can coincide with an autocorrection, and break
    // a simple prefix check. Require substantial unchanged text in that case.
    func canRebind(to raw: Snapshot, recent: Bool, allowFirst: Bool) -> Bool {
        guard old.valid, raw.valid else { return false }
        let next = raw.removingMarker(marker)
        let a = old.value.utf16, b = next.value.utf16
        if a.elementsEqual(b) { return true }
        guard recent, !b.isEmpty, next.selection.length == 0 else { return false }
        if a.isEmpty {
            return allowFirst && b.count <= 16 && b.count - next.selection.location <= 4
        }
        if a.starts(with:b) || b.starts(with:a) { return true }
        let prefix = a.commonPrefixCount(with:b)
        let suffix = a.dropFirst(prefix).reversed().commonPrefixCount(with:b.dropFirst(prefix).reversed())
        let shared = prefix + suffix
        return shared >= 8 && shared * 2 >= min(a.count,b.count) && a.count - shared <= 16
    }

    // For a prefilled composer, both untouched sides of a known insertion
    // must still match byte-for-byte in UTF-16. Reconcile the interior only.
    // This handles text replacement between samples even with a stale caret.
    private func revisedSpan(in next: Snapshot) -> NSRange? {
        guard spans.count == 1, let span = spans.first else { return nil }
        let before = old.value.utf16, after = next.value.utf16
        let right = before.count - NSMaxRange(span)
        let length = after.count - span.location - right
        guard length >= 0, length <= Guard.maxText,
              after.starts(with:before.prefix(span.location)),
              after.suffix(right).elementsEqual(before.suffix(right)) else { return nil }
        let range = NSRange(location:span.location,length:length)
        guard let indices = Range(range,in:next.value) else { return nil }
        let was = before.dropFirst(span.location).prefix(span.length)
        let now = next.value[indices].utf16
        let selected = old.selection.location == span.location && old.selection.length == span.length
        let common = was.commonPrefixCount(with:now)
        let tail = was.dropFirst(common).reversed().commonPrefixCount(with:now.dropFirst(common).reversed())
        guard selected || common + tail >= min(4,min(span.length,length)) else { return nil }
        return range
    }

    // If multiple edits, a remote update, or a new draft could explain the same change,
    // forget the baseline and retain only previously confirmed fragments.
    mutating func observe(_ raw: Snapshot, recentActivity: Bool, now: Date = Date(), confirmedReplacement: Bool = false) -> Result {
        guard old.valid, raw.valid else { return .rejected }
        let chat = isChat
        if chat, let padding = raw.emptyMarker {
            if !old.value.isEmpty { return .boundary }
            if !padding.isEmpty { marker = padding }
        }
        let next = raw.removingMarker(marker)
        if old.value.utf16.elementsEqual(next.value.utf16) { old = next; return .unchanged }
        let native = Policy.isDocumentEditor(source)
        if next.value.isEmpty {
            if native && recentActivity && !old.inferredCaret &&
                (old.selection == NSRange(location:0,length:old.value.utf16.count) || old.value.count == 1) {
                spans.removeAll()
                return commit(next,at:now)
            }
            return .boundary
        }
        guard recentActivity, next.selection.length == 0, !hasSuggestion(next,at:now) else { return .rejected }
        if confirmedReplacement, chat, revisions == 0, basis == .insertion, !Guard.suspect(next.value) {
            basis = .replacement
            spans = [NSRange(location:0,length:next.value.utf16.count)]
            return commit(next,at:now)
        }
        // An observed empty chat composer gives us a known starting point.
        // Use its latest value as the draft, including in-place corrections,
        // instead of rebuilding each keystroke from a possibly stale caret.
        // Never carry a wholly unrelated replacement into an existing draft.
        if basis.wholeComposer {
            let previous = old.value
            let selectedAll = old.selection.location == 0 && old.selection.length == previous.utf16.count
            if !previous.isEmpty && !selectedAll {
                let prefix = previous.utf16.commonPrefixCount(with:next.value.utf16)
                let suffix = previous.utf16.reversed().commonPrefixCount(with:next.value.utf16.reversed())
                let shared = min(4,min(previous.utf16.count,next.value.utf16.count))
                let nearCaret = old.selection.location <= prefix + 6 &&
                    previous.utf16.count - suffix <= NSMaxRange(old.selection) + 6
                guard prefix + suffix >= shared || (nearCaret && (prefix + suffix > 0 || previous.utf16.count <= 2)) else {
                    return .rejected
                }
            }
            spans = [NSRange(location:0,length:next.value.utf16.count)]
            return commit(next,at:now)
        }
        if chat, let span = revisedSpan(in:next) ?? replacesEndMarker(next) {
            spans = span.length == 0 ? [] : [span]
            return commit(next,at:now)
        }
        let before = old.value as NSString
        let after = next.value as NSString
        var end = next.selection.location
        let delta = after.length - before.length
        var lo = old.selection.location
        let hi = NSMaxRange(old.selection)
        var right = hi
        // Both snapshots can report a caret one polling interval behind.
        let nearEnd = (nearComposerEnd(old) && nearComposerEnd(next)) ||
            lo == before.length || end == after.length || (lo == 0 && end == 0) ||
            (before.length - lo <= 8 && after.length - end <= 8)
        // Some rich editors expose a stationary line break or zero-width
        // marker *after* the caret. Preserve it instead of splitting the draft.
        func tailEdit() -> Int? {
            guard chat, old.selection.length == 0, nearEnd, delta != 0 else { return nil }
            let shorter = delta > 0 ? before : after
            let longer = delta > 0 ? after : before
            var edge = shorter.length
            for _ in 0...3 {
                if shorter.substring(to:edge).utf16.elementsEqual(longer.substring(to:edge).utf16),
                   shorter.substring(from:edge).utf16.elementsEqual(longer.substring(from:edge+abs(delta)).utf16) {
                    return edge
                }
                guard edge > 0, [10,13,0x200b,0xfeff].contains(shorter.character(at:edge-1)) else { break }
                edge -= 1
            }
            return nil
        }
        let interior = chat && !spans.isEmpty && delta > 0 && !nearEnd && !next.inferredCaret
        if let change = native || interior ? documentEdit(from:old,to:next) : nil,
           native || change.kind == .addition {
            lo = change.start; right = change.right; end = change.end
        } else if native {
            return .rejected
        } else if let edge = tailEdit() {
            lo = edge; right = edge + max(0,-delta); end = edge + max(0,delta)
        } else if old.selection.length == 0 && delta < 0 {
            // Backspace and forward delete have different caret movement.
            if end == lo + delta { lo = end }
            else if end == lo { right = lo - delta }
            else { return .rejected }
        }
        guard lo >= 0, right <= before.length, end >= lo, end - right == delta,
              before.substring(to: lo).utf16.elementsEqual(after.substring(to: lo).utf16),
              before.substring(from: right).utf16.elementsEqual(after.substring(from: end).utf16),
              Range(NSRange(location: lo, length: end - lo), in: next.value) != nil else { return .rejected }
        var moved = [NSRange]()
        for span in spans {
            let left = min(lo, NSMaxRange(span))
            if left > span.location { moved.append(NSRange(location: span.location, length: left - span.location)) }
            let r = max(right, span.location)
            if r < NSMaxRange(span) { moved.append(NSRange(location: r + delta, length: NSMaxRange(span) - r)) }
        }
        if end > lo { moved.append(NSRange(location: lo, length: end - lo)) }
        spans.removeAll(keepingCapacity: true)
        for range in moved.sorted(by: { $0.location < $1.location }) {
            if let tail = spans.last, NSMaxRange(tail) == range.location {
                spans[spans.count - 1].length += range.length
            } else { spans.append(range) }
        }
        return commit(next,at:now)
    }
    mutating func finishTail(_ final: Snapshot, at time: Date) {
        if observe(final,recentActivity:true,now:time) == .changed { lastEditAtClear = true }
    }
    private mutating func commit(_ next: Snapshot, at now: Date) -> Result {
        old = next
        revisions += 1
        if start == nil && !spans.isEmpty { start = now }
        last = now
        let written = fragments.joined(separator:"\n")
        if spans.count > 512 || written.utf8.count > Guard.maxText || Guard.suspect(written) { blocked = true }
        return .changed
    }
    var fragments: [String] { spans.map { (old.value as NSString).substring(with: $0) } }
    var entry: Entry? {
        guard !blocked, let start, let last else { return nil }
        let summary = EditSummary(basis:basis,revisions:revisions,end:.editing,
                                  lastEditAtClear:lastEditAtClear ? true : nil)
        let record = Entry(id:id,source:source,method:.field,startedAt:start,updatedAt:last,fragments:fragments,edit:summary)
        return record.valid ? record : nil
    }
}

// Hold one uncertain observation only in memory. A repeated value or
// timer alone cannot authorize it. Confirmation needs new activity in
// the same focused composer, with the original draft still anchored.
struct ComposerRetry {
    enum Decision { case wait, resume, replacement, finalAppend, split }
    enum Change: String, Codable { case addition, deletion, correction, replacement, inconsistent, completion }
    let change: Change
    private(set) var sample: Snapshot
    private let priorActivity: Date?
    private var activityReturned = false
    private let activeTail: Bool
    private var renewedInPlace = false
    private var lastRead: Date
    let time: Date
    let reason: EditSummary.Interruption

    init?(_ snap: Snapshot, after draft: FieldDraft, reason: EditSummary.Interruption, now: Date) {
        guard Policy.tracksEdits(draft.source),
              !draft.blocked, draft.old.valid, snap.valid, !snap.value.isEmpty,
              snap.emptyMarker == nil || Policy.isDocumentEditor(draft.source),
              snap.selection.length == 0, snap.value.utf8.count <= Guard.maxText || Policy.isDocumentEditor(draft.source),
              !Guard.suspect(snap.value) else { return nil }
        activeTail = reason == .activity && draft.hasActiveTail(at:now)
        lastRead = now
        // Some document reads extend past the moving caret and then shrink
        // within a few frames. Hold this value only for comparison. In
        // particular, it must never be used as the text of a confirmed edit.
        if reason == .value || reason == .activity, draft.hasSuggestion(snap,at:now) {
            priorActivity = nil
            change = .completion
            sample = snap
            time = now
            self.reason = reason
            return
        }
        if reason == .activity, draft.possibleNextDraft(snap,at:now) {
            priorActivity = nil
            change = .replacement
            sample = snap
            time = now
            self.reason = reason
            return
        }
        if reason == .activity, let age = snap.activityAge, age.isFinite, age >= Snapshot.recentActivityWindow,
           let kind = draft.measuredChange(snap,allowLag:true) ?? (draft.interiorPaste(snap) ? .addition : nil) {
            priorActivity = now.addingTimeInterval(-age)
            change = kind
            sample = snap
            time = now
            self.reason = reason
            return
        }
        guard Policy.isChat(draft.source) else { return nil }
        priorActivity = nil
        if (reason == .activity || reason == .value) && draft.couldStartReplacement(snap) {
            change = .replacement
        } else {
            switch reason {
            case .activity:
                if draft.growsAtEnd(snap,limit:3) { change = .addition }
                else if draft.deletesOwnTail(snap,limit:activeTail ? 12 : 3) { change = .deletion }
                else if activeTail && draft.correctsOwnTail(snap) { change = .correction }
                else { return nil }
            case .value:
                guard let last = draft.last, now.timeIntervalSince(last) <= 0.45 else { return nil }
                change = .inconsistent
            case .selection, .range: return nil
            }
        }
        sample = snap
        time = now
        self.reason = reason
    }

    mutating func decision(_ next: Snapshot, draft: FieldDraft, recent: Bool, now: Date) -> Decision {
        if change == .completion {
            // Notes can expose the complete suggestion for many reads while
            // advancing only the caret. Never use the suggestion as a new
            // baseline during that interval. Its suffix can change or vanish.
            guard (0...1.1).contains(now.timeIntervalSince(time)),
                  (0...0.25).contains(now.timeIntervalSince(lastRead)), next.valid,
                  next.selection.length == 0, !next.inferredCaret, !Guard.suspect(next.value) else { return .split }
            if draft.matches(next) { return .resume }
            let caret = next.selection.location, previous = sample.selection.location
            guard let remaining = draft.completionRemainder(next), caret >= previous,
                  next.value.utf16.prefix(previous).elementsEqual(sample.value.utf16.prefix(previous)) else { return .split }
            if caret - previous > 4 {
                // Accepting a whole word can jump over the remaining letters
                // and add a space. Require the proposed word to appear intact.
                let end = draft.old.selection.location + sample.value.utf16.count - draft.old.value.utf16.count
                guard remaining == 0, (0...3).contains(caret-end),
                      next.value.utf16.prefix(end).elementsEqual(sample.value.utf16.prefix(end)) else { return .split }
            }
            // Confirm only the actual current value with independent input,
            // at the end of the text, including when the caret catches up
            // without a value change. No suffix is copied from a past read.
            if remaining == 0 && recent {
                return draft.matchesNotifiedEdit(next) ? .resume : .split
            }
            lastRead = now
            sample = next
            return .wait
        }
        if let priorActivity {
            // The editor can update several times before macOS advances
            // its elapsed-activity clock. Bound both the entire wait and
            // the gap between reads. Never extend the original deadline.
            guard (0...0.65).contains(now.timeIntervalSince(time)),
                  (0...0.25).contains(now.timeIntervalSince(lastRead)),
                  next.valid, next.selection.length == 0,
                  let age = next.activityAge, age.isFinite, age >= 0 else { return .split }
            if draft.matches(next) { return .resume }
            // A fresh activity timestamp can arrive with a clear. Only
            // corroborate one visible final character in an established
            // Slack draft, with an event that predates the clear. This
            // never confirms a send and is explicitly marked for review.
            if next.emptyMarker != nil, recent, age < Snapshot.recentActivityWindow,
               draft.source == "Slack", draft.basis == .draft, draft.revisions >= 3,
               draft.old.value.utf16.count >= 8, change == .addition,
               let last = draft.last, (0...0.35).contains(time.timeIntervalSince(last)),
               now.timeIntervalSince(time) <= 0.25,
               sample.value.utf16.starts(with:draft.old.value.utf16),
               sample.value.count == draft.old.value.count + 1,
               draft.measuredChange(sample,limit:2) == .addition {
                let event = now.addingTimeInterval(-age)
                if event.timeIntervalSince(priorActivity) > 0.1,
                   (-0.55...0).contains(event.timeIntervalSince(time)) { return .finalAppend }
            }
            guard next.value.utf8.count <= Guard.maxText || Policy.isDocumentEditor(draft.source),
                  !Guard.suspect(next.value),
                  draft.measuredChange(next,allowLag:!recent) != nil || draft.interiorPaste(next) else { return .split }
            // The empty paragraph marker can appear a frame after the
            // text. Compare normalized values, just as commit does.
            let repeated = draft.matches(next,after:sample)
            // Several complete pastes can arrive during one delayed activity
            // update. Keep exact appends provisional under the same deadline.
            // The independent timestamp check below still gates every commit.
            guard repeated || draft.measuredChange(next,after:sample,limit:12) != nil ||
                    draft.capitalizedAppend(from:sample,to:next) ||
                    (activeTail && draft.revisesPendingLetter(from:sample,to:next)) ||
                    draft.appendsToPending(next,after:sample) else { return .split }
            if activityReturned {
                // A late clock update on an unchanged Signal value is
                // provisional. Only a literal append can confirm it.
                if repeated { lastRead = now; return .wait }
                guard draft.growsAtEnd(next,after:sample,limit:12) else { return .split }
            }
            if recent {
                // A stable value needs a signal near the first change.
                // A new, compatible edit can also confirm a growing run.
                let signal = now.addingTimeInterval(-age)
                let offset = signal.timeIntervalSince(time)
                guard age < Snapshot.recentActivityWindow, signal.timeIntervalSince(priorActivity) > 0.1,
                      offset >= -0.55 else { return .split }
                if repeated && offset > 0.1 {
                    // Signal can show the first letter or a space before
                    // macOS advances its clock. Don't turn that character
                    // into prefill while waiting for the next AX edit.
                    guard draft.source == "Signal", change == .addition,
                          draft.growsAtEnd(sample,limit:2) else { return .split }
                    activityReturned = true
                    lastRead = now
                    return .wait
                }
                return .resume
            }
            lastRead = now
            sample = next
            return .wait
        }
        // A delayed activity update often arrives on a poll between two
        // real edits. It can keep a short addition pending, never commit it.
        // A second stale poll must not undo an earlier renewal. Require a
        // continuous sequence of reads, and keep the original hard deadline.
        let starting = change == .replacement || (change == .addition && draft.old.value.isEmpty && draft.revisions == 0)
        let ordinary = starting || (activityReturned && recent) ? 0.60 : 0.35
        let deadline = renewedInPlace ? 1.25 : ordinary
        guard (0...deadline).contains(now.timeIntervalSince(time)), next.valid else { return .split }
        if renewedInPlace {
            guard (0...0.35).contains(now.timeIntervalSince(lastRead)), next.selection.length == 0,
                  next.selection.location == next.value.utf16.count else { return .split }
        }
        lastRead = now
        if draft.matches(next) { return .resume }
        if sample.value.utf16.elementsEqual(next.value.utf16) {
            activityReturned = change == .addition && recent && next.selection == sample.selection &&
                next.selection.location == next.value.utf16.count
            if activeTail && activityReturned { renewedInPlace = true }
            return .wait
        }
        activityReturned = false
        guard !Guard.suspect(next.value), next.value.utf8.count <= Guard.maxText else { return .split }
        if change == .replacement {
            // Require growth observed in the same editor and an independent
            // activity confirmation. A repeated sample or a timer never counts.
            guard next.selection.location == next.value.utf16.count,
                  draft.growsAtEnd(next,after:sample,limit:9) else { return .split }
            if recent {
                if draft.basis.wholeComposer {
                    guard let age = next.activityAge, (0..<Snapshot.recentActivityWindow).contains(age),
                          now.addingTimeInterval(-age).timeIntervalSince(time) >= -0.55 else { return .split }
                }
                return .replacement
            }
            guard next.value.utf16.count <= 3 else { return .split }
            sample = next
            return .wait
        }
        if change == .correction {
            // A same-length correction sometimes precedes the activity
            // signal. Only a subsequent append can confirm that correction.
            guard draft.growsAtEnd(next,after:sample,limit:9) else { return .split }
            if recent { return .resume }
            guard next.value.utf16.count <= draft.old.value.utf16.count + 3 else { return .split }
            sample = next
            return .wait
        }
        if change == .deletion {
            if recent && draft.growsAtEnd(next,after:sample,limit:9) { return .resume }
            guard draft.deletesOwnTail(next,limit:recent ? 12 : 3),
                  sample.value.utf16.starts(with:next.value.utf16) else { return .split }
            if recent { return .resume }
            sample = next
            return .wait
        }
        if !recent {
            // The activity signal can lag several consecutive field changes.
            // A previously renewed burst may have a second short addition.
            // Do not move the deadline or persist either provisional value.
            guard reason == .activity, draft.growsAtEnd(next,limit:renewedInPlace ? 6 : 3),
                  draft.growsAtEnd(next,after:sample,limit:3) else { return .split }
            sample = next
            return .wait
        }
        if activeTail && change == .addition {
            // Backspacing through a tentative addition is still an edit of
            // this draft. Use only the current, independently eligible value.
            if draft.deletesOwnTail(next,limit:12) { return .resume }
            if draft.growsAtEnd(next,limit:6), draft.growsAtEnd(sample,after:next,limit:6) { return .resume }
        }
        guard draft.growsAtEnd(next,limit:12) else { return .split }
        if reason == .activity && !draft.growsAtEnd(next,after:sample,limit:9) { return .split }
        return .resume
    }
}

private extension Collection where Element == UInt16 {
    func commonPrefixCount<C: Collection>(with other: C) -> Int where C.Element == Element {
        var count = 0
        for (a,b) in zip(self,other) {
            if a != b { break }
            count += 1
        }
        return count
    }
}

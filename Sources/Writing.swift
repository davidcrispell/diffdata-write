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

struct Entry: Identifiable, Codable, Equatable {
    enum Method: String, Codable {
        case field = "focused_field_change"
        case prompt = "prompt_history"
        case docs = "docs_visual_change"
        case codex = "codex_user_prompt"

        var label: String {
            switch self {
            case .field: return "Field edit"
            case .prompt: return "Submitted prompt"
            case .docs: return "Visual estimate"
            case .codex: return "Submitted chat"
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
    var text: String { fragments.joined(separator: "\n") }
    var valid: Bool {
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
    private func path(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".json")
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
            guard url.pathExtension == "json", let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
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
    func put(_ entry: Entry) throws {
        guard entry.valid else { throw CocoaError(.fileWriteInvalidFileName) }
        let url = path(entry.id)
        try encoder.encode(entry).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    func remove(_ id: UUID) throws {
        let url = path(id)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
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
        if emptyMarker != nil { return Snapshot(value:"",selection:NSRange(location:0,length:0)) }
        guard !marker.isEmpty, value.hasSuffix(marker) else { return self }
        let text = String(value.dropLast(marker.count))
        let start = min(selection.location,text.utf16.count)
        return Snapshot(value:text,selection:NSRange(location:start,length:min(NSMaxRange(selection),text.utf16.count)-start))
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
    private(set) var basis: EditSummary.Basis
    private(set) var revisions = 0
    private(set) var lastEditAtClear = false
    init(_ initial: Snapshot, source: String) {
        let padding = (source == Policy.chatName || source == "Slack") ? initial.emptyMarker : nil
        marker = padding
        basis = padding == nil ? .insertion : .draft
        old = initial.removingMarker(padding)
        self.source = source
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
        guard source == "Slack", basis.wholeComposer,
              measuredChange(raw,after:previous) == .addition else { return false }
        let next = raw.removingMarker(marker)
        let prior = previous.removingMarker(marker)
        return nearSlackEnd(next) && next.value.utf16.starts(with:prior.value.utf16)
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

    // Slack can count line separators differently in the AX value and
    // caret. Only use this hint for a proven tail change in the same field.
    // An off-by-one caret is common even without a visible newline.
    private func nearSlackEnd(_ value: Snapshot) -> Bool {
        guard source == "Slack", value.valid, value.selection.length == 0 else { return false }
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

    // Check the actual edit against both the last confirmed value
    // and any candidate already waiting for an activity signal.
    func measuredChange(_ raw: Snapshot, after prior: Snapshot? = nil,
                        limit: Int = Guard.maxText, allowLag: Bool = false) -> ComposerRetry.Change? {
        guard raw.valid, raw.selection.length == 0, raw.emptyMarker == nil else { return nil }
        let before = prior?.removingMarker(marker) ?? old
        let next = raw.removingMarker(marker)
        let slackEnd = nearSlackEnd(before) && nearSlackEnd(next)
        // A draft first seen with text may already have one confirmed
        // insertion. Allow retries only inside that span. Both untouched
        // sides must still match, and this never changes its basis.
        if !basis.wholeComposer, revisedSpan(in:next) == nil {
            // Before the first confirmed span, only a short append
            // beyond the observed end is eligible. Never import prefill.
            guard revisions == 0, spans.isEmpty else { return nil }
            let shortAppend = slackEnd && nearSlackEnd(old) &&
                (1...12).contains(next.value.utf16.count - old.value.utf16.count) &&
                next.value.utf16.starts(with:old.value.utf16)
            guard shortAppend || (old.selection.location == old.value.utf16.count &&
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
        if slackEnd {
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
        let chat = source == Policy.chatName || source == "Slack"
        if chat, let padding = raw.emptyMarker {
            if !old.value.isEmpty { return .boundary }
            if !padding.isEmpty { marker = padding }
        }
        let next = raw.removingMarker(marker)
        if old.value.utf16.elementsEqual(next.value.utf16) { old = next; return .unchanged }
        if next.value.isEmpty { return .boundary }
        guard recentActivity, next.selection.length == 0 else { return .rejected }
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
        if chat, let span = revisedSpan(in:next) {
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
        let nearEnd = (nearSlackEnd(old) && nearSlackEnd(next)) ||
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
        if let edge = tailEdit() {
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
    enum Change: String, Codable { case addition, deletion, correction, replacement, inconsistent }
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
        guard draft.source == Policy.chatName || draft.source == "Slack",
              !draft.blocked, draft.old.valid, snap.valid, snap.emptyMarker == nil,
              snap.selection.length == 0, snap.value.utf8.count <= Guard.maxText,
              !Guard.suspect(snap.value) else { return nil }
        activeTail = reason == .activity && draft.hasActiveTail(at:now)
        lastRead = now
        if reason == .activity, let age = snap.activityAge, age.isFinite, age >= Snapshot.recentActivityWindow,
           let kind = draft.measuredChange(snap,allowLag:true) {
            priorActivity = now.addingTimeInterval(-age)
            change = kind
            sample = snap
            time = now
            self.reason = reason
            return
        }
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
            guard next.value.utf8.count <= Guard.maxText, !Guard.suspect(next.value),
                  draft.measuredChange(next,allowLag:!recent) != nil else { return .split }
            // The empty paragraph marker can appear a frame after the
            // text. Compare normalized values, just as commit does.
            let repeated = draft.matches(next,after:sample)
            // A delayed newline can be followed by an entire pasted
            // paragraph. Only a literal append after the pending value,
            // in a known draft and with fresh activity, can exceed 12.
            guard repeated || draft.measuredChange(next,after:sample,limit:12) != nil ||
                    (recent && draft.appendsToPending(next,after:sample)) else { return .split }
            if recent {
                // A stable value needs a signal near the first change.
                // A new, compatible edit can also confirm a growing run.
                let signal = now.addingTimeInterval(-age)
                let offset = signal.timeIntervalSince(time)
                guard age < Snapshot.recentActivityWindow, signal.timeIntervalSince(priorActivity) > 0.1,
                      offset >= -0.55, offset <= 0.1 || !repeated else { return .split }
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
            if recent { return .replacement }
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

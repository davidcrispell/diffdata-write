import AppKit
import Darwin

// A test has one explicitly selected input. No histories, URLs, terminal
// readers, login item or transcript fallback can contribute to this result.
enum TestSource: String, Codable, CaseIterable {
    case codex = "Codex chats", slack = "Slack", signal = "Signal", docs = "Google Docs"

    case claude = "Claude", notes = "Notes", pages = "Pages", textEdit = "TextEdit"

    var isDocument: Bool { Policy.isDocumentEditor(rawValue) }
    var title: String {
        switch self {
        case .codex: return "Codex chats"
        case .claude: return "Claude Desktop"
        case .docs: return "Google Docs OCR (experimental)"
        case .notes: return "Apple Notes (experimental)"
        case .pages, .textEdit: return rawValue + " (experimental)"
        default: return rawValue
        }
    }
    var logName: String {
        switch self {
        case .codex: return "Codex.jsonl"
        case .slack: return "Slack.jsonl"
        case .signal: return "Signal.jsonl"
        case .docs: return "GoogleDocs.jsonl"
        case .claude: return "Claude.jsonl"
        case .notes: return "Notes.jsonl"
        case .pages: return "Pages.jsonl"
        case .textEdit: return "TextEdit.jsonl"
        }
    }
    var policy: Policy {
        var p = Policy()
        p.apps = Policy.supportedApps.filter { $0.value == rawValue }
        p.docs = self == .docs
        p.vision = p.docs
        p.slackWeb = false
        p.tools = []
        p.sessionEvents = false
        return p
    }
}

enum TestKind: String, Codable { case free, sentence }

// Only this public, fixed string can be reconstructed. No hashes of other
// values, keystrokes, user-chosen test strings or actual text in the schema.
struct FixtureValue: Codable, Equatable {
    static let phrase = "Blue kites fly over 42 trees."
    static let suffixes = ["", "\n", "\r\n", "\r", "\u{200b}", "\u{feff}", "\u{200b}\n"]
    let prefix: Int
    let suffix: Int

    init?(_ text: String) {
        guard text.utf8.count <= Self.phrase.utf8.count + 5 else { return nil }
        for (index,marker) in Self.suffixes.enumerated() {
            guard text.utf8.suffix(marker.utf8.count).elementsEqual(marker.utf8) else { continue }
            let value = text.utf8.dropLast(marker.utf8.count)
            if Self.phrase.utf8.starts(with:value) {
                prefix = value.count
                suffix = index
                return
            }
        }
        return nil
    }
    var value: String? {
        guard (0...Self.phrase.count).contains(prefix), Self.suffixes.indices.contains(suffix) else { return nil }
        return String(Self.phrase.prefix(prefix)) + Self.suffixes[suffix]
    }
}

// This is the only payload that crosses the diagnostic file boundary.
// Each field is a number, Boolean, closed enum or another such structure.
struct ProbeRow: Codable {
    enum Event: String, Codable {
        case start, field, unreadable, focusLeft, finishField, output, removed, imageFailed, ocrFailed, ocr, stop
    }
    enum Outcome: String, Codable {
        case baseline, same, accepted, cleared, rejected, waiting, provisional, blocked, retry, saved
    }
    enum Path: String, Codable { case direct, range, children, empty }
    enum Trigger: String, Codable { case poll, notification, retry, activation }
    enum Failure: String, Codable { case noFocus, notEditable, noValue, inconsistentCount, unavailable }
    var event: Event
    var us: Int = 0
    var source: TestSource?
    var build: Int?
    var testKind: TestKind?
    var trigger: Trigger?
    var path: Path?
    var readMS: Int?
    var ageMS: Int?
    var reportedCount: Int?
    var directCount: Int?
    var initialCharacters: Int?
    var directPrefix: Int?
    var fallbackCaret: Bool?
    var length: Int?
    var fixture: FixtureValue?
    var caret: Int?
    var selection: Int?
    var recent: Bool?
    var newField: Bool?
    enum DraftReturn: String, Codable { case sameEditor, rebuiltEditor, changedText, differentEditor, unavailable }
    var draftReturn: DraftReturn?
    var continued: Bool?
    var sameComposer: Bool?
    var anchored: Bool?
    var subscriptions: Int?
    var outcome: Outcome?
    var interruption: EditSummary.Interruption?
    var retryResumed: Bool?
    var retryChange: ComposerRetry.Change?
    enum EditorPosition: String, Codable { case atEnd, inside, selected }
    var editorPosition: EditorPosition?
    var largeEdit: Int?
    var docActivity: DocumentDraft.Activity?
    var docDecision: DocumentDraft.Decision?
    var docLine: DocumentDraft.LineEvidence?
    var draftLength: Int?
    var retriedAfter: OCRIssue?
    var ocrIssue: OCRIssue?
    var filteredCaret: Bool?
    var failure: Failure?
    var end: EditSummary.End?
    var exact: Bool?
    var outputID: Int?
    var tier: WritingRecord.Quality.Tier?
    // An offset into the fixed public sentence, never a field or document.
    var outputStart: Int?
    var lines: Int?
    var scrollMS: Int?
    var recognizedPrefix: Int?
    var limited: Bool?

    static func milliseconds(_ seconds: Double) -> Int {
        guard seconds.isFinite else { return 60000 }
        return Int(min(60,max(0,seconds)) * 1000)
    }
}

// Written by the existing AX reader and passed back with the same reading.
// No second read of the editor and no extra source subscriptions.
final class ProbeRead {
    var row = ProbeRow(event:.field)
    init(_ trigger: ProbeRow.Trigger) { row.trigger = trigger }
}

@MainActor final class CaptureTest {
    static let limit = 180.0
    static let capacity = 4096
    static let legacyName = "Latest.jsonl"
    static func folder(_ base: URL) -> URL { base.appendingPathComponent("Diagnostics",isDirectory:true) }
    let source: TestSource
    let kind: TestKind
    let start: Date
    // Never encoded. Only validated new edits reaching the output boundary
    // enter this preview. A later checkpoint or deletion replaces the old one.
    private(set) var previewEntries = [Entry]()
    private(set) var previewCleared = false
    private(set) var initialCharacters: Int?
    func clearPreview() {
        previewEntries.removeAll()
        previewCleared = true
    }
    private var stream: FileHandle?
    private var ids = [UUID:Int]()
    private var fieldEffects: [ProbeRow]?
    private let began = ContinuousClock.now
    private(set) var rows = [ProbeRow]()
    private(set) var failed = false
    var finished: Bool { stream == nil }
    func expired(_ now: Date) -> Bool {
        failed || rows.count >= Self.capacity - 1 || now.timeIntervalSince(start) >= Self.limit ||
            began.duration(to:.now) >= .seconds(Self.limit)
    }

    init(base: URL, source: TestSource, kind: TestKind, at start: Date = Date()) throws {
        self.source = source
        self.kind = kind
        self.start = start
        let dir = Self.folder(base)
        try Vault.makePrivate(dir)
        // The single log from 0.6.0 still belongs to the source in its header.
        // Migrate it only on Start test. Offline reports are read-only.
        if let old = try? Self.load(base:base).first?.source {
            try? FileManager.default.moveItem(at:dir.appendingPathComponent(Self.legacyName),
                                              to:dir.appendingPathComponent(old.logName))
        }
        let file = dir.appendingPathComponent(source.logName)
        let temporary = dir.appendingPathComponent(UUID().uuidString)
        let fd = open(temporary.path,O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        stream = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        let build = Int(Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "46")
        add(ProbeRow(event:.start,source:source,build:build,testKind:kind),at:start)
        // Replacing a test never follows a link at the destination.
        guard !failed, rename(temporary.path,file.path) == 0 else {
            try? stream?.close()
            try? FileManager.default.removeItem(at:temporary)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    // The decision is available only at the end of observe(). Keep its
    // boundary and checkpoint events behind the read that produced them.
    func beginField() { fieldEffects = [] }
    func add(_ data: ProbeRow, at now: Date = Date()) {
        if fieldEffects != nil {
            fieldEffects?.append(data)
            return
        }
        guard let stream, !failed, rows.count < Self.capacity,
              data.event == .stop || !expired(now) else { return }
        var row = data
        if kind == .free {
            row.fixture = nil
            row.directPrefix = nil
            row.recognizedPrefix = nil
            row.caret = nil
            row.selection = nil
            row.exact = nil
            row.outputStart = nil
        }
        row.us = max(rows.last?.us ?? 0, Int(min(Self.limit,max(0,now.timeIntervalSince(start))) * 1_000_000))
        do {
            var encoded = try JSONEncoder().encode(row)
            encoded.append(10)
            try stream.write(contentsOf:encoded)
            rows.append(row)
        } catch { failed = true }
    }

    func field(_ snap: Snapshot, recent: Bool, changed: Bool, outcome: ProbeRow.Outcome,
               interruption: EditSummary.Interruption?, resumed: Bool, continued: Bool,
               sameComposer: Bool, anchored: Bool, subscriptions: Int?, retryChange: ComposerRetry.Change?,
               largeEdit: Int?, draftReturn: ProbeRow.DraftReturn?, input: ProbeRow?, now: Date) {
        let effects = fieldEffects ?? []
        fieldEffects = nil
        defer { for event in effects { add(event,at:now) } }
        guard snap.valid, !Guard.suspect(snap.value) else {
            add(ProbeRow(event:.field,outcome:.blocked),at:now)
            return
        }
        var r = input ?? ProbeRow(event:.field)
        r.event = .field
        r.newField = changed
        r.draftReturn = draftReturn
        if changed {
            r.continued = continued
            r.sameComposer = sameComposer
            r.anchored = anchored
        }
        r.subscriptions = subscriptions
        r.outcome = outcome
        r.interruption = interruption
        r.recent = recent
        r.retryResumed = resumed
        r.retryChange = retryChange
        if source.isDocument, !snap.inferredCaret,
           resumed || [.retry, .waiting, .rejected, .provisional].contains(outcome) {
            r.editorPosition = snap.selection.length > 0 ? .selected :
                snap.selection.location == snap.value.utf16.count ? .atEnd : .inside
        }
        r.largeEdit = kind == .free && outcome == .accepted ? largeEdit : nil
        r.length = snap.value.utf16.count
        if kind == .free, source != .docs, initialCharacters == nil, changed, outcome == .baseline {
            initialCharacters = snap.emptyMarker == nil ? snap.value.count : 0
            r.initialCharacters = initialCharacters
        }
        r.fixture = kind == .sentence ? FixtureValue(snap.value) : nil
        if r.fixture != nil {
            r.caret = snap.selection.location
            r.selection = snap.selection.length
        }
        add(r,at:now)
    }

    func page(_ page: Page, at time: Date, activity: Double, scroll: Double,
              draft: DocumentDraft, retriedAfter: OCRIssue? = nil, filteredCaret: Bool = false) {
        let matched = kind == .sentence && page.string.replacingOccurrences(of:"\n",with:" ").contains(FixtureValue.phrase)
        let prefix = kind == .free ? nil : (matched ? FixtureValue.phrase.count :
            page.lines.compactMap { FixtureValue($0.text)?.prefix }.max())
        add(ProbeRow(event:.ocr,ageMS:ProbeRow.milliseconds(activity),docActivity:draft.signal,docDecision:draft.decision,
                     docLine:draft.lineEvidence,draftLength:draft.preview?.text.utf16.count,
                     retriedAfter:retriedAfter,filteredCaret:filteredCaret ? true : nil,exact:matched,lines:page.lines.count,
                     scrollMS:ProbeRow.milliseconds(scroll),recognizedPrefix:prefix),at:time)
    }

    // Examine the same entries that would be passed to Vault.put. A field
    // may be checkpointed several times. Count distinct records, not writes.
    func contains(_ id: UUID) -> Bool { ids[id] != nil }
    func remove(_ id: UUID) {
        previewEntries.removeAll { $0.id == id }
        if let n = ids.removeValue(forKey:id) { add(ProbeRow(event:.removed,outputID:n)) }
    }
    private var nextID = 1
    func output(_ e: Entry) {
        guard !finished, !failed, e.source == source.rawValue, e.valid else { return }
        let n = ids[e.id] ?? nextID
        if n == nextID { nextID += 1 }
        ids[e.id] = n
        let text = e.text
        if kind == .free {
            if !previewCleared {
                if let index = previewEntries.firstIndex(where:{ $0.id == e.id }) { previewEntries[index] = e }
                else { previewEntries.append(e) }
            }
            add(ProbeRow(event:.output,length:text.utf16.count,outcome:.saved,
                         interruption:e.edit?.interruption,end:e.edit?.end,outputID:n,
                         tier:WritingRecord(observations:[e]).quality.tier))
            return
        }
        let exact = e.fragments == [FixtureValue.phrase]
        // A split can leave a suffix or interior piece. Keep only its
        // position, and only if this test actually saw that part of the line.
        var offset: Int?
        if e.fragments.count == 1, (3...FixtureValue.phrase.count).contains(text.utf16.count),
           let range = FixtureValue.phrase.range(of:text,options:.literal) {
            let end = range.upperBound.utf16Offset(in:FixtureValue.phrase)
            if rows.reversed().contains(where:{ ($0.fixture?.prefix ?? $0.recognizedPrefix ?? 0) >= end &&
                                                   ($0.event == .field || $0.event == .ocr) }) {
                offset = range.lowerBound.utf16Offset(in:FixtureValue.phrase)
            }
        }
        add(ProbeRow(event:.output,length:text.utf16.count,fixture:FixtureValue(text),
                     outcome:.saved,interruption:e.edit?.interruption,end:e.edit?.end,exact:exact,outputID:n,
                     outputStart:offset))
    }
    func finish(at now: Date = Date()) {
        guard let stream else { return }
        add(ProbeRow(event:.stop,limited:expired(now)),at:now)
        do { try stream.close() } catch { failed = true }
        self.stream = nil
        ids.removeAll()
    }

    static func reports(base: URL) -> [DiagnosticReport] {
        let legacy = try? load(base:base)
        return TestSource.allCases.compactMap { source in
            if let rows = try? load(base:base,source:source) { return DiagnosticReport(rows:rows) }
            if let legacy, legacy.first?.source == source { return DiagnosticReport(rows:legacy) }
            return nil
        }
    }

    static func load(base: URL, source: TestSource? = nil) throws -> [ProbeRow] {
        let dir = folder(base)
        let folderInfo = try FileManager.default.attributesOfItem(atPath:dir.path)
        guard folderInfo[.type] as? FileAttributeType == .typeDirectory,
              folderInfo[.ownerAccountID] as? UInt32 == getuid() else { throw CocoaError(.fileReadNoPermission) }
        let fd = open(dir.appendingPathComponent(source?.logName ?? legacyName).path,O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? handle.close() }
        var st = stat()
        guard fstat(fd,&st) == 0, st.st_uid == getuid(), st.st_mode & S_IFMT == S_IFREG,
              st.st_mode & 0o077 == 0, st.st_size <= 4_194_304 else { throw CocoaError(.fileReadNoPermission) }
        let data = try handle.read(upToCount:4_194_305) ?? Data()
        // Ignore a final partial line if the report races a write.
        guard let last = data.lastIndex(of:10) else { throw CocoaError(.fileReadCorruptFile) }
        let lines = data[..<last].split(separator:10,maxSplits:capacity)
        guard lines.count <= capacity else { throw CocoaError(.fileReadTooLarge) }
        let decoder = JSONDecoder()
        let rows = try lines.map { try decoder.decode(ProbeRow.self,from:Data($0)) }
        guard rows.first?.event == .start, rows.first?.source != nil, source == nil || rows.first?.source == source,
              !rows.dropFirst().contains(where:{ $0.event == .start }), !rows.dropLast().contains(where:{ $0.event == .stop }),
              rows.allSatisfy({ (0...180_000_000).contains($0.us) }),
              zip(rows,rows.dropFirst()).allSatisfy({ $0.us <= $1.us }) else { throw CocoaError(.fileReadCorruptFile) }
        return rows
    }
}

// Separate the raw AX value, the chosen field snapshot and the record at the
// storage boundary. An earlier checkpoint can be superseded or removed.
struct DiagnosticReport {
    let rows: [ProbeRow]
    private var source: TestSource? { rows.first?.source }
    // Reports before 0.6.5 are all fixed-sentence tests.
    var kind: TestKind { rows.first?.testKind ?? .sentence }
    private var fields: [ProbeRow] { rows.filter { $0.event == .field } }
    private var outputs: [ProbeRow] {
        var last = [Int:ProbeRow]()
        for r in rows {
            guard let id = r.outputID else { continue }
            if r.event == .output { last[id] = r }
            if r.event == .removed { last[id] = nil }
        }
        return last.values.sorted { $0.us < $1.us }
    }
    var exact: Bool { kind == .sentence && outputs.contains { $0.exact == true } }
    var passed: Bool { rows.last?.event == .stop && rows.last?.limited != true && outputs.count == 1 && exact }
    var peak: Int {
        let editor = fields.compactMap { $0.fixture?.prefix }.max() ?? 0
        return max(editor, rows.compactMap(\.recognizedPrefix).max() ?? 0)
    }
    // Reconstruct verified fixture matches only. Length alone can never
    // identify text, even when the pieces would neatly fill a gap.
    private func recordPreview(_ row: ProbeRow) -> String {
        let phrase = FixtureValue.phrase
        guard let length = row.length, length >= 0 else { return "Text unavailable" }
        if row.exact == true && length == phrase.count { return phrase.debugDescription }
        if let known = row.fixture?.value, known.utf16.count == length { return known.debugDescription }
        if let start = row.outputStart, (0..<phrase.count).contains(start),
           length >= 3, length <= phrase.count - start {
            return String(phrase.dropFirst(start).prefix(length)).debugDescription
        }
        return "\(length) \(length == 1 ? "character" : "characters") · text unavailable"
    }
    var preview: [(label:String, value:String)] {
        if kind == .free {
            return outputs.prefix(30).enumerated().map { i,row in
                let length = row.length ?? 0
                return ("Record \(i + 1)","\(length) UTF-16 \(length == 1 ? "unit" : "units") · preview text not saved")
            }
        }
        let phrase = FixtureValue.phrase
        let best = peak
        let matched = (1...phrase.count).contains(best) ? String(phrase.prefix(best)).debugDescription : "No matching text yet"
        var result = [(label:"Best read",value:matched)]
        let records = outputs
        if records.isEmpty {
            result.append(("Output",rows.last?.event == .stop ? "No records" : "Pending"))
        }
        for (i,row) in records.prefix(30).enumerated() {
            result.append(("Record \(i + 1)",recordPreview(row)))
        }
        if records.count > 30 { result.append(("More","\(records.count - 30) additional records")) }
        return result
    }
    private func count(_ event: ProbeRow.Event) -> Int { rows.filter { $0.event == event }.count }
    var verdict: String {
        if kind == .free {
            guard rows.last?.event == .stop else { return "Free writing · Test in progress or interrupted." }
            let n = outputs.count
            if n == 0 { return "No edits captured." }
            return "\(n) \(n == 1 ? "record" : "records") captured."
        }
        if passed { return "Passed · One record matched the full sentence." }
        if rows.last?.event != .stop { return "Test in progress or interrupted. Output is provisional." }
        if exact && outputs.count > 1 { return "One exact match plus extra records. Check the output." }
        if exact { return "One exact match before the test reached its limit." }
        if peak == FixtureValue.phrase.count {
            if outputs.isEmpty { return "Missed · The reader saw the sentence but produced no record." }
            return "Incomplete · The sentence was visible. No record matched it exactly."
        }
        if rows.contains(where: { $0.directPrefix == FixtureValue.phrase.count }) {
            return "The raw field had the sentence. The selected copy didn’t."
        }
        if fields.isEmpty && count(.ocr) == 0 { return "No readable samples from the selected source." }
        return "No sample matched the full sentence."
    }
    var docsMetrics: [String] {
        var lines = ["OCR frames \(count(.ocr))  ·  Image failures \(count(.imageFailed))  ·  OCR failures \(count(.ocrFailed))"]
        let filtered = rows.filter { $0.filteredCaret == true }.count
        if filtered > 0 { lines.append("Frames with a likely cursor removed  ·  \(filtered)") }
        let retries = rows.filter { $0.retriedAfter != nil }
        if !retries.isEmpty {
            lines.append("OCR retries \(retries.count)  ·  Recovered \(retries.filter { $0.event == .ocr }.count)")
        }
        if let row = rows.last(where:{ $0.ocrIssue != nil }), let issue = row.ocrIssue {
            let first = row.retriedAfter.map { $0.label + " → " } ?? ""
            let when = String(format:"%.1f",Double(row.us) / 1_000_000)
            lines.append("Last OCR failure at \(when)s · " + first + issue.label)
        }
        return lines
    }
    // Report the net size of a confirmed tail edit, even if undone later.
    // Nothing here establishes whether its source was the clipboard.
    static func largeEdit(from before: String, to after: String) -> Int? {
        guard abs(after.utf16.count - before.utf16.count) >= 32,
              after.utf16.starts(with:before.utf16) || before.utf16.starts(with:after.utf16) else { return nil }
        let delta = after.count - before.count
        return abs(delta) >= 32 ? delta : nil
    }
    var largeEdits: String? {
        let changes = rows.compactMap(\.largeEdit)
        guard !changes.isEmpty else { return nil }
        let sizes = changes.suffix(5).map { $0 > 0 ? "+\($0)" : String($0) }.joined(separator:"   ")
        let label = changes.count > 5 ? "Last 5 large edits" : "Large edits captured"
        return "\(label)  ·  \(sizes) characters"
    }
    static func baselineNote(_ count: Int) -> String {
        if count == 0 { return "The first read found an empty draft." }
        return "The first read found \(count) existing \(count == 1 ? "character" : "characters"). Only later edits are shown."
    }
    var summary: String {
        let n = FixtureValue.phrase.count
        let records = outputs
        var lines = [verdict]
        if source == .docs {
            lines += docsMetrics
        } else {
            if kind == .free, let initial = fields.first?.initialCharacters {
                lines.append(source?.isDocument == true ? "Document opened with \(initial) characters." : Self.baselineNote(initial))
            }
            if kind == .free, source?.isDocument != true, !records.isEmpty, records.allSatisfy({ $0.tier != nil }) {
                let candidates = records.filter { $0.tier == .draftCandidate }.count
                lines.append("Draft candidates \(candidates)  ·  Review \(records.count - candidates)")
            }
            if let largeEdits { lines.append(largeEdits) }
            let raw = rows.compactMap(\.directPrefix).max() ?? 0
            let prefix = kind == .free ? "" : "Raw AX value \(raw)/\(n)  ·  "
            lines.append(prefix + "Readable samples \(fields.count)  ·  Unavailable \(count(.unreadable))")
            let retries = fields.filter { $0.outcome == .retry }.count
            let resumed = fields.filter { $0.retryResumed == true }.count
            lines.append("Retries \(retries)  ·  Recovered \(resumed)  ·  Rejected \(fields.filter { $0.outcome == .rejected }.count)")
        }
        if kind == .sentence {
            lines.append("Longest matching input \(peak)/\(n)  ·  Output records \(records.count)  ·  Exact \(records.filter { $0.exact == true }.count)")
        }
        if rows.last?.event != .stop { lines.append("Test still running or interrupted. Results are provisional.") }
        else if rows.last?.limited == true { lines.append("The test reached its limit. The last edit may be incomplete.") }
        return lines.joined(separator:"\n")
    }
    private func totals(_ values: [String]) -> String {
        let groups = Dictionary(grouping:values,by:{ $0 })
        return groups.keys.sorted().map { "\($0) \(groups[$0]!.count)" }.joined(separator:", ")
    }
    var text: String {
        let kindLabel = kind == .free ? " · Free writing" : ""
        var lines = ["\(source?.rawValue ?? "Unknown") · build \(rows.first?.build ?? 0) · \(rows.count) events" + kindLabel,summary]
        lines += preview.map { $0.label + " · " + $0.value }
        let reads = fields
        if !reads.isEmpty {
            let unmatched = reads.filter { $0.fixture == nil }.count
            let transitions = reads.filter { $0.newField == true }.count
            let continued = reads.filter { $0.continued == true }.count
            let matches = kind == .free ? "" : " · Unmatched or blocked values \(unmatched)"
            lines.append("Field starts \(transitions) · Continued drafts \(continued)" + matches)
            if kind == .free, let first = reads.first?.length, let last = reads.last?.length {
                lines.append("Field lengths in UTF-16 units · first \(first) · last \(last)")
            }
            if let peak = reads.compactMap(\.subscriptions).max() {
                lines.append("AX change notifications registered \(peak)/2 at most")
            }
            let mismatches = rows.filter { $0.directCount != nil && $0.reportedCount != nil && $0.directCount != $0.reportedCount }.count
            let gaps = zip(reads,reads.dropFirst()).compactMap { a,b in b.newField == false ? (b.us-a.us)/1000 : nil }
            lines.append("AX length disagreements \(mismatches) · Estimated carets \(reads.filter { $0.fallbackCaret == true }.count)")
            lines.append("Slowest read \(rows.compactMap(\.readMS).max() ?? 0) ms · Longest gap within a field \(gaps.max() ?? 0) ms")
        }
        let series: [(String,[String])] = [
            ("Triggers",rows.compactMap { $0.trigger?.rawValue }),
            ("Read paths",reads.compactMap { $0.path?.rawValue }),
            ("Unavailable",rows.compactMap { $0.failure?.rawValue }),
            ("Decisions",reads.compactMap { $0.outcome?.rawValue }),
            ("Retry types",reads.compactMap { $0.retryChange?.rawValue }),
            ("Editor position during retries",reads.compactMap { $0.editorPosition?.rawValue }),
            ("Draft returns",reads.compactMap { $0.draftReturn?.rawValue }),
            ("Docs activity",rows.compactMap { $0.docActivity?.rawValue }),
            ("Docs decisions",rows.compactMap { $0.docDecision?.rawValue }),
            ("Docs line tracking",rows.compactMap { $0.docLine?.rawValue }),
            ("OCR retry reasons",rows.compactMap { $0.retriedAfter?.label }),
            ("OCR failures by cause",rows.compactMap { $0.ocrIssue?.label }),
            ("Reasons",reads.compactMap { $0.interruption?.label }),
            ("Boundaries",rows.filter { $0.event == .finishField }.compactMap { $0.end?.rawValue })]
        for (label,values) in series where !values.isEmpty { lines.append(label + " · " + totals(values)) }
        let timeline = rows.filter { r in
            r.event == .field && r.outcome != .same && r.outcome != .waiting ||
                r.event == .ocr && (r.recognizedPrefix != nil || (r.ageMS ?? 60000) < 1500) ||
                r.retriedAfter != nil || [.output,.finishField,.removed,.focusLeft,.ocrFailed,.imageFailed].contains(r.event)
        }
        if !timeline.isEmpty {
            lines.append(kind == .free ? "Latest decisions · elapsed ms, event, length, activity age" :
                         "Latest decisions · elapsed ms, event, length, match, activity age")
        }
        for row in timeline.suffix(40) {
            var parts = [String(row.us/1000),row.outcome?.rawValue ?? row.event.rawValue]
            if let change = row.retryChange { parts.append(change.rawValue) }
            if let position = row.editorPosition { parts.append(position.rawValue) }
            if let delta = row.largeEdit { parts.append("large edit " + String(delta)) }
            if let first = row.retriedAfter {
                parts.append("retry after " + first.label)
                if row.event == .ocr { parts.append("recovered") }
            }
            if let issue = row.ocrIssue { parts.append(issue.label) }
            if let decision = row.docDecision { parts.append(decision.rawValue) }
            if let activity = row.docActivity { parts.append(activity.rawValue) }
            if let line = row.docLine { parts.append("line " + line.rawValue) }
            if let length = row.draftLength { parts.append("draft length " + String(length)) }
            if let result = row.draftReturn { parts.append("draft return " + result.rawValue) }
            if row.continued == true { parts.append("continued draft") }
            if let p = row.recognizedPrefix { parts.append("OCR match \(p)") }
            if let ms = row.scrollMS, ms < 2800 { parts.append("scroll \(ms) ms") }
            if let id = row.outputID { parts.append("record \(id)") }
            if let n = row.length { parts.append("length \(n)") }
            if let prefix = row.fixture?.prefix { parts.append("match \(prefix)") }
            if let ms = row.ageMS { parts.append("age \(ms) ms") }
            if let reason = row.interruption { parts.append(reason.label) }
            if row.retryResumed == true { parts.append("recovered") }
            if let end = row.end { parts.append(end.rawValue) }
            lines.append(parts.joined(separator:"  "))
        }
        return lines.joined(separator:"\n")
    }
}

// Replay only a contiguous, known editor sequence. The operating system,
// observer schedule and unrecognized text cannot be reconstructed.
extension DiagnosticReport {
    struct Run {
        let inputCount: Int
        let completeInput: Bool
        let fragments: [[String]]
        var exportCount: Int { fragments.count }
        let exact: Bool
        let partial: Bool
        let initialPrefix: Int
        var emptyStart: Bool { initialPrefix == 0 }
        var description: String {
            let input = completeInput ? "Full sentence observed." : "Full sentence absent from replay input."
            let output = exact ? "Exact sentence in export." : "No exact sentence in export."
            var lines = ["Replayed \(inputCount) field reads through the recorder. \(input)",
                         "Temporary export · \(exportCount) \(exportCount == 1 ? "record" : "records"). \(output)"]
            for (index,parts) in fragments.prefix(30).enumerated() {
                lines.append("Replay record \(index + 1) · " + parts.map(\.debugDescription).joined(separator:" … "))
            }
            if !emptyStart { lines.append("Replay started with \(initialPrefix) characters already in the field. They were excluded from the new edit.") }
            if partial { lines.append("Only one continuous sequence was replayable. Other reads were omitted.") }
            return lines.joined(separator:"\n")
        }
    }
    private var sequence: [ProbeRow] {
        var current = [ProbeRow](), best = [ProbeRow](), suffix = [ProbeRow]()
        var rank = 0, bestRank = 0, suffixGrowth = 0
        func close() {
            guard let first = current.first else { return }
            let knownStart = (first.newField == true && first.continued != true && first.outcome == .baseline) ||
                (first.outcome == .cleared && first.fixture?.prefix == 0)
            if knownStart && rank > bestRank { best = current; bestRank = rank }
            // A nonmatching value cannot be reconstructed. If no observed
            // baseline survives, replay only subsequent known growth from a
            // populated field. Never substitute a blank value for missing data.
            let growth = rank - (first.fixture?.prefix ?? 0)
            if !knownStart && growth > suffixGrowth { suffix = current; suffixGrowth = growth }
            current = []
            rank = 0
        }
        for row in rows {
            switch row.event {
            case .field:
                if row.newField == true && row.sameComposer != true { close() }
                guard row.fixture?.value != nil, row.recent != nil, row.caret != nil, row.selection != nil else {
                    close()
                    continue
                }
                current.append(row)
                rank = max(rank,row.fixture?.prefix ?? 0)
            case .unreadable:
                if !current.isEmpty { current.append(row) }
            case .focusLeft, .stop: close()
            default: break
            }
        }
        close()
        return best.isEmpty ? suffix : best
    }

    @MainActor func replay() throws -> Run? {
        guard kind == .sentence, let source, source != .docs else { return nil }
        let sample = sequence
        guard !sample.isEmpty else { return nil }
        // Incomplete timing series support only the original Boolean
        // activity check. Never invent a timestamp for a missing read.
        let hasTiming = sample.allSatisfy { $0.event != .field || $0.ageMS != nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("write-test-" + UUID().uuidString)
        try Vault.makePrivate(dir)
        defer { try? FileManager.default.removeItem(at:dir) }
        var options = Options(["--record","--no-prompts","--no-vision"])
        options.policy = source.policy
        let model = Recorder(options:options,base:dir.appendingPathComponent("scratch"),simulated:true)
        model.appear()
        guard model.live, model.error == nil else { throw CocoaError(.fileWriteUnknown) }
        // Synthetic identifiers model only the observed equality checks.
        // No real window, element, identifier or geometry appears in a log.
        let window = AXUIElementCreateApplication(getpid())
        func editor(_ sequence: Int, _ anchored: Bool) -> FieldID {
            let location = ComposerLocation(window:window,role:"test",identifier:"fixture",
                bounds:anchored ? CGRect(x:0,y:0,width:100,height:40) : nil)
            return FieldID(pid:getpid(),field:AXUIElementCreateApplication(pid_t(sequence+1)),
                           context:"test",composer:location)
        }
        var key = editor(0,false)
        let origin = Date(timeIntervalSinceReferenceDate:0)
        var inputs = 0
        for row in sample {
            let now = origin.addingTimeInterval(Double(row.us)/1_000_000)
            if row.event == .unreadable {
                model.observe(.unavailable(key.pid,"Unavailable"),now:now)
                continue
            }
            guard let value = row.fixture?.value, let pos = row.caret, let length = row.selection,
                  let recent = row.recent else { throw CocoaError(.fileReadCorruptFile) }
            var snap = Snapshot(value:value,selection:NSRange(location:pos,length:length))
            if hasTiming, let age = row.ageMS { snap.activityAge = Double(age) / 1000 }
            guard snap.valid, row.length == value.utf16.count else { throw CocoaError(.fileReadCorruptFile) }
            if row.newField == true { key = editor(inputs,row.anchored == true) }
            model.observe(.field(key,source.rawValue,snap,recent),now:now)
            inputs += 1
        }
        model.stop()
        guard model.error == nil else { throw CocoaError(.fileWriteUnknown) }
        let export = dir.appendingPathComponent("check.jsonl")
        var records = [[String:Any]]()
        if !model.exportRecords.isEmpty {
            guard model.finishExport(to:export) else { throw CocoaError(.fileWriteUnknown) }
            records = try Data(contentsOf:export).split(separator:10).map {
                guard let record = try JSONSerialization.jsonObject(with:Data($0)) as? [String:Any] else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return record
            }
        }
        let exact = records.contains { $0["text"] as? String == FixtureValue.phrase }
        return Run(inputCount:inputs,completeInput:sample.contains { $0.fixture?.prefix == FixtureValue.phrase.count },
                   fragments:records.map { $0["fragments"] as? [String] ?? [] },exact:exact,
                   partial:inputs != fields.count || rows.last?.event != .stop || rows.last?.limited == true,
                   initialPrefix:sample.first?.fixture?.prefix ?? 0)
    }
    @MainActor func replayText() throws -> String {
        if kind == .free { return "Free writing has no text replay. The test log contains measurements only." }
        if source == .docs { return "Google Docs has OCR measurements only. No images were stored for replay." }
        return try replay()?.description ?? "No continuous test sequence to replay. Start in an empty composer and type the test line exactly."
    }
}

import Foundation

// Facts about a draft, never old field values, raw keystrokes, or deleted text.
struct EditSummary: Codable, Equatable {
    enum Basis: String, Codable {
        case draft = "empty_composer"
        case replacement = "composer_replacement"
        case insertion = "inserted_spans"
        var wholeComposer: Bool { self == .draft || self == .replacement }
    }
    enum End: String, Codable {
        case editing, cleared
        case focus = "focus_changed"
        case gap = "read_interrupted"
        case change = "ambiguous_change"
        case stopped = "capture_ended"
        case export = "export_snapshot"
    }
    enum Interruption: String, Codable {
        case activity = "activity_unconfirmed"
        case selection = "selection_in_progress"
        case range = "invalid_range"
        case value = "inconsistent_value"
        var label: String {
            switch self {
            case .activity: return "activity unconfirmed"
            case .selection: return "selection in progress"
            case .range: return "invalid range"
            case .value: return "inconsistent field value"
            }
        }
    }
    let basis: Basis
    let revisions: Int
    var end: End
    var interruption: Interruption? = nil
    var lastEditAtClear: Bool? = nil
}

// Old versions have individual changes, no boundary information and second-
// resolution timestamps. Group only neighboring short pieces for display. A
// group is a time interval, never evidence that a single message was sent.
struct WritingRecord: Identifiable {
    enum Kind: String, Codable {
        case prompt = "submitted_prompt"
        case draft = "chat_draft"
        case insertion = "field_insertion"
        case estimate = "document_change"
        case fragments = "partial_text"
    }
    let observations: [Entry] // chronological
    var first: Entry { observations[0] }
    var id: UUID { first.id }
    var source: String { first.source }
    var startedAt: Date { first.startedAt }
    var updatedAt: Date { observations.last!.updatedAt }
    var fragments: [String] { observations.flatMap(\.fragments) }
    var kind: Kind {
        switch first.method {
        case .prompt, .codex: return .prompt
        case .docs: return .estimate
        case .field:
            switch first.edit?.basis {
            case .draft, .replacement: return .draft
            case .insertion: return .insertion
            case nil: return .fragments
            }
        }
    }
    // Classify the observed boundary, independent of spelling, length or
    // writing style. Nothing here establishes authorship or permission to use
    // the text. Compute on export so existing projects need no migration.
    struct Quality: Codable, Equatable {
        enum Tier: String, Codable {
            case submitted
            case draftCandidate = "draft_candidate"
            case review
        }
        enum Flag: String, Codable {
            case visualEstimate = "visual_estimate"
            case uncertainAuthor = "authorship_uncertain"
            case missingContext = "partial_field"
            case replaced = "replaced_baseline"
            case noClear = "no_clear_observed"
            case interrupted
            case finalAtClear = "final_edit_at_clear"
            case fragments = "fragmented"
            case placeholder = "unexpanded_paste"
        }
        let tier: Tier
        let flags: [Flag]
    }
    var quality: Quality {
        var flags = [Quality.Flag]()
        if observations.count != 1 || first.fragments.count != 1 { flags.append(.fragments) }
        switch kind {
        case .prompt:
            if first.text.range(of:#"(?i)\[pasted (?:text|content)\s*#?\d+"#,options:.regularExpression) != nil {
                flags.append(.placeholder)
            }
            if flags.isEmpty { return Quality(tier:.submitted,flags:[]) }
        case .estimate:
            flags += [.visualEstimate,.uncertainAuthor]
        case .fragments:
            if flags.isEmpty { flags.append(.fragments) }
        case .insertion, .draft:
            let edit = first.edit
            if kind == .insertion { flags.append(.missingContext) }
            if edit?.basis == .replacement { flags.append(.replaced) }
            if edit?.interruption != nil || edit?.end == .change || edit?.end == .gap {
                flags.append(.interrupted)
            } else if edit?.end != .cleared { flags.append(.noClear) }
            if edit?.lastEditAtClear == true { flags.append(.finalAtClear) }
            if flags.isEmpty && edit?.basis == .draft { return Quality(tier:.draftCandidate,flags:[]) }
        }
        return Quality(tier:.review,flags:flags)
    }

    var label: String {
        switch kind {
        case .prompt: return "Submitted prompt"
        case .draft: return "Observed draft"
        case .insertion: return "Inserted text"
        case .estimate: return "OCR estimate"
        case .fragments: return observations.count == 1 ? "Partial text" : "Grouped by time"
        }
    }
    var detail: String {
        switch kind {
        case .prompt: return first.method == .codex ? "Local session" : "Prompt history"
        case .estimate: return "Visible addition · authorship uncertain"
        case .fragments:
            return fragments.count > 1 ? "\(fragments.count) fragments · gaps unknown" : "Start and end unknown"
        case .draft, .insertion:
            guard let edit = first.edit else { return "" }
            let count = "\(edit.revisions) observed " + (edit.revisions == 1 ? "change" : "changes")
            switch edit.end {
            case .cleared: return count + " · field cleared"
            case .gap, .change: return count + " · " + (edit.interruption?.label ?? "interrupted")
            case .editing: return count + " · last snapshot"
            case .focus: return count + " · focus moved"
            case .stopped, .export: return count
            }
        }
    }
    // Display separators are deliberately absent from exported evidence.
    var preview: String { fragments.joined(separator:"…") }

    private static func eligible(_ e: Entry) -> Bool {
        e.method == .field && e.edit == nil && (e.source == Policy.chatName || e.source == "Slack") &&
            e.fragments.count == 1 && e.fragments[0].count <= 12
    }
    // The vault and recorder both keep newest first. Preserve ordering on ties.
    static func group(_ newestFirst: [Entry], excluding: Set<UUID> = []) -> [Self] {
        var records = [Self]()
        var batch = [Entry]()
        func emit() {
            guard !batch.isEmpty else { return }
            records.append(Self(observations:batch))
            batch = []
        }
        for entry in newestFirst.reversed() {
            guard !excluding.contains(entry.id), entry.valid else { emit(); continue }
            guard eligible(entry) else {
                emit()
                records.append(Self(observations:[entry]))
                continue
            }
            if let previous = batch.last {
                let gap = entry.startedAt.timeIntervalSince(previous.updatedAt)
                if previous.source != entry.source || gap < 0 || gap > 5 || batch.count >= 96 ||
                    entry.updatedAt.timeIntervalSince(batch[0].startedAt) > 90 {
                    emit()
                }
            }
            batch.append(entry)
        }
        emit()
        return records.reversed()
    }
}

// Preserve the original, lossless fragments. A single text field is available
// only when it can be copied verbatim without joining across an unknown gap.
extension WritingRecord: Encodable {
    private struct Part: Encodable {
        let id: UUID
        let startedAt: Date
        let updatedAt: Date
        let fragmentCount: Int
    }
    private enum Key: CodingKey {
        case id, source, method, kind, startedAt, updatedAt, fragments, text, edit
        case grouping, observations, hasGaps, submissionConfirmed, quality
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy:Key.self)
        try c.encode(id,forKey:.id)
        try c.encode(source,forKey:.source)
        try c.encode(first.method,forKey:.method)
        try c.encode(kind,forKey:.kind)
        try c.encode(startedAt,forKey:.startedAt)
        try c.encode(updatedAt,forKey:.updatedAt)
        let pieces = fragments
        try c.encode(pieces,forKey:.fragments)
        let interrupted = first.edit?.end == .change || first.edit?.end == .gap
        try c.encode(kind == .fragments || pieces.count > 1 || (kind != .prompt && interrupted),forKey:.hasGaps)
        try c.encode(kind == .prompt,forKey:.submissionConfirmed)
        try c.encode(quality,forKey:.quality)
        if pieces.count == 1 && kind != .fragments { try c.encode(pieces[0],forKey:.text) }
        try c.encodeIfPresent(first.edit,forKey:.edit)
        if observations.count > 1 {
            try c.encode("same_source_time_only",forKey:.grouping)
            try c.encode(observations.map { Part(id:$0.id,startedAt:$0.startedAt,updatedAt:$0.updatedAt,
                                                  fragmentCount:$0.fragments.count) },forKey:.observations)
        }
    }
}

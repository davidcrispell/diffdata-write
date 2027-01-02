import Foundation

// One random ID per transcription session. A track identifies an audio source,
// never the speaker or the person responsible for the words.
struct AudioOrigin: Codable, Equatable {
    enum Track: String, Codable { case safari, microphone, application }
    enum Engine: String, Codable { case apple = "apple_on_device", whisper = "whisper_base_en" }
    enum Provider: String, Codable { case teams }
    let session: UUID
    let track: Track
    let engine: Engine
    var application: CallApp? = nil
    var provider: Provider? = nil
    var speaker: Int? = nil
    var speakerLabel: String {
        if track == .microphone { return "Local mic" }
        return speaker.map { "Speaker \($0) (estimated)" } ?? "Speaker unknown"
    }
    var label: String {
        let prefix = provider == .teams ? "Teams · " : ""
        switch track {
        case .safari: return prefix + "Safari audio"
        case .microphone: return prefix + "Microphone"
        case .application: return prefix + (application?.name ?? "App") + " audio"
        }
    }
    // Keep the stored and exported source stable. Older mic segments have no browser.
    var displayLabel: String {
        guard track == .microphone, let application, application.browser else { return label }
        let service = provider == .teams ? "Teams" : "Meet"
        return "\(service) in \(application.name) · Microphone"
    }
}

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
    // The observed insertion omitted one leading character. Both the
    // composer and a new, independently identified user bubble agreed.
    var visibleInitial: Bool? = nil
    // Every recorded character already belonged to the insertion. The
    // transcript confirmed that the insertion was also the entire message.
    var visibleWhole: Bool? = nil
    var verifiedInsertion: Bool { basis == .insertion && (visibleInitial == true || visibleWhole == true) }
    var fullPrompt: Bool { basis.wholeComposer || verifiedInsertion }
}

// Old versions have individual changes, no boundary information and second-
// resolution timestamps. Group only neighboring short pieces for display. A
// group is a time interval, never evidence that a single message was sent.
struct WritingRecord: Identifiable {
    enum Kind: String, Codable {
        case prompt = "submitted_prompt"
        case response = "agent_response"
        case draft = "chat_draft"
        case insertion = "field_insertion"
        case estimate = "document_change"
        case fragments = "partial_text"
        case speech = "speech_transcript"
        case shared = "collaborative_text"
    }
    let observations: [Entry] // chronological
    // The prompt's vault ID is also the exchange ID. Never export an app's
    // conversation ID or mark an unpaired draft as a submitted request.
    private(set) var turnId: UUID? = nil
    var first: Entry { observations[0] }
    var id: UUID { first.id }
    var source: String { first.source }
    var startedAt: Date { first.startedAt }
    var updatedAt: Date { observations.last!.updatedAt }
    var fragments: [String] { observations.flatMap(\.fragments) }
    var kind: Kind {
        switch first.method {
        case .prompt, .codex, .claude, .earlierPrompt: return .prompt
        case .response, .visibleResponse, .earlierReply: return .response
        case .docs: return .estimate
        case .speech: return .speech
        case .shared: return .shared
        case .field:
            switch first.edit?.basis {
            case .draft, .replacement: return .draft
            case .insertion: return first.edit?.verifiedInsertion == true ? .draft : .insertion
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
            case agent = "agent_response"
            case draftCandidate = "draft_candidate"
            case review
        }
        enum Flag: String, Codable {
            case visualEstimate = "visual_estimate"
            case speechEstimate = "speech_estimate"
            case visibleReply = "visible_reply"
            case earlierChat = "earlier_chat_context"
            case visibleInitial = "initial_matched_on_screen"
            case visibleWhole = "whole_prompt_matched_on_screen"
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
        if first.history != nil { return Quality(tier:.review, flags:[.earlierChat]) }
        var flags = [Quality.Flag]()
        if observations.count != 1 || first.fragments.count != 1 { flags.append(.fragments) }
        switch kind {
        case .prompt:
            if first.text.range(of:#"(?i)\[pasted (?:text|content)\s*#?\d+"#,options:.regularExpression) != nil {
                flags.append(.placeholder)
            }
            if flags.isEmpty { return Quality(tier:.submitted,flags:[]) }
        case .response:
            if first.method == .visibleResponse { flags.append(.visibleReply) }
            if flags.isEmpty { return Quality(tier:.agent,flags:[]) }
        case .shared:
            if first.shared?.via == .ocr { flags.append(.visualEstimate) }
            flags.append(.uncertainAuthor)
        case .estimate:
            flags += [.visualEstimate,.uncertainAuthor]
        case .speech:
            flags += [.speechEstimate,.uncertainAuthor]
        case .fragments:
            if flags.isEmpty { flags.append(.fragments) }
        case .insertion, .draft:
            let edit = first.edit
            if kind == .insertion { flags.append(.missingContext) }
            if edit?.basis == .replacement { flags.append(.replaced) }
            if edit?.visibleInitial == true { flags.append(.visibleInitial) }
            if edit?.visibleWhole == true { flags.append(.visibleWhole) }
            if edit?.interruption != nil || edit?.end == .change || edit?.end == .gap {
                flags.append(.interrupted)
            } else if edit?.end != .cleared { flags.append(.noClear) }
            if edit?.lastEditAtClear == true { flags.append(.finalAtClear) }
            if flags.isEmpty && edit?.basis == .draft { return Quality(tier:.draftCandidate,flags:[]) }
        }
        return Quality(tier:.review,flags:flags)
    }

    var label: String {
        if first.history != nil { return first.method.label }
        switch kind {
        case .prompt: return "Submitted prompt"
        case .response: return "Agent reply"
        case .draft: return "Observed draft"
        case .insertion: return "Inserted text"
        case .estimate: return "OCR estimate"
        case .speech: return "Transcript"
        case .shared: return first.shared?.label ?? "Shared text"
        case .fragments: return observations.count == 1 ? "Partial text" : "Grouped by time"
        }
    }
    var detail: String {
        if let history = first.history {
            return history.via == .desktop ? "Earlier chat · desktop text · time unknown" : "Earlier chat · local ChatGPT export"
        }
        switch kind {
        case .prompt: return first.method == .prompt ? "Prompt history" : "Local session"
        case .response: return first.method == .visibleResponse ? "Visible reply · check for truncation" : "Final reply · local session"
        case .estimate: return "Visible addition · authorship uncertain"
        case .shared: return "May include other people · authorship unverified"
        case .speech:
            let duration = max(1, Int(updatedAt.timeIntervalSince(startedAt).rounded()))
            return "\(duration)s · \(first.audio?.engine == .whisper ? "Whisper" : "Apple Speech") · \(first.audio?.speakerLabel ?? "Speaker unknown")"
        case .fragments:
            return fragments.count > 1 ? "\(fragments.count) fragments · gaps unknown" : "Start and end unknown"
        case .draft, .insertion:
            guard let edit = first.edit else { return "" }
            let count = "\(edit.revisions) observed " + (edit.revisions == 1 ? "change" : "changes")
            switch edit.end {
            case .cleared:
                if edit.visibleWhole == true { return count + " · full prompt verified in chat" }
                return count + (edit.visibleInitial == true ? " · first character verified in chat" : " · field cleared")
            case .gap, .change: return count + " · " + (edit.interruption?.label ?? "interrupted")
            case .editing: return count + " · last snapshot"
            case .focus: return count + " · focus moved"
            case .stopped, .export: return count
            }
        }
    }
    // Display separators are deliberately absent from exported evidence.
    var preview: String { fragments.joined(separator:"…") }
    // A whole desktop composer that cleared is useful for review even if
    // the app never exposed an answer. Clearing it does not prove a send.
    var unpairedDesktopDraft: Bool {
        first.method == .field && first.canHaveReply && turnId == nil
    }

    private static func eligible(_ e: Entry) -> Bool {
        e.method == .field && e.edit == nil && (e.source == Policy.chatName || e.source == "Slack") &&
            e.fragments.count == 1 && e.fragments[0].count <= 12
    }
    // The vault and recorder both keep newest first. Preserve ordering on ties.
    static func group(_ newestFirst: [Entry], excluding: Set<UUID> = []) -> [Self] {
        // A reply cannot leave the project without its matching prompt.
        let referenced = Set(newestFirst.compactMap(\.replyTo))
        var parents = [UUID:String]()
        if !referenced.isEmpty {
            for e in newestFirst where referenced.contains(e.id) && !excluding.contains(e.id) && e.canHaveReply && e.valid {
                parents[e.id] = e.source
            }
        }
        // Place older messages before their recorded prompt without inventing
        // send times for text exposed by Accessibility. Live rows keep their order.
        let earlier = Dictionary(grouping:newestFirst.filter { $0.history != nil },by:{ $0.history!.before })
        var following = [UUID:[Self]]()
        var records = [Self]()
        var batch = [Entry]()
        func emit() {
            guard !batch.isEmpty else { return }
            records.append(Self(observations:batch))
            batch = []
        }
        for var entry in newestFirst.reversed() {
            if entry.history != nil { continue }
            guard !excluding.contains(entry.id), entry.valid else { emit(); continue }
            if let recovered = entry.recoveredUpdates, excluding.contains(recovered.id) {
                entry.recoveredUpdates = nil
            }
            if let parent = entry.replyTo, parents[parent] != entry.source { emit(); continue }
            if let history = earlier[entry.id], entry.canHaveReply, entry.source == Policy.chatName {
                emit()
                var recovered: Entry?
                for item in history.sorted(by:{ $0.history!.offset < $1.history!.offset }) {
                    guard item.valid, !excluding.contains(item.id), item.conversationId == entry.conversationId else { continue }
                    if let parent = item.replyTo, parents[parent] != item.source { continue }
                    if item.history?.offset == 1 { recovered = item; continue }
                    if item.history!.offset > 1 {
                        following[entry.id,default:[]].append(Self(observations:[item]))
                        continue
                    }
                    records.append(Self(observations:[item]))
                }
                records.append(Self(observations:[entry]))
                if let recovered { records.append(Self(observations:[recovered])) }
                continue
            }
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
        if !following.isEmpty {
            // Insert context from after a known exchange after its reply,
            // keeping the order of unrelated live observations unchanged.
            let answered = Set(records.compactMap { $0.first.replyTo })
            records = records.flatMap { item -> [Self] in
                let id = item.first.replyTo ?? item.id
                guard item.first.replyTo != nil || !answered.contains(id),
                      let rest = following[id] else { return [item] }
                return [item] + rest
            }
        }
        let paired = Set(records.compactMap { $0.first.replyTo })
        for i in records.indices {
            if let parent = records[i].first.replyTo { records[i].turnId = parent }
            else if paired.contains(records[i].id) { records[i].turnId = records[i].id }
        }
        return records.reversed()
    }

    // Sort by the most recent member in Review. Keep prompt and reply as
    // independent records for inclusion, deletion, and chronological export.
    struct ReviewGroup: Identifiable {
        let id: UUID
        var records: [WritingRecord]
    }
    static func reviewGroups(_ newestFirst: [WritingRecord]) -> [ReviewGroup] {
        var index = [UUID:Int]()
        var result = [ReviewGroup]()
        for record in newestFirst {
            let id = record.turnId ?? record.id
            if let i = index[id] {
                if record.id == id { result[i].records.insert(record,at:0) }
                else { result[i].records.append(record) }
            } else {
                index[id] = result.count
                result.append(ReviewGroup(id:id,records:[record]))
            }
        }
        return result
    }

    // Project transcripts are a view of existing records, including
    // exchanges captured before history collection was enabled. Never
    // infer that two prompts belong together just because of their times.
    static func clientName(_ source: String) -> String {
        if source == "Claude" { return "Claude desktop" }
        if source == Policy.chatName { return "Codex desktop" }
        return source
    }
    struct Transcript: Identifiable {
        enum Key: Hashable { case chat(UUID), unlinked }
        let id: Key
        var turns: [ReviewGroup]
        var replyCount: Int { turns.filter{ $0.records.count > 1 }.count }
        var draftCount: Int { turns.filter { $0.records.first?.unpairedDesktopDraft == true }.count }
        var counts: String {
            let drafts = draftCount, prompts = turns.count - drafts, replies = replyCount
            var parts = ["\(prompts) " + (prompts == 1 ? "prompt" : "prompts"),
                         "\(replies) " + (replies == 1 ? "reply" : "replies")]
            if drafts > 0 { parts.append("\(drafts) " + (drafts == 1 ? "draft" : "drafts")) }
            return parts.joined(separator:" · ")
        }
        var label: String {
            guard case .chat = id, let first = turns.first?.records.first else { return "Other recorded exchanges" }
            let text = first.preview.split(whereSeparator:\.isWhitespace).joined(separator:" ")
            return WritingRecord.clientName(first.source) + " · " + String(text.prefix(44)) + (text.count > 44 ? "…" : "")
        }
    }
    static func transcripts(_ newestFirst: [WritingRecord], pending: Set<UUID> = []) -> [Transcript] {
        var answers = [UUID:WritingRecord]()
        for row in newestFirst {
            if let parent = row.first.replyTo { answers[parent] = row }
        }
        var index = [Transcript.Key:Int]()
        var chats = [Transcript]()
        for prompt in newestFirst where prompt.first.canHaveReply {
            let reply = answers[prompt.id]
            let chat = prompt.first.conversationId ?? reply?.first.conversationId
            guard chat != nil || reply != nil || pending.contains(prompt.id) || prompt.unpairedDesktopDraft else { continue }
            let key = chat.map(Transcript.Key.chat) ?? .unlinked
            if index[key] == nil {
                index[key] = chats.count
                chats.append(Transcript(id:key,turns:[]))
            }
            guard let i = index[key] else { continue }
            chats[i].turns.append(ReviewGroup(id:prompt.id,records:[prompt]+[reply].compactMap{$0}))
        }
        for i in chats.indices { chats[i].turns.reverse() }
        return chats.filter{$0.id != .unlinked} + chats.filter{$0.id == .unlinked}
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
        case grouping, observations, hasGaps, submissionConfirmed, quality, role, turnId, replyTo, audio, shared, history, conversationId, assistantMessages, fullText
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy:Key.self)
        try c.encode(id,forKey:.id)
        try c.encode(source,forKey:.source)
        try c.encode(first.userAttached == true ? "user_attached_reply" : first.method.rawValue,forKey:.method)
        try c.encode(kind,forKey:.kind)
        try c.encodeIfPresent(turnId,forKey:.turnId)
        try c.encodeIfPresent(first.conversationId,forKey:.conversationId)
        try c.encodeIfPresent(first.history,forKey:.history)
        try c.encodeIfPresent(first.audio,forKey:.audio)
        try c.encodeIfPresent(first.shared,forKey:.shared)
        if kind == .response {
            try c.encode("assistant",forKey:.role)
            try c.encodeIfPresent(first.replyTo,forKey:.replyTo)
            // group(_:excluding:) has already applied the recovery selection.
            // Keep text and fragments unchanged for final-answer consumers.
            try c.encodeIfPresent(first.fullResponse(),forKey:.fullText)
            if let updates = first.allUpdates {
                let messages = updates.map { ["phase":"progress","text":$0] } + [["phase":"final","text":first.text]]
                try c.encode(messages,forKey:.assistantMessages)
            }
        } else if kind == .prompt || (kind == .draft && (first.source == Policy.chatName || first.source == "Claude")) {
            try c.encode("user",forKey:.role)
        }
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

import AppKit
import CoreML
import ScreenCaptureKit
import Vision

struct Line: Equatable {
    let text: String
    let x: CGFloat
    let y: CGFloat
    var height: CGFloat = 0
    // A short OCR reading can end in a misread caret. Accept the longer
    // reading only at the same position, with a stable leading word fragment.
    func grows(from prior: Line) -> Bool {
        guard aligned(with:prior), text.count > prior.text.count else { return false }
        if text.hasPrefix(prior.text) { return true }
        return text.commonPrefix(with:prior.text).count >= max(3,prior.text.count - 2)
    }
    func correctsEnd(of prior: Line) -> Bool {
        aligned(with:prior) && text.count >= 4 && text.count == prior.text.count &&
            text.dropLast() == prior.text.dropLast()
    }
    func aligned(with other: Line) -> Bool {
        abs(y - other.y) < 0.010 && abs(x - other.x) < 0.035
    }
}
struct Page: Equatable {
    let lines: [Line]
    // In-memory scanline comparisons from the same verified document crop.
    // OCR may change a heading or disappear for a frame even though every
    // pixel in that line is unchanged. Do not count that as an edit.
    struct Scanlines: Equatable {
        let width: Int
        let rows: [Int]

        init(pixels: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int) {
            self.width = width
            rows = (0..<height).map { y in
                var row = Hasher()
                row.combine(bytes:UnsafeRawBufferPointer(start:pixels + y*stride,count:width*4))
                return row.finalize()
            }
        }
    }
    var scanlines: Scanlines? = nil

    func stabilizing(against previous: Page?) -> Page {
        guard let previous, let old = previous.scanlines, let scanlines,
              old.width == scanlines.width, old.rows.count == scanlines.rows.count else { return self }
        if old.rows == scanlines.rows { return previous }
        let height = CGFloat(scanlines.rows.count)
        func changed(_ line: Line) -> Bool {
            let radius = max(6,line.height * height / 2) + 2
            let lower = max(0,Int(line.y * height - radius))
            let upper = min(Int(height),Int(ceil(line.y * height + radius)))
            return lower >= upper || !old.rows[lower..<upper].elementsEqual(scanlines.rows[lower..<upper])
        }
        let current = lines.filter(changed)
        let stable = previous.lines.filter { prior in
            !changed(prior) && !current.contains(where:{ $0.aligned(with:prior) })
        }
        guard !stable.isEmpty else { return self }
        let combined = (stable + current).sorted(by:Self.readingOrder)
        guard combined.count <= 200, combined.reduce(0,{ $0 + $1.text.utf8.count }) <= 16000 else { return self }
        return Page(lines:combined,scanlines:scanlines)
    }

    static func readingOrder(_ a: Line, _ b: Line) -> Bool {
        let p = Int(a.y * 180), q = Int(b.y * 180)
        return p == q ? a.x < b.x : p < q
    }
    var string: String { lines.map(\.text).joined(separator: "\n") }

    // A single, localized insertion between stable neighbors. This is evidence of a
    // change on screen, never proof of authorship. Treat reflow and replacements cautiously.
    func insertion(to new: Page) -> String? {
        // Treat line reflow as whitespace. A paragraph wrapping in a narrow
        // window shouldn't look like replacement of an entire page.
        let before = Array(string.replacingOccurrences(of:"\n",with:" "))
        let after = Array(new.string.replacingOccurrences(of:"\n",with:" "))
        guard after.count > before.count, after.count - before.count <= 512 else { return nil }
        if lines.isEmpty {
            guard new.lines.count <= 2, after.count <= 160 else { return nil }
            return new.string
        }
        guard new.lines.count >= lines.count, new.lines.count - lines.count <= 3 else { return nil }
        var prefix = 0
        while prefix < before.count && before[prefix] == after[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < before.count - prefix && before[before.count - suffix - 1] == after[after.count - suffix - 1] { suffix += 1 }
        let removed = before.count - prefix - suffix
        // A wrap may turn an original space into a newline.
        guard removed == 0 || (removed == 1 && before[prefix].isWhitespace) else { return nil }
        guard zip(lines, new.lines).contains(where: { a,b in
            a.aligned(with:b) &&
                (a.text == b.text || b.text.hasPrefix(a.text) || b.text.hasSuffix(a.text) ||
                 a.text.prefix(3) == b.text.prefix(3))
        }) else { return nil }
        let inserted = String(Array(new.string)[prefix..<(after.count - suffix)]).trimmingCharacters(in:.newlines)
        guard !inserted.contains("\u{fffd}"), !Guard.suspect(inserted) else { return nil }
        return inserted
    }

    // One new line below the previous last line, with the prior line still
    // visible in place. Ignore changes in how Vision splits older paragraphs.
    // Never use a matching sentence elsewhere as the source of a draft.
    func appendedLine(in page: Page) -> Line? {
        guard let previous = lines.last, let row = page.lines.last,
              page.lines.count >= 2, row.y > previous.y + 0.012, row.y - previous.y <= 0.18,
              abs(row.x - previous.x) < 0.035, (1...512).contains(row.text.count),
              !row.text.contains("\u{fffd}") else { return nil }
        let neighbor = page.lines[page.lines.count-2]
        guard previous.aligned(with:neighbor), previous.text == neighbor.text,
              row.y - neighbor.y > 0.012 else { return nil }
        return row
    }

    // When recognition of an unrelated line fluctuates, follow only a
    // previously identified, unique insertion at the same screen position.
    // Never copy surrounding lines or guess a missing prefix.
    func continuing(_ insertion: String, to new: Page) -> String? {
        guard insertion.count >= 4, !insertion.contains("\n") else { return nil }
        let matches = lines.filter { $0.text.hasSuffix(insertion) }
        guard matches.count == 1, let line = matches.first else { return nil }
        let head = String(line.text.dropLast(insertion.count))
        let candidates = new.lines.filter { line.aligned(with:$0) && $0.text.hasPrefix(head) }
        guard candidates.count == 1, let next = candidates.first else { return nil }
        let observed = String(next.text.dropFirst(head.count))
        // A blinking caret can change the last one or two OCR characters.
        // Keep the exact new reading only with a substantial stable prefix.
        guard observed.commonPrefix(with:insertion).count >= max(4,insertion.count - 2),
              observed.count <= insertion.count + 512, !observed.contains("\u{fffd}") else { return nil }
        return observed
    }

    // An already observed addition may be followed by several new rows.
    // Require the entire prior viewport to remain in place. Extract the
    // exact suffix from this frame, including intentional repeated lines.
    // No older line can supply words missing from the current image.
    func extendedBlock(_ draft: String, to new: Page) -> String? {
        let count = new.lines.count - lines.count
        guard (1...8).contains(count), draft.count >= 4, !lines.isEmpty,
              count >= 2 || draft.contains("\n"),
              zip(lines,new.lines).allSatisfy({ $0.text == $1.text && $0.aligned(with:$1) }) else { return nil }
        let parts = draft.components(separatedBy:"\n")
        guard parts.count <= lines.count, parts.count + count <= 12,
              let first = parts.first, !first.isEmpty else { return nil }
        let start = lines.count - parts.count
        guard lines[start].text.hasSuffix(first),
              zip(lines.dropFirst(start+1),parts.dropFirst()).allSatisfy({ $0.text == $1 }) else { return nil }
        var prior = new.lines[lines.count-1]
        for row in new.lines.suffix(count) {
            guard abs(row.x - prior.x) < 0.035, row.y - prior.y > 0.012, row.y - prior.y <= 0.18,
                  !row.text.isEmpty, !row.text.contains("\u{fffd}") else { return nil }
            prior = row
        }
        var rows = new.lines.dropFirst(start).map(\.text)
        rows[0] = String(rows[0].suffix(first.count))
        let text = rows.joined(separator:"\n")
        return text.count <= 1536 ? text : nil
    }

    // Case and smart quotes can flicker while the caret crosses a glyph.
    // Compare them loosely here only. The exported text is never normalized.
    private static func comparison(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of:"\n",with:" ").replacingOccurrences(of:"’",with:"'")
    }

    // A change in one OCR glyph need not end a much longer draft.
    // Require the rest of the old prefix, including several characters
    // after the discrepancy, to be present in the same current reading.
    private static func oneGlyphChanged(_ old: String, _ new: String) -> Bool {
        guard old.count >= 8, new.count > old.count else { return false }
        let prefix = old.commonPrefix(with:new).count
        guard prefix >= 3, prefix <= old.count - 4 else { return false }
        return new.dropFirst(prefix+1).starts(with:old.dropFirst(prefix+1))
    }

    // Only consider one literal append at a fixed position, with an
    // unchanged neighbor. The other rows may have minor recognition
    // differences, but none may move or grow. A second, growing observation
    // and independent activity are required before this can be saved.
    func localAppend(in new: Page) -> (line: Line, head: String)? {
        guard lines.count == new.lines.count, lines.count >= 2 else { return nil }
        var candidate: Int?
        for i in lines.indices {
            let old = lines[i], next = new.lines[i]
            guard old.aligned(with:next) else { return nil }
            if old.text == next.text { continue }
            if next.text.count > old.text.count {
                guard candidate == nil, old.text.count >= 4, next.text.count <= old.text.count + 48,
                      next.text.hasPrefix(old.text) else { return nil }
                candidate = i
            } else {
                guard old.text.count == next.text.count, old.text.count >= 6,
                      zip(old.text,next.text).filter({ $0 != $1 }).count == 1 else { return nil }
            }
        }
        guard let i = candidate,
              [i-1,i+1].contains(where:{ lines.indices.contains($0) &&
                  lines[$0].text == new.lines[$0].text && abs(lines[$0].y-lines[i].y) > 0.012 }) else { return nil }
        return (new.lines[i],lines[i].text)
    }

    // Follow a known draft through a visual wrap. Match its exact prior
    // rows uniquely, then follow their positions rather than assuming
    // that the writer is on the last line of the viewport.

    func followingParagraph(_ draft: String, to new: Page) -> String? {
        guard let match = paragraphReading(draft,to:new), !match.needsGrowth else { return nil }
        return match.text
    }

    fileprivate func paragraphReading(_ draft: String, to new: Page) -> (text: String, needsGrowth: Bool)? {
        let parts = draft.components(separatedBy:"\n")
        guard let first = parts.first, !first.isEmpty, parts.count <= 12,
              parts.count <= lines.count, draft.count <= 1536 else { return nil }
        let matches = (0...(lines.count-parts.count)).filter { index in
            lines[index].text.hasSuffix(first) &&
                zip(lines.dropFirst(index+1),parts.dropFirst()).allSatisfy({ $0.text == $1 })
        }
        guard matches.count == 1, let start = matches.first else { return nil }
        let end = start + parts.count
        let prior = Array(lines[start..<end])
        let head = String(prior[0].text.dropLast(first.count))
        let anchors = new.lines.indices.filter { prior[0].aligned(with:new.lines[$0]) }
        guard anchors.count == 1, let index = anchors.first,
              new.lines[index].text.hasPrefix(head) else { return nil }
        let limit: Int
        if end < lines.count {
            // Text below the draft must still bound the edit, in place or
            // pushed down by one verified wrap. Never include the neighbor.
            let below = lines[end], after = index + prior.count
            guard below.y > prior[prior.count-1].y + 0.012, after < new.lines.count else { return nil }
            if below.text == new.lines[after].text, below.aligned(with:new.lines[after]) {
                limit = after
            } else {
                guard after+1 < new.lines.count else { return nil }
                let shifted = new.lines[after+1]
                let dy = new.lines[after].y - new.lines[after-1].y
                guard below.text == shifted.text, abs(below.x-shifted.x) < 0.035,
                      below.aligned(with:shifted) || abs(shifted.y-below.y-dy) < 0.010 else { return nil }
                limit = after+1
            }
        } else { limit = new.lines.count }
        guard (prior.count...min(12,prior.count + 1)).contains(limit-index) else { return nil }
        let current = Array(new.lines[index..<limit])
        guard zip(prior,current).allSatisfy({ $0.aligned(with:$1) }) else { return nil }
        var needsGrowth = false
        if current.count > prior.count {
            let last = current[prior.count], above = current[prior.count-1]
            let priorEnd = prior[prior.count-1].text
            guard last.y - above.y > 0.012, last.y - above.y <= 0.085,
                  abs(last.x - above.x) < 0.035, (1...32).contains(last.text.count) else { return nil }
            if priorEnd == above.text {
                // The first word can land entirely between OCR frames.
                // An adjacent row alone is ambiguous. Keep it provisional
                // until it grows, with the same prior draft and new input.
                guard draft.count >= 4, lines.count + 1 == new.lines.count,
                      zip(prior,current).allSatisfy({ $0.text == $1.text }),
                      !lines.contains(where:{ $0.aligned(with:last) && $0.text == last.text }) else { return nil }
                needsGrowth = true
            } else {
                guard priorEnd.hasPrefix(above.text + " ") else { return nil }
                let moved = String(priorEnd.dropFirst(above.text.count + 1))
                guard !moved.isEmpty, last.text.commonPrefix(with:moved).count >= max(1,moved.count - 1) else { return nil }
            }
        }
        var words = current.map(\.text)
        words[0] = String(words[0].dropFirst(head.count))
        let observed = words.joined(separator:"\n")
        guard !words[0].isEmpty, !observed.contains("\u{fffd}"),
              observed.count <= min(1536,draft.count + 32) else { return nil }
        let old = Page.comparison(draft), next = Page.comparison(observed)
        let shared = old.commonPrefix(with:next).count
        // A short suffix in an existing row needs an intact left anchor.
        // A reflowed last word can move down a row, leaving the same prefix.
        // A deletion can retract a longer tail inside an established draft.
        // Keep both anchors intact and use only the new visible text.
        let backspace = next.count >= 4 && old.hasPrefix(next) && old.count - next.count <= 32
        let corrected = old.count >= 4 && shared >= max(3,old.count - 3)
        guard backspace || corrected || Page.oneGlyphChanged(old,next) ||
                (shared == old.count && shared + head.count >= 4) else { return nil }
        return (observed,needsGrowth)
    }

    // A blinking cursor can toggle a final glyph during a pause. Keep the
    // confirmed draft until the next eligible observation. Never promote
    // an idle frame, strip an actual letter or extend the inactivity limit.
    static func terminalNoise(_ before: String, _ after: String) -> Bool {
        let a = comparison(before), b = comparison(after)
        let same = a.commonPrefix(with:b).count
        guard same >= 4, abs(a.count - b.count) <= 2 else { return false }
        let left = a.dropFirst(same), right = b.dropFirst(same)
        if left == right { return true }
        if left.isEmpty || right.isEmpty {
            let extra = left.isEmpty ? right : left
            return extra.trimmingCharacters(in:.whitespaces).count <= 1 &&
                extra.allSatisfy { $0.isWhitespace || "|¦il1".contains($0) }
        }
        return max(left.count,right.count) <= 3
    }

    // On an initially blank page almost any new text could satisfy the
    // whole-page diff. Reject unrelated swaps after a draft is established.
    static func related(_ previous: String, _ next: String) -> Bool {
        if previous.hasPrefix(next) || next.hasPrefix(previous) { return true }
        let a = previous.replacingOccurrences(of:"\n",with:" ")
        let b = next.replacingOccurrences(of:"\n",with:" ")
        let start = a.commonPrefix(with:b).count
        let end = zip(a.dropFirst(start).reversed(),b.dropFirst(start).reversed()).prefix { $0 == $1 }.count
        return min(a.count,b.count) < 3 || start + end >= min(4,min(a.count,b.count))
    }
}

struct DocumentDraft {
    enum Activity: String, Codable { case baseline, scroll, recent, advanced, continuing, idle, outOfOrder }
    enum Decision: String, Codable { case baseline, unchanged, held, skipped, updated, deleted, blocked, ended }
    private(set) var signal: Activity = .baseline
    private(set) var decision: Decision = .baseline
    private var previousActivity: Date?
    private var lastAdvance: Date?
    let target: DocumentTarget
    private var base: Page?
    private var latest: Page?
    private var pending: Entry?
    var preview: Entry? { blocked ? nil : pending }
    private var blocked = false
    private var uncertain = false
    // A new row can appear one or two frames before its activity signal.
    // It is ineligible for output until a distinct event and further visible
    // growth confirm the row. A static paste, timeout or move cannot confirm it.
    private var tentative: (line: Line, head: String, at: Date, event: Date)?
    // A moved word can precede the next activity sample. Keep this first
    // reading out of the preview until a new event and more text agree.
    private var waitingWrap: (text: String, at: Date, event: Date)?
    private var waitingBlock: (text: String, at: Date, fresh: Bool)?
    private var missingSince: Date?
    private var unstableSince: Date?
    enum LineEvidence: String, Codable {
        case waiting, confirmed, tracked, discarded, paragraph, flicker, blockWaiting, blockConfirmed, missingRow
        case localWaiting, localConfirmed, wholePage, continuedLine, noMatch, differentDraft, awaitingActivity
        case wrapWaiting, wrapConfirmed
    }
    private(set) var lineEvidence: LineEvidence?
    private(set) var lastActivity = Date.distantPast
    private(set) var sampledAt = Date.distantPast
    private(set) var firstEdit: Date?
    init(_ target: DocumentTarget) { self.target = target }


    // Compare reported event times as well as ages. A delayed activity
    // update can be older than one OCR interval even during active typing.
    private mutating func activitySignal(at now: Date, age: TimeInterval, scroll: TimeInterval) -> Activity {
        let gap = now.timeIntervalSince(sampledAt)
        let stamp = age.isFinite && age >= 0 ? now.addingTimeInterval(-age) : nil
        defer { previousActivity = stamp }
        if scroll <= gap && scroll < 2.8 { return .scroll }
        guard base != nil else { return .baseline }
        guard let stamp else { return .idle }
        // With a long gap between images the same event can look recent
        // twice. A blink after a pause must not refresh the activity clock.
        let advanced = previousActivity.map { stamp.timeIntervalSince($0) > 0.01 } ?? true
        if age <= min(1.5,gap + 0.25), age <= 0.25 || advanced { return .recent }
        if let previousActivity, age <= min(1.0,gap + 0.60),
           stamp.timeIntervalSince(previousActivity) > 0.05 {
            lastAdvance = now
            return .advanced
        }
        // One intervening frame can continue a known addition. An old
        // signal alone must never authorize a new line or refresh the clock.
        if let lastAdvance, pending != nil, age <= 1.1, now.timeIntervalSince(lastAdvance) <= 0.35 {
            return .continuing
        }
        return .idle
    }

    mutating func accept(page observed: Page, at now: Date, activity: TimeInterval, scroll: TimeInterval) -> Entry? {
        decision = .baseline
        lineEvidence = nil
        guard now > sampledAt else { signal = .outOfOrder; decision = .skipped; return nil }
        signal = activitySignal(at:now,age:activity,scroll:scroll)
        sampledAt = now
        let page = signal == .scroll ? observed : observed.stabilizing(against:latest)
        if signal == .scroll {
            let e = finish()
            base = page; latest = page
            return e
        }
        guard let startPage = base else { base = page; latest = page; return nil }
        let fresh = signal == .recent || signal == .advanced
        let recent = fresh || signal == .continuing
        if fresh {
            lastActivity = now.addingTimeInterval(-activity)
            if firstEdit == nil { firstEdit = lastActivity }
        }
        if !recent && firstEdit == nil { decision = .skipped; base = page; latest = page; return nil }
        decision = .unchanged
        let changed = latest?.string != page.string
        let newLine = changed ? startPage.appendedLine(in:page) : nil
        let direct = recent && changed ? startPage.insertion(to:page) : nil
        // An otherwise stable viewport can contain a changing OCR glyph
        // outside the editor. Keep the same two-read rule as a new line.
        let local = changed && pending == nil && !blocked && (direct == nil || tentative != nil) &&
            newLine == nil ? startPage.localAppend(in:page) : nil
        let possibleRow = newLine ?? local?.line
        let head = local?.head ?? ""
        var confirmed: String?
        if let first = tentative {
            tentative = nil
            guard let row = possibleRow, first.head == head, now.timeIntervalSince(first.at) <= 1.1,
                  head.isEmpty || row.text.hasPrefix(first.line.text),
                  row.text.count <= first.line.text.count + 32, row.aligned(with:first.line),
                  !Guard.suspect(page.string), !Guard.suspect(row.text),
                  row.text == first.line.text || row.grows(from:first.line) else {
                lineEvidence = .discarded
                decision = .skipped
                _ = finish()
                base = page; latest = page
                return nil
            }
            if fresh && lastActivity.timeIntervalSince(first.event) > 0.05 && row.grows(from:first.line) {
                confirmed = String(row.text.dropFirst(head.count))
                lineEvidence = head.isEmpty ? .confirmed : .localConfirmed
            } else {
                tentative = first
                lineEvidence = head.isEmpty ? .waiting : .localWaiting
                decision = .held
                return nil
            }
        } else if pending == nil, !blocked, direct == nil, let row = possibleRow,
                  row.text.count - head.count <= 12, now.timeIntervalSince(lastActivity) <= 1.1,
                  (local == nil ? latest?.appendedLine(in:page) != nil : fresh && latest?.localAppend(in:page) != nil),
                  !Guard.suspect(page.string), !Guard.suspect(row.text) {
            tentative = (row,head,now,lastActivity)
            lineEvidence = head.isEmpty ? .waiting : .localWaiting
            decision = .held
            return nil
        }
        var block: String?
        if let pending, changed, !blocked, !Guard.suspect(page.string), page.string != startPage.string,
           let text = latest?.extendedBlock(pending.text,to:page) {
            if let seen = waitingBlock {
                let same = text == seen.text
                let growing = text.hasPrefix(seen.text) && text.count <= seen.text.count + 32
                // A trailing glyph may change while a new line is appearing.
                // Recheck this reading on the next frame, keeping the original
                // deadline and requiring the older rows to remain identical.
                if !growing, fresh, now.timeIntervalSince(seen.at) <= 0.65,
                   text.count >= seen.text.count, text.count <= seen.text.count + 12,
                   let tail = seen.text.split(separator:"\n").last, tail.count >= 4,
                   text.hasPrefix(seen.text.dropLast()),
                   text.filter({ $0 == "\n" }).count == seen.text.filter({ $0 == "\n" }).count {
                    waitingBlock = (text,seen.at,true)
                    lineEvidence = .blockWaiting
                    decision = .held
                    return nil
                }
                guard now.timeIntervalSince(seen.at) <= 1.1, growing else {
                    decision = .ended
                    lineEvidence = .discarded
                    let e = finish()
                    base = page; latest = page
                    return e
                }
                if fresh || (recent && seen.fresh && same) {
                    block = text
                    waitingBlock = nil
                    lineEvidence = .blockConfirmed
                } else {
                    lineEvidence = .blockWaiting
                    decision = .held
                    return nil
                }
            } else if recent {
                waitingBlock = (text,now,fresh)
                lineEvidence = .blockWaiting
                decision = .held
                return nil
            }
        } else { waitingBlock = nil }
        // Vision can drop the final row for two consecutive frames while
        // reflowing. Only wait when the immediately preceding part of the
        // same paragraph remains visible at its original coordinates. A
        // readable deletion back to the baseline still takes precedence.
        if changed, direct == nil, page.string != startPage.string, !blocked,
           let text = pending?.text, text.contains("\n"), let latest,
           latest.lines.count == page.lines.count + 1, let last = page.lines.last,
           let prior = latest.lines.dropLast().last, last.aligned(with:prior), last.text == prior.text,
           latest.string.hasSuffix(text), !Guard.suspect(page.string),
           now.timeIntervalSince(lastActivity) <= 1.5, now.timeIntervalSince(firstEdit ?? now) <= 45 {
            if missingSince == nil { missingSince = now }
            if let missingSince, now.timeIntervalSince(missingSince) <= 0.65 {
                lineEvidence = .missingRow
                decision = .held
                return nil
            }
        } else { missingSince = nil }
        // Once we saw a row appear below the original page, match it by
        // position. Multiple other rows can legitimately have the same text.
        var tracked: String?
        if let row = newLine, let latest, let prior = startPage.appendedLine(in:latest),
           prior.text == pending?.text, row.aligned(with:prior),
           row.text == prior.text || row.grows(from:prior) || (fresh && row.correctsEnd(of:prior)) {
            tracked = row.text
        }
        let reading = changed && tracked == nil ? pending.flatMap { latest?.paragraphReading($0.text,to:page) } : nil
        var paragraph = reading?.text
        if let reading, reading.needsGrowth, waitingWrap == nil {
            paragraph = nil
            // Leave a clean, direct page diff and confirmed blocks alone.
            // Do not advance the baseline on a speculative line.
            if block == nil, direct == nil, !blocked, !Guard.suspect(page.string),
               now.timeIntervalSince(lastActivity) <= 1.1, now.timeIntervalSince(firstEdit ?? now) <= 45,
               activity <= 1.5, let last = reading.text.split(separator:"\n").last, last.count <= 12 {
                waitingWrap = (reading.text,now,lastActivity)
                decision = .held
                lineEvidence = .wrapWaiting
                return nil
            }
        }
        let anchored = block ?? tracked ?? paragraph ?? (changed ? pending.flatMap { latest?.continuing($0.text,to:page) } : nil)
        if paragraph != nil { lineEvidence = .paragraph }
        if let held = waitingWrap {
            waitingWrap = nil
            if changed, page.string != startPage.string, !Guard.suspect(page.string) {
                let growing = paragraph.map { $0.hasPrefix(held.text) && $0.count > held.text.count } ?? false
                if now.timeIntervalSince(held.at) > 1.1 || now.timeIntervalSince(firstEdit ?? now) > 45 ||
                   (!growing && paragraph != held.text) {
                    decision = .ended
                    let e = finish()
                    base = page; latest = page
                    return e
                }
                if !fresh || !growing || lastActivity.timeIntervalSince(held.event) <= 0.05 {
                    waitingWrap = held
                    decision = .held
                    lineEvidence = .wrapWaiting
                    return nil
                }
                lineEvidence = .wrapConfirmed
            }
        }
        if !recent && changed && (anchored == nil || anchored != pending?.text) {
            if lineEvidence == nil { lineEvidence = .awaitingActivity }
            if let old = pending?.text, let anchored, !Guard.suspect(page.string),
               Page.terminalNoise(old,anchored), now.timeIntervalSince(lastActivity) <= 8,
               now.timeIntervalSince(firstEdit ?? now) <= 45 {
                decision = .held
                lineEvidence = .flicker
                return nil
            }
            if let old = pending?.text, let paragraph, !Guard.suspect(page.string),
               now.timeIntervalSince(lastActivity) <= 1.1, now.timeIntervalSince(firstEdit ?? now) <= 45,
               activity <= 1.5, paragraph.components(separatedBy:"\n").count > old.components(separatedBy:"\n").count,
               paragraph.replacingOccurrences(of:"\n",with:" ").hasPrefix(old.replacingOccurrences(of:"\n",with:" ")) {
                waitingWrap = (paragraph,now,lastActivity)
                decision = .held
                return nil
            }
            // At a delayed update boundary, wait one frame for independent
            // evidence. Never carry this unconfirmed page into the comparison.
            let canWait = (lastAdvance.map { now.timeIntervalSince($0) <= 0.65 } ?? false) ||
                ((tracked != nil || paragraph != nil) && now.timeIntervalSince(lastActivity) <= 1.1)
            if canWait, pending != nil, !uncertain, activity <= 1.5, anchored != nil, !Guard.suspect(page.string) {
                uncertain = true
                decision = .held
                return nil
            }
            // Native activity can arrive every other image. Keep comparing
            // to the last confirmed text while the current reading settles.
            // An idle frame cannot commit or extend this deadline.
            if canHoldFrame(page,at:now,age:activity) { return nil }
            // Do not fold in a collaborator's change after the user stops.
            decision = .ended
            let e = finish()
            base = page; latest = page
            return e
        }
        if recent && changed {
            let candidate = confirmed ?? block ?? tracked ?? paragraph ?? direct ?? anchored
            if page.string == startPage.string {
                // A return to the baseline is evidence of deletion.
                decision = .deleted
                pending = nil
            } else if Guard.suspect(page.string) {
                decision = .blocked
                pending = nil
                blocked = true
            } else if let insertion = candidate,
                      tracked == insertion || paragraph == insertion || (pending.map { Page.related($0.text,insertion) } ?? true),
                      signal != .continuing || anchored == insertion ||
                        (pending.map { insertion.hasPrefix($0.text) && !insertion.contains("\n") } ?? false) {
                if tracked == insertion { lineEvidence = .tracked }
                if lineEvidence == nil { lineEvidence = direct == insertion ? .wholePage : .continuedLine }
                if insertion != pending?.text {
                    let e = Entry(id: pending?.id ?? UUID(), source: "Google Docs", method: .docs,
                                  startedAt: firstEdit ?? now, updatedAt: now, fragments: [insertion])
                    pending = e.valid ? e : nil
                    decision = pending == nil ? .skipped : .updated
                }
            } else {
                // Distinguish missing anchors from conflicting edits in test
                // reports. Do not persist document text or coordinates.
                if lineEvidence == nil { lineEvidence = candidate == nil ? .noMatch : .differentDraft }
                if canHoldFrame(page,at:now,age:activity) { return nil }
                if !uncertain && !blocked {
                    // Retry against the last confirmed frame.
                    decision = .held
                    uncertain = true
                    return nil
                }
                // The view changed persistently. End this edit and rebaseline.
                decision = .ended
                if page.lines.isEmpty { pending = nil }
                let e = finish()
                base = page; latest = page
                return e
            }
        }
        latest = page
        unstableSince = nil
        uncertain = false
        // Give a writer time to pause mid-sentence. Focus changes, scrolling,
        // export and explicit stop still finish immediately.
        if now.timeIntervalSince(lastActivity) > 8 || now.timeIntervalSince(firstEdit ?? now) > 45 {
            decision = .ended
            return finish()
        }
        return nil
    }
    // Bridge one slow recognition cycle during active editing, but never
    // authorize text by waiting, or carry it across scroll or focus changes.
    private mutating func canHoldFrame(_ page: Page, at now: Date, age: TimeInterval) -> Bool {
        guard !blocked, !page.lines.isEmpty, !Guard.suspect(page.string),
              age <= 1.5, now.timeIntervalSince(lastActivity) <= 1.55,
              now.timeIntervalSince(firstEdit ?? now) <= 45 else { return false }
        let since = unstableSince ?? now
        guard now.timeIntervalSince(since) < 0.8 else { return false }
        unstableSince = since
        uncertain = true
        decision = .held
        return true
    }
    mutating func finish() -> Entry? {
        unstableSince = nil
        let e = blocked ? nil : pending
        pending = nil; blocked = false; uncertain = false; firstEdit = nil; base = latest
        lastAdvance = nil; tentative = nil; waitingWrap = nil; waitingBlock = nil; missingSince = nil
        return e
    }
}

// Timestamp activity at image acquisition, not when a potentially slow Vision
// request finishes. These objects are in memory only and never enter the vault.
struct DocFrame {
    let image: CGImage
    let time: Date
    let activity: TimeInterval
    let scroll: TimeInterval
}

// Only these categories and numerical error codes can reach a test log.
// NSError descriptions, nested errors and userInfo can include private data.
struct OCRIssue: Codable, Equatable {
    enum Category: String, Codable { case vision, recognition, cocoa, pageLimit, cancelled, bitmap, emptyRetry, other }
    let category: Category
    let code: Int?
    var label: String {
        switch category {
        case .pageLimit: return "page size limit"
        case .cancelled: return "cancelled"
        case .bitmap: return "bitmap conversion"
        case .emptyRetry: return "no readable text on retry"
        case .recognition: return "Text recognition" + (code.map { " (\($0))" } ?? "")
        default:
            let name = category == .vision ? "Vision" : category == .cocoa ? "Cocoa" : "Unknown error"
            return name + (code.map { " (\($0))" } ?? "")
        }
    }
    init(_ category: Category, code: Int? = nil) {
        self.category = category
        self.code = code
    }
    init(error: Error) {
        let e = error as NSError
        if error is CancellationError || (e.domain == NSCocoaErrorDomain && e.code == NSUserCancelledError) ||
           (e.domain == VNErrorDomain && e.code == VNErrorCode.requestCancelled.rawValue) {
            self.init(.cancelled)
        } else if e.domain == NSCocoaErrorDomain && e.code == CocoaError.fileReadTooLarge.rawValue {
            self.init(.pageLimit)
        } else if e.domain == "TextRecognition.CRImageReaderError" {
            self.init(.recognition,code:e.code)
        } else {
            self.init(e.domain == VNErrorDomain ? .vision : e.domain == NSCocoaErrorDomain ? .cocoa : .other,
                      code:e.code)
        }
    }
}

struct OCRResult {
    let page: Page?
    var retriedAfter: OCRIssue? = nil
    var failure: OCRIssue? = nil
    var filteredCaret: Bool = false
}

// Work only on the verified document crop. A text insertion point is
// sometimes recognized as I, l, 1, or part of the preceding glyph. Check
// its shape before OCR instead of guessing from the last letter of a word.
enum DocumentImage {
    static func prepare(_ source: CGImage, onRows: ((Page.Scanlines) -> Void)? = nil) -> (image: CGImage, filtered: Bool) {
        let w = source.width, h = source.height
        guard (1...3600).contains(w), (1...3600).contains(h),
              let space = CGColorSpace(name:CGColorSpace.sRGB),
              let bitmap = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
                  space:space,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let data = bitmap.data else { return (source,false) }
        let rect = CGRect(x:0,y:0,width:w,height:h)
        bitmap.setFillColor(CGColor(gray:1,alpha:1))
        bitmap.fill(rect)
        bitmap.draw(source,in:rect)
        let pixels = data.assumingMemoryBound(to:UInt8.self)
        let stride = bitmap.bytesPerRow
        let box = insertionPoint(pixels,width:w,height:h,stride:stride)
        if let box {
            for y in box.rows {
                let row = pixels + y * stride
                for x in box.columns {
                    let p = row + x * 4
                    p[0] = 255; p[1] = 255; p[2] = 255
                }
            }
        }
        guard let image = bitmap.makeImage() else { return (source,false) }
        onRows?(Page.Scanlines(pixels:UnsafePointer(pixels),width:w,height:h,stride:stride))
        return (image,box != nil)
    }

    private struct Stroke {
        let columns: Range<Int>
        let rows: Range<Int>
    }

    // Require a single narrow, solid dark stroke on a light background.
    // It must extend above AND below nearby ink, with blank space to
    // the right. This excludes normal ascenders, rules and table borders.
    private static func insertionPoint(_ pixels: UnsafePointer<UInt8>, width: Int, height: Int,
                                       stride: Int) -> Stroke? {
        func dark(_ x: Int, _ y: Int) -> Bool {
            let p = pixels + y * stride + x * 4
            return p[0] < 110 && p[1] < 110 && p[2] < 110
        }
        func candidate(_ x: Int, _ end: Int, _ h: Int) -> Stroke? {
            let start = end - h
            guard start > 0, x > h, x + h/2 < width,
                  !dark(x-1,start+1) || !dark(x-1,end-2) else { return nil }
            var right = x + 1
            while right < width && dark(right,start+1) && dark(right,end-2) {
                right += 1
                if right - x > max(2,h/10) { return nil }
            }
            guard right + h/3 < width else { return nil }
            var top = end, bottom = start, ink = 0
            for y in start..<end {
                for col in x..<right where !dark(col,y) { return nil }
                let background = pixels + y * stride + (right+1)*4
                guard background[0] >= 235, background[1] >= 235, background[2] >= 235 else { return nil }
                for col in right..<(right+h/3) where dark(col,y) { return nil }
                for col in max(0,x-3*h)..<(x-1) where dark(col,y) {
                    top = min(top,y)
                    bottom = max(bottom,y)
                    ink += 1
                }
            }
            let extent = bottom - top + 1
            guard ink >= h, top - start >= max(2,h/8),
                  extent >= h/3, extent*10 <= h*8 else { return nil }
            if end-1-bottom < max(2,h/16) {
                // Descenders can reach the bottom of the cursor. The
                // baseline of ordinary letters is much more densely inked.
                var edge = 0
                for col in max(0,x-3*h)..<(x-1) where dark(col,end-1) {
                    edge += 1
                }
                guard top - start >= h/6, ink >= 2*h, edge <= max(2,ink/(2*h)) else { return nil }
            }
            return Stroke(columns:x..<right,rows:start..<end)
        }

        var lengths = [Int](repeating:0,count:width)
        var match: Stroke?
        for y in 0..<height {
            for x in 0..<width {
                if dark(x,y) { lengths[x] += 1; continue }
                let h = lengths[x]
                lengths[x] = 0
                if (14...96).contains(h), let stroke = candidate(x,y,h) {
                    guard match == nil else { return nil }
                    match = stroke
                }
            }
        }
        return match
    }
}

enum LocalVision {
    enum Pass { case accurate, retry, fastCPU }
    // Normalize the same crop once for both passes. Only recognition
    // errors can cause a second pass. No additional image is acquired.
    static func read(_ source: CGImage,
                     using run: (CGImage,Pass) throws -> Page = recognize) -> OCRResult {
        var rows: Page.Scanlines?
        let (image,filtered) = DocumentImage.prepare(source) { rows = $0 }
        do {
            var page = try autoreleasepool { try run(image,.accurate) }
            page.scanlines = rows
            return OCRResult(page:page,filteredCaret:filtered)
        } catch {
            let first = OCRIssue(error:error)
            guard first.category != .pageLimit, first.category != .cancelled, !Task.isCancelled,
                  first != OCRIssue(.vision, code:VNErrorCode.outOfMemory.rawValue) else {
                return OCRResult(page:nil,failure:first)
            }
            guard image !== source else {
                return OCRResult(page:nil,retriedAfter:first,failure:OCRIssue(.bitmap))
            }
            do {
                let retry: Pass = first.category == .recognition ? .fastCPU : .retry
                var page = try autoreleasepool { try run(image,retry) }
                page.scanlines = rows
                guard !page.lines.isEmpty else {
                    return OCRResult(page:nil,retriedAfter:first,failure:OCRIssue(.emptyRetry))
                }
                return OCRResult(page:page,retriedAfter:first,filteredCaret:filtered)
            } catch {
                return OCRResult(page:nil,retriedAfter:first,failure:OCRIssue(error:error))
            }
        }
    }
    static func recognize(_ input: CGImage, level: Pass = .accurate) throws -> Page {
        // The accurate image reader can fail even on a clean generated
        // image. For an engine error, change engines on the same crop.
        // Other transient errors use accurate OCR again at a new scale.
        let image: CGImage
        if level != .accurate {
            let longest = max(input.width,input.height)
            let factor: CGFloat = level == .fastCPU ? (longest <= 2400 ? 1.2 : 0.9) : (longest <= 2400 ? 1.5 : 0.85)
            let width = max(1,Int(CGFloat(input.width) * factor))
            let height = max(1,Int(CGFloat(input.height) * factor))
            guard let context = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)
                else { throw CocoaError(.fileReadUnknown) }
            context.interpolationQuality = .high
            context.draw(input,in:CGRect(x:0,y:0,width:width,height:height))
            guard let copy = context.makeImage() else { throw CocoaError(.fileReadUnknown) }
            image = copy
        } else { image = input }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level == .fastCPU ? .fast : .accurate
        request.usesLanguageCorrection = false
        if level == .fastCPU {
            request.recognitionLanguages = ["en-US"]
            for (stage,devices) in try request.supportedComputeStageDevices {
                for device in devices {
                    if case .cpu = device { request.setComputeDevice(device,for:stage); break }
                }
            }
        }
        request.minimumTextHeight = Float(9.0 / Double(image.height))
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let lines = (request.results ?? []).compactMap { obs -> Line? in
            guard let c = obs.topCandidates(1).first, c.confidence >= 0.45 else { return nil }
            let text = c.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text != "|", text != "¦" else { return nil }
            return Line(text:text,x:obs.boundingBox.minX,y:1 - obs.boundingBox.midY,height:obs.boundingBox.height)
        }.sorted(by:Page.readingOrder)
        guard lines.count <= 200, lines.reduce(0, { $0 + $1.text.utf8.count }) <= 16000 else { throw CocoaError(.fileReadTooLarge) }
        return Page(lines: lines)
    }
    static func crop(_ image: CGImage, target: DocumentTarget) -> CGImage? {
        let frame = target.frame, area = target.area
        guard !area.isNull, area.width > 300, area.height > 200 else { return nil }
        let sx = CGFloat(image.width)/frame.width, sy = CGFloat(image.height)/frame.height
        // Leave out browser chrome, the Docs toolbar and the right-hand side panel.
        let margin = max(14, (area.width - 1050) / 2)
        let crop = CGRect(x: (area.minX - frame.minX + margin) * sx,
                          y: (area.minY - frame.minY + 126) * sy,
                          width: (area.width - 2 * margin - 34) * sx,
                          height: (area.height - 146) * sy).integral
        guard crop.width > 100, crop.height > 65 else { return nil }
        return image.cropping(to: crop)
    }

    // Exercise the same direct-window API as Docs while setup is visible, so
    // macOS can show first-use consent before the user opens an editor.
    // Only DiffData's own window is eligible. No other window is a fallback.
    static func startupCheck(ownWindow: CGWindowID?) async -> DocsCheck {
        do {
            try Task.checkCancellation()
            let content = try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true)
            try Task.checkCancellation()
            if let ownWindow {
                guard let window = content.windows.first(where: {
                    $0.windowID == ownWindow && $0.owningApplication?.processID == getpid()
                }) else { return .screenFailed }
                let filter = SCContentFilter(desktopIndependentWindow:window)
                let config = configuration(width:64,height:64)
                // Discard immediately. Neither OCR nor the project sees these pixels.
                _ = try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:config)
            }
        } catch { return .screenFailed }
        guard !Task.isCancelled else { return .idle }
        // Only generated text is presented to Vision during startup.
        return checkBundle() ? .ready : .visionFailed
    }
    static func configuration(width: Int, height: Int) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.capturesAudio = false
        config.width = width
        config.height = height
        return config
    }

    // One matching window. No display, audio, video file, image cache, or network.
    static func sample(_ target: DocumentTarget, policy: Policy) async throws -> DocFrame? {
        let windows = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true).windows
        guard let window = windows.first(where: { $0.windowID == target.windowID && $0.owningApplication?.processID == target.pid }),
              !Task.isCancelled, FieldReader.read(policy, canSeeDocs:true,documentOnly:true).documentTarget == target else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = min(2.0, 3600.0 / max(target.frame.width, target.frame.height))
        let config = configuration(width:Int(target.frame.width * scale),height:Int(target.frame.height * scale))
        guard config.width > 0, config.height > 0, !Task.isCancelled else { return nil }
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let now = Date(), activity = FieldReader.activityAge, scroll = FieldReader.scrollAge
        guard !Task.isCancelled, FieldReader.read(policy,canSeeDocs:true,documentOnly:true).documentTarget == target,
              let body = crop(image, target: target) else { return nil }
        return DocFrame(image:body,time:now,activity:activity,scroll:scroll)
    }
}

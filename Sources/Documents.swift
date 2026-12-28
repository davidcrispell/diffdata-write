import AppKit
import ScreenCaptureKit
import Vision

struct Line: Equatable {
    let text: String
    let x: CGFloat
    let y: CGFloat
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
    private var tentative: (line: Line, at: Date, event: Date)?
    enum LineEvidence: String, Codable { case waiting, confirmed, tracked, discarded }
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
        if age <= min(1.5,gap + 0.25) { return .recent }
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

    mutating func accept(page: Page, at now: Date, activity: TimeInterval, scroll: TimeInterval) -> Entry? {
        decision = .baseline
        lineEvidence = nil
        guard now > sampledAt else { signal = .outOfOrder; decision = .skipped; return nil }
        signal = activitySignal(at:now,age:activity,scroll:scroll)
        sampledAt = now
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
        var confirmed: String?
        if let first = tentative {
            tentative = nil
            guard let row = newLine, now.timeIntervalSince(first.at) <= 1.1,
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
                confirmed = row.text
                lineEvidence = .confirmed
            } else {
                tentative = first
                lineEvidence = .waiting
                decision = .held
                return nil
            }
        } else if pending == nil, !blocked, direct == nil, let row = newLine,
                  row.text.count <= 12, now.timeIntervalSince(lastActivity) <= 1.1,
                  latest?.appendedLine(in:page) != nil, !Guard.suspect(page.string), !Guard.suspect(row.text) {
            tentative = (row,now,lastActivity)
            lineEvidence = .waiting
            decision = .held
            return nil
        }
        // Once we saw a row appear below the original page, match it by
        // position. Multiple other rows can legitimately have the same text.
        var tracked: String?
        if let row = newLine, let latest, let prior = startPage.appendedLine(in:latest),
           prior.text == pending?.text, row.aligned(with:prior),
           row.text == prior.text || row.grows(from:prior) || (fresh && row.correctsEnd(of:prior)) {
            tracked = row.text
        }
        let anchored = tracked ?? (changed ? pending.flatMap { latest?.continuing($0.text,to:page) } : nil)
        if !recent && changed && (anchored == nil || anchored != pending?.text) {
            // At a delayed update boundary, wait one frame for independent
            // evidence. Never carry this unconfirmed page into the comparison.
            let canWait = (lastAdvance.map { now.timeIntervalSince($0) <= 0.65 } ?? false) ||
                (tracked != nil && now.timeIntervalSince(lastActivity) <= 1.1)
            if canWait, pending != nil, !uncertain, activity <= 1.5, anchored != nil, !Guard.suspect(page.string) {
                uncertain = true
                decision = .held
                return nil
            }
            // Do not fold in a collaborator's change after the user stops.
            decision = .ended
            let e = finish()
            base = page; latest = page
            return e
        }
        if recent && changed {
            let candidate = confirmed ?? direct ?? anchored
            if page.string == startPage.string {
                // A return to the baseline is evidence of deletion.
                decision = .deleted
                pending = nil
            } else if Guard.suspect(page.string) {
                decision = .blocked
                pending = nil
                blocked = true
            } else if let insertion = candidate,
                      tracked == insertion || (pending.map { Page.related($0.text,insertion) } ?? true),
                      signal != .continuing || anchored == insertion ||
                        (pending.map { insertion.hasPrefix($0.text) && !insertion.contains("\n") } ?? false) {
                if tracked == insertion { lineEvidence = .tracked }
                if insertion != pending?.text {
                    let e = Entry(id: pending?.id ?? UUID(), source: "Google Docs", method: .docs,
                                  startedAt: firstEdit ?? now, updatedAt: now, fragments: [insertion])
                    pending = e.valid ? e : nil
                    decision = pending == nil ? .skipped : .updated
                }
            } else if !uncertain && !blocked {
                // A single failed comparison must not erase the last good
                // observation. Retry against the same baseline, never this frame.
                decision = .held
                uncertain = true
                return nil
            } else {
                // The view changed persistently. End this edit and rebaseline.
                decision = .ended
                if page.lines.isEmpty { pending = nil }
                let e = finish()
                base = page; latest = page
                return e
            }
        }
        latest = page
        uncertain = false
        // Give a writer time to pause mid-sentence. Focus changes, scrolling,
        // export and explicit stop still finish immediately.
        if now.timeIntervalSince(lastActivity) > 8 || now.timeIntervalSince(firstEdit ?? now) > 45 {
            decision = .ended
            return finish()
        }
        return nil
    }
    mutating func finish() -> Entry? {
        let e = blocked ? nil : pending
        pending = nil; blocked = false; uncertain = false; firstEdit = nil; base = latest
        lastAdvance = nil; tentative = nil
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
    enum Category: String, Codable { case vision, cocoa, pageLimit, cancelled, bitmap, emptyRetry, other }
    let category: Category
    let code: Int?
    var label: String {
        switch category {
        case .pageLimit: return "page size limit"
        case .cancelled: return "cancelled"
        case .bitmap: return "bitmap conversion"
        case .emptyRetry: return "no readable text on retry"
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
}

enum LocalVision {
    // On a recognition error only, try the same verified crop once with
    // Vision's fast recognizer and an independent 8-bit RGB bitmap. Never
    // request a second screenshot, retry a page limit or reinterpret blanks.
    static func read(_ image: CGImage,
                     using run: (CGImage,VNRequestTextRecognitionLevel) throws -> Page = recognize) -> OCRResult {
        do {
            return OCRResult(page:try autoreleasepool { try run(image,.accurate) })
        } catch {
            let first = OCRIssue(error:error)
            guard first.category != .pageLimit, first.category != .cancelled, !Task.isCancelled,
                  first != OCRIssue(.vision, code:VNErrorCode.outOfMemory.rawValue) else {
                return OCRResult(page:nil,failure:first)
            }
            return autoreleasepool {
                let w = image.width, h = image.height
                guard (1...3600).contains(w), (1...3600).contains(h),
                      let space = CGColorSpace(name:CGColorSpace.sRGB),
                      let bitmap = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
                                             space:space,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else {
                    return OCRResult(page:nil,retriedAfter:first,failure:OCRIssue(.bitmap))
                }
                let rect = CGRect(x:0,y:0,width:w,height:h)
                bitmap.setFillColor(CGColor(gray:1,alpha:1))
                bitmap.fill(rect)
                bitmap.draw(image,in:rect)
                guard let copy = bitmap.makeImage() else {
                    return OCRResult(page:nil,retriedAfter:first,failure:OCRIssue(.bitmap))
                }
                do {
                    let page = try run(copy,.fast)
                    // A fallback with no confident lines cannot confirm a deletion.
                    guard !page.lines.isEmpty else {
                        return OCRResult(page:nil,retriedAfter:first,failure:OCRIssue(.emptyRetry))
                    }
                    return OCRResult(page:page,retriedAfter:first)
                } catch { return OCRResult(page:nil,retriedAfter:first,failure:OCRIssue(error:error)) }
            }
        }
    }
    static func recognize(_ image: CGImage, level: VNRequestTextRecognitionLevel = .accurate) throws -> Page {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = false
        request.minimumTextHeight = Float(9.0 / Double(image.height))
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let lines = (request.results ?? []).compactMap { obs -> Line? in
            guard let c = obs.topCandidates(1).first, c.confidence >= 0.45 else { return nil }
            let raw = c.string.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = raw.trimmingCharacters(in: CharacterSet(charactersIn: "|¦"))
            guard !text.isEmpty else { return nil }
            return Line(text: text, x: obs.boundingBox.minX, y: 1 - obs.boundingBox.midY)
        }.sorted { a,b in
            let p = Int(a.y * 180), q = Int(b.y * 180)
            return p == q ? a.x < b.x : p < q
        }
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
              !Task.isCancelled, FieldReader.read(policy, canSeeDocs: true).documentTarget == target else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = min(2.0, 3600.0 / max(target.frame.width, target.frame.height))
        let config = configuration(width:Int(target.frame.width * scale),height:Int(target.frame.height * scale))
        guard config.width > 0, config.height > 0, !Task.isCancelled else { return nil }
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let now = Date(), activity = FieldReader.activityAge, scroll = FieldReader.scrollAge
        guard !Task.isCancelled, FieldReader.read(policy, canSeeDocs: true).documentTarget == target,
              let body = crop(image, target: target) else { return nil }
        return DocFrame(image:body,time:now,activity:activity,scroll:scroll)
    }
}

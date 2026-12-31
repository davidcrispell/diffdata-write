import SwiftUI
import AppKit
import CoreText

// Developer-only, separate app identity. No recorder, permissions, files,
// editor automation or connection to a project. Vision sees only Core Text.
private enum Canvas {
    static let goal = "Blue morning light over the lake."
    static let width = 1200, height = 820
    static func image(_ value: String, caret: Bool) -> CGImage {
        let ctx = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,
                            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray:1,alpha:1))
        ctx.fill(CGRect(x:0,y:0,width:width,height:height))
        let font = CTFontCreateWithName("Arial" as CFString,28,nil)
        func line(_ s: String, _ y: CGFloat, cursor: Bool = false) {
            ctx.textPosition = CGPoint(x:145,y:y)
            let text = CTLineCreateWithAttributedString(NSAttributedString(string:s,attributes:[.font:font]))
            CTLineDraw(text,ctx)
            if cursor {
                let w = CTLineGetTypographicBounds(text,nil,nil,nil)
                ctx.setFillColor(CGColor(gray:0,alpha:1))
                ctx.fill(CGRect(x:ceil(145+w)+1,y:y-7,width:2,height:36))
            }
        }
        line("Observations from the field trip",680)
        line("Older paragraph above the writing area.",625)
        if value.count > 15 {
            line("Blue morning",540)
            line(String(value.dropFirst(13)),497,cursor:caret)
        } else if !value.isEmpty { line(value,540,cursor:caret) }
        line("A separate paragraph below the test.",310)
        return ctx.makeImage()!
    }

    static func run() -> String {
        var report = [checkBundle() ? "Basic check passed" : "Basic check failed",
                      checkVisionRetry() ? "Fallback check passed" : "Fallback check failed"]
        let box = CGRect(x:0,y:0,width:width,height:height)
        let target = DocumentTarget(pid:101,windowID:12,frame:box,area:box,context:"test")
        var inputs = [String](), text = ""
        inputs.append(text)
        for letter in goal { text.append(letter); inputs.append(text) }
        inputs.append(text)
        for cursor in [false,true] {
            var frames = [Page?](), retries = 0, filtered = 0
            var mismatches = [String](), failures = [String]()
            for (i,value) in inputs.enumerated() {
                let result = autoreleasepool { LocalVision.read(image(value,caret:cursor && i <= goal.count)) }
                if result.retriedAfter != nil { retries += 1 }
                if result.filteredCaret { filtered += 1 }
                if let issue = result.failure { failures.append(issue.label) }
                frames.append(result.page)
                let seen = result.page?.lines.filter { $0.y > 0.28 && $0.y < 0.43 }.map(\.text).joined(separator:" ") ?? ""
                if value.trimmingCharacters(in:.whitespaces) != seen {
                    mismatches.append("\(i) “\(seen.suffix(12))”")
                }
            }
            let kind = cursor ? "With caret" : "Without caret"
            report.append("\(kind) · \(frames.count-failures.count)/\(frames.count) frames · \(retries) retries · \(filtered) filtered")
            if let first = failures.first { report.append("First error · "+first) }
            report.append("\(mismatches.count) mismatches · "+mismatches.prefix(7).joined(separator:"  "))
            for stride in [1,3] {
                var d = DocumentDraft(target), output = [String]()
                let start = Date()
                for (i,frame) in frames.enumerated() {
                    guard let page = frame, i % stride == 0 || i == frames.count-1 else { continue }
                    if let entry = d.accept(page:page,at:start.addingTimeInterval(Double(i)*0.095),
                                            activity:i == 0 ? 9 : 0.05,scroll:99) { output.append(entry.text) }
                }
                if let entry = d.finish() { output.append(entry.text) }
                let exact = output == [goal.replacingOccurrences(of:"morning light",with:"morning\nlight")]
                let shown = output.joined(separator:" / ").replacingOccurrences(of:"\n",with:" ")
                report.append("Every \(stride) · \(exact ? "exact" : "mismatch") · \(output.count) records · "+shown.prefix(90))
            }
        }
        return report.joined(separator:"\n")
    }
}

@main private struct CanvasCheck: App {
    @State private var report = "Checking generated text one character at a time…"
    var body: some Scene {
        Window("DiffData OCR Check",id:"results") {
            VStack(alignment:.leading,spacing:12) {
                Text("Generated text only").font(.headline)
                Text(report).font(.system(size:12,design:.monospaced)).textSelection(.enabled)
                Button("Close") { NSApplication.shared.terminate(nil) }
            }.padding(24).frame(width:740,alignment:.leading).task {
                report = await Task.detached(priority:.userInitiated) { Canvas.run() }.value
            }
        }.windowResizability(.contentSize)
    }
}

import AppKit
import CoreText

// The launcher can test this exact binary without any data access or permissions.
private func drawing(_ body: String) -> CGImage {
    let space = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(data: nil, width: 1600, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 1600, height: 1000))
    let font = CTFontCreateWithName("Helvetica" as CFString, 32, nil)
    for (s,y) in [("Browser toolbar must never enter the output", 930),("Existing study notes",520),(body,450)] {
        ctx.textPosition = CGPoint(x: 215, y: y)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.font:font]))
        CTLineDraw(line, ctx)
    }
    return ctx.makeImage()!
}

func checkBundle() -> Bool {
    var draft = FieldDraft(snapForCheck("Earlier "),source:"Fixture")
    _ = draft.observe(snapForCheck("Earlier my writing"), recentActivity:true)
    guard draft.fragments == ["my writing"] else { return false }
    print("PASS · Only the inserted fragment was kept.")
    for source in ["Slack",Policy.chatName] {
        var chat = FieldDraft(snapForCheck("\n"),source:source)
        _ = chat.observe(snapForCheck("A short drfat\n"),recentActivity:true)
        _ = chat.observe(snapForCheck("A short draft.\n"),recentActivity:true)
        guard chat.entry?.text == "A short draft.", chat.entry?.edit?.basis == .draft else { return false }
    }
    print("PASS · Synthetic chat corrections kept one complete draft.")
    let target = DocumentTarget(pid: 101, windowID: 21, frame: CGRect(x: 0,y: 0,width: 800,height: 500),
                            area: CGRect(x: 0,y: 60,width: 800,height: 440), context: "mock")
    guard let first = LocalVision.crop(drawing("Our result"),target:target),
          let last = LocalVision.crop(drawing("Our result looks promising"),target:target) else { return false }
    func read(_ image: CGImage) -> Page? {
        let result = LocalVision.read(image)
        if let issue = result.retriedAfter { print("Generated image · retry after " + issue.label) }
        if let issue = result.failure { print("Generated image · OCR failed · " + issue.label) }
        return result.page
    }
    guard let before = read(first), let after = read(last) else { return false }
    var document = DocumentDraft(target)
    let start = Date()
    _ = document.accept(page:before,at:start,activity:10,scroll:99)
    _ = document.accept(page:after,at:start.addingTimeInterval(0.35),activity:0.05,scroll:99)
    guard !before.string.contains("toolbar"), before.string.contains("Existing study notes"),
          document.finish()?.text.trimmingCharacters(in:.whitespacesAndNewlines) == "looks promising" else {
        print("Mismatch on the synthetic document.", before.string.debugDescription, after.string.debugDescription)
        return false
    }
    print("PASS · Apple Vision read only the added words “looks promising” after comparison.")
    return true
}

// A real engine failure already exercises the CPU fallback. Only force
// the resampling path when the accurate recognizer is available.
func checkVisionRetry() -> Bool {
    let image = drawing("Blue kites fly over forty two trees.")
    let actual = LocalVision.read(image)
    let result = actual.retriedAfter != nil ? actual : LocalVision.read(image) { bitmap, level in
        if level == .accurate { throw CocoaError(.fileReadUnknown) }
        return try LocalVision.recognize(bitmap,level:level)
    }
    if let issue = result.failure { print("Generated image · OCR retry failed · " + issue.label) }
    guard result.retriedAfter != nil, result.page?.string.contains("forty two") == true else { return false }
    print("PASS · The retry read “forty two” on a generated image.")
    return true
}

private func snapForCheck(_ s: String) -> Snapshot {
    Snapshot(value:s,selection:NSRange(location:s.utf16.count,length:0))
}

// Setup checks only the selected connections. No field values, file contents,
// window titles or site URLs are collected by these checks.
enum SourceKey: Hashable {
    case app(String), site(String), tool(Tool), docs, slackWeb
}
enum DocsCheck: Equatable {
    case idle, checking, ready, screenFailed, visionFailed
    var failed: Bool { self == .screenFailed || self == .visionFailed }
    var label: String {
        switch self {
        case .idle: return "Waiting for access"
        case .checking: return "Testing capture…"
        case .ready: return "Capture and OCR tested"
        case .screenFailed: return "Window test failed"
        case .visionFailed: return "OCR test failed"
        }
    }
}
struct SourceChecks {
    // An app-level role is sufficient to test the accessibility connection.
    // A successful connection cannot establish whether a future draft is readable.
    static func application(_ id: String, access: Bool) -> String {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier:id).filter { !$0.isTerminated }
        guard !running.isEmpty else {
            return NSWorkspace.shared.urlForApplication(withBundleIdentifier:id) == nil ? "App not found" : "Waiting for app"
        }
        guard access else { return "Needs access" }
        for app in running {
            let handle = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(handle,0.15)
            var role: CFTypeRef?
            if AXUIElementCopyAttributeValue(handle,kAXRoleAttribute as CFString,&role) == .success,
               role as? String == kAXApplicationRole { return "App reachable" }
        }
        return "Waiting for app access"
    }
    static func history(_ url: URL) -> String {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? "Waiting for history" : "History unavailable" }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd,&info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else {
            return "History unavailable"
        }
        return "History readable"
    }
    static func inspect(_ p: Policy, access: Bool, root: URL? = nil,
                        appCheck: (String,Bool) -> String = application) -> [SourceKey:String] {
        var result = [SourceKey:String]()
        for id in p.apps.keys { result[.app(id)] = appCheck(id,access) }
        for tool in p.tools {
            let file = root?.appendingPathComponent(tool.folder + ".jsonl") ?? tool.path
            let status = history(file)
            result[.tool(tool)] = status
            if (p.collectReplies || (tool == .codex && p.chats)) && status == "Waiting for history" {
                let path = file.deletingLastPathComponent().appendingPathComponent(tool == .codex ? "sessions" : "projects")
                var info = stat()
                if lstat(path.path,&info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR &&
                   info.st_uid == getuid() && FileManager.default.isReadableFile(atPath:path.path) {
                    result[.tool(tool)] = "Session folder found"
                }
            }
        }
        if p.docs || p.slackWeb || !p.domains.isEmpty {
            let browser = Policy.browsers.sorted().contains { appCheck($0,access) == "App reachable" }
            let status = access ? (browser ? "Browser reachable" : "Waiting for browser") : "Needs access"
            if p.docs { result[.docs] = status }
            if p.slackWeb { result[.slackWeb] = status }
            for site in p.domains { result[.site(site)] = status }
        }
        return result
    }
}

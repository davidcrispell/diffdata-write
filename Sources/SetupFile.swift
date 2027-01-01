import Foundation
import Darwin

// Portable invitations are deliberately separate from Project and PendingSetup.
// A file proposes an upper bound on sources, never local access or recording intent.
struct SetupFile: Codable, Equatable {
    let name: String
    let focus: Bool
    let offered: Policy

    enum Issue: Error, LocalizedError {
        case invalid, unsupported, targets, name, location
        var errorDescription: String? {
            switch self {
            case .invalid: return "Choose a valid DiffData setup JSON file. Your selections haven’t changed."
            case .unsupported: return "This file includes a source or setting Write can’t apply. Ask for a Write setup or use the original app."
            case .targets: return "This Focus setup limits collection to specific online items. Open it in Focus to keep those limits."
            case .name: return "Use a short project name without paths or private information."
            case .location: return "Save the setup outside DiffData’s private storage."
            }
        }
    }
    private struct Document: Codable {
        let format: String
        let name: String
        let sources: [String]
        var ocr: Bool?
        var replies: String?
        var purpose: String?
        var days: Int?
        var targets: [String:[String]]?
    }
    private static let writeFormat = "diffdata-write-setup/1"
    private static let focusFormat = "diffdata-focus-setup/1"
    private static let limit = 16384
    private static let apps = [
        "signal": Policy.signalID, "apple_notes": Policy.notesID, "writing": Policy.textEditID,
        "chat": Policy.codexID, "pages": Policy.pagesID, "slack": Policy.slackID,
        "claude_desktop": Policy.claudeID
    ]
    private static let focusSources: Set<String> = ["docs","signal","apple_notes","writing","chat"]
    private static let replyNames: [Policy.ReplyScope:String] = [.off:"off",.agents:"agents",.withChatGPT:"withChatGPT"]

    static func read(_ url: URL) throws -> SetupFile {
        guard url.isFileURL, url.pathExtension.lowercased() == "json" else { throw Issue.invalid }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Issue.invalid }
        let file = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd,&info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= limit,
              let data = try? file.read(upToCount:limit+1), data.count == info.st_size else { throw Issue.invalid }
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> SetupFile {
        guard data.count <= limit,
              let raw = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              let file = try? JSONDecoder().decode(Document.self,from:data),
              [focusFormat,writeFormat].contains(file.format),
              !file.sources.isEmpty, file.sources.count <= 64,
              Set(file.sources).count == file.sources.count else { throw Issue.invalid }
        let focus = file.format == focusFormat
        let keys: Set<String> = focus ? ["format","name","sources","purpose","days","targets"]
                                       : ["format","name","sources","ocr","replies"]
        guard Set(raw.keys).isSubset(of:keys), !raw.values.contains(where:{ $0 is NSNull }) else { throw Issue.invalid }
        let name = file.name.trimmingCharacters(in:.whitespaces)
        guard (1...48).contains(name.count), !Guard.suspect(name),
              name.rangeOfCharacter(from:.controlCharacters.union(.newlines).union(CharacterSet(charactersIn:"/\\"))) == nil
        else { throw Issue.name }
        if focus {
            guard data.count <= 4096, file.purpose == "Evaluation only", file.days == 7 else { throw Issue.invalid }
            guard file.targets?.isEmpty != false else { throw Issue.targets }
            // Focus folder inputs (including Slack excerpts and meetings) cannot
            // safely be translated to access to a running app or a microphone.
            guard Set(file.sources).isSubset(of:focusSources) else { throw Issue.unsupported }
        }
        var policy = Policy()
        policy.apps = [:]; policy.tools = []; policy.docs = false; policy.slackWeb = false
        for source in file.sources {
            switch source {
            case "docs": policy.docs = true
            case "slack_web": policy.slackWeb = true
            case "codex_cli": policy.tools.insert(.codex)
            case "claude_code": policy.tools.insert(.claude)
            case "audio": policy.manualAudio = true
            default:
                if let id = apps[source] {
                    guard let label = Policy.supportedApps[id] else { throw Issue.unsupported }
                    policy.apps[id] = label
                } else if source.hasPrefix("app:") {
                    let id = String(source.dropFirst(4))
                    guard id.utf8.count <= 255, id.range(of:#"\A[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+\z"#,options:.regularExpression) != nil,
                          Guard.allowedApp(id), !Policy.browsers.contains(id), !apps.values.contains(id) else { throw Issue.unsupported }
                    // Never use an app label supplied by a sender.
                    policy.apps[id] = id
                } else if source.hasPrefix("site:") {
                    let host = String(source.dropFirst(5))
                    guard Policy.allowedSite(host), !["docs.google.com","app.slack.com"].contains(host),
                          host.split(separator:".").allSatisfy({ $0.count <= 63 && $0.first != "-" && $0.last != "-" })
                    else { throw Issue.unsupported }
                    policy.domains.insert(host)
                } else { throw Issue.unsupported }
            }
        }
        guard policy.docs || file.ocr == nil,
              let replies = replyNames.first(where:{ $0.value == (file.replies ?? "off") })?.key,
              policy.replyScopes.contains(replies) else { throw Issue.invalid }
        policy.vision = policy.docs && (file.ocr ?? true)
        policy.replyScope = replies
        return SetupFile(name:name,focus:focus,offered:policy)
    }

    static func data(name: String, policy: Policy, focus: Bool = false) throws -> Data {
        var sources = policy.apps.keys.map { id in apps.first(where:{ $0.value == id })?.key ?? "app:" + id }
        if policy.docs { sources.append("docs") }
        if policy.slackWeb { sources.append("slack_web") }
        if policy.tools.contains(.codex) { sources.append("codex_cli") }
        if policy.tools.contains(.claude) { sources.append("claude_code") }
        if policy.manualAudio == true { sources.append("audio") }
        sources += policy.domains.map { "site:" + $0 }
        var doc = Document(format:focus ? focusFormat : writeFormat,name:name,sources:sources.sorted())
        if focus {
            doc.purpose = "Evaluation only"; doc.days = 7
        } else {
            if policy.docs { doc.ocr = policy.vision }
            if policy.collectReplies { doc.replies = replyNames[policy.replyScope] }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
        let data = try encoder.encode(doc)
        _ = try parse(data)
        return data
    }

    func allows(_ policy: Policy) -> Bool {
        Set(policy.apps.keys).isSubset(of:offered.apps.keys) && policy.domains.isSubset(of:offered.domains) &&
        policy.tools.isSubset(of:offered.tools) && (!policy.docs || offered.docs) &&
        (!policy.needsScreen || offered.vision) && (!policy.slackWeb || offered.slackWeb) &&
        (policy.manualAudio != true || offered.manualAudio == true) &&
        (!policy.collectReplies || offered.collectReplies) && (!policy.readChatGPT || offered.readChatGPT) &&
        (!policy.readEarlierChatGPT || !focus)
    }
}

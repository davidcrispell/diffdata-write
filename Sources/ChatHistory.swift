import Foundation
import CryptoKit

// "before" is the ID of a recorded project prompt. Offsets order messages
// within that gap. No provider account, conversation or message identifiers.
struct ChatHistoryOrigin: Codable, Equatable {
    enum Via: String, Codable { case desktop, export }
    let via: Via
    let before: UUID
    let offset: Int
    let sentAt: Date?
}

struct ChatHistoryTurn: Equatable {
    let prompt: String
    var answer: String?
    var askedAt: Date? = nil
    var answeredAt: Date? = nil
    var updates: [String]? = nil

    static func normalized(_ text: String) -> String {
        text.split(whereSeparator:\.isWhitespace).joined(separator:" ").precomposedStringWithCanonicalMapping
    }
    static func allowed(_ text: String) -> Bool {
        text.utf8.count <= Guard.maxText && !normalized(text).isEmpty && !Guard.suspect(text)
    }
    static func fingerprint(_ text: String, project: UUID) -> String {
        let value = project.uuidString + "\n" + normalized(text)
        return Data(SHA256.hash(data:Data(value.utf8))).base64EncodedString()
    }
}

struct RecordedChat {
    let prompt: Entry
    let answer: Entry?
    static func pairs(_ entries: [Entry], excluding: Set<UUID>, allowMissing: Bool = false) -> [Self] {
        var incoming = [UUID:Entry]()
        let answered = Set(entries.compactMap(\.replyTo))
        let recovered = Set(entries.filter { $0.method == .earlierReply }.compactMap(\.replyTo))
        for answer in entries where answer.source == Policy.chatName &&
            (answer.method == .visibleResponse || answer.method == .earlierReply) &&
            answer.userAttached != true && !excluding.contains(answer.id) {
            if let parent = answer.replyTo { incoming[parent] = answer }
        }
        return entries.compactMap { prompt in
            guard prompt.source == Policy.chatName, prompt.canHaveReply, !prompt.method.isEarlier,
                  !excluding.contains(prompt.id) else { return nil }
            if let answer = incoming[prompt.id] { return Self(prompt:prompt,answer:answer) }
            // The recovered reply starts unchecked. Its *selected prompt*
            // can still anchor later reads without using the unchecked text.
            guard allowMissing, prompt.method == .field,
                  !answered.contains(prompt.id) || (recovered.contains(prompt.id) && prompt.conversationId != nil),
                  ChatHistoryTurn.normalized(prompt.text).count >= 24 else { return nil }
            return Self(prompt:prompt,answer:nil)
        }
    }
    func matches(_ turn: ChatHistoryTurn) -> Bool {
        let key = ChatHistoryTurn.normalized(prompt.text)
        guard key == ChatHistoryTurn.normalized(turn.prompt) else { return false }
        // Markdown often renders differently on screen. An exact, distinctive
        // prompt at the recorded send time can still identify the exchange.
        if let time = turn.askedAt, abs(time.timeIntervalSince(prompt.updatedAt)) <= 15, key.count >= 24 {
            return true
        }
        guard let answer, let body = turn.answer, key.count + body.count >= 40 else { return false }
        return ChatHistoryTurn.normalized(body) == ChatHistoryTurn.normalized(answer.text)
    }

    // No timestamps on the desktop. A one-word test is not a chat identity.
    // The caller also checks uniqueness both in the project and in the pane.
    static func distinctive(_ key: String) -> Bool {
        key.count >= 48 && key.split(separator:" ").count >= 6
    }
}

struct ChatHistoryBatch {
    let anchor: RecordedChat
    let turns: [ChatHistoryTurn] // oldest first, strictly before the recorded exchange
    let via: ChatHistoryOrigin.Via
    var matched: ChatHistoryTurn? = nil
    var following: [ChatHistoryTurn] = []

    // A long desktop chat may only mount a handful of turns. Retain one
    // verified sequence for this visit so an overlapping older page can
    // extend it even when the original project exchange is no longer mounted.
    // Titles and window identity alone are never sufficient for continuity.
    func extending(_ page: [ChatHistoryTurn], pairs: [RecordedChat]) -> Self? {
        guard via == .desktop, let matched, !page.isEmpty,
              pairs.contains(where: { $0.prompt.id == anchor.prompt.id && $0.answer?.id == anchor.answer?.id }) else { return nil }
        let prior = turns + [matched] + following
        guard prior.count + page.count <= 4096 else { return nil }
        struct Exchange: Hashable {
            let prompt: String
            let answer: String?
            init(_ turn: ChatHistoryTurn) {
                prompt = ChatHistoryTurn.normalized(turn.prompt)
                answer = turn.answer.map(ChatHistoryTurn.normalized)
            }
        }
        let a = prior.map(Exchange.init), b = page.map(Exchange.init)
        let positions = Dictionary(grouping:a.indices,by:{ a[$0] })
        let incoming = Dictionary(grouping:b.indices,by:{ b[$0] })
        var offsets = Set<Int>()
        for (pair,index) in incoming where index.count == 1 {
            guard let answer = pair.answer, pair.prompt.count + answer.count >= 40,
                  let old = positions[pair], old.count == 1 else { continue }
            offsets.insert(old[0] - index[0])
        }
        guard offsets.count == 1, let shift = offsets.first else { return nil }
        var result = prior
        for i in b.indices where a.indices.contains(shift+i) {
            let j = shift+i
            guard a[j].prompt == b[i].prompt else { return nil }
            if let old = a[j].answer, let new = b[i].answer, old != new { return nil }
            if a[j].answer == nil, b[i].answer != nil { result[j] = page[i] }
            if let extra = page[i].updates {
                var timeline = AssistantTimeline()
                timeline.observe(result[j].updates ?? [])
                timeline.observe(extra)
                result[j].updates = timeline.messages.isEmpty ? nil : timeline.messages
            }
        }
        if shift < 0 { result.insert(contentsOf:page.prefix(-shift),at:0) }
        if shift+b.count > a.count { result.append(contentsOf:page.suffix(shift+b.count-a.count)) }
        return Self.opened(result,pairs:pairs)
    }

    // Prefer an exact project pair over any prompt-only match, even when
    // newer turns are visible. Never use a title, sidebar text or time alone.
    static func opened(_ rows: [ChatHistoryTurn], pairs: [RecordedChat]) -> Self? {
        let recorded = Dictionary(grouping:pairs,by:{ ChatHistoryTurn.normalized($0.prompt.text) })
        let occurrences = Dictionary(grouping:rows,by:{ ChatHistoryTurn.normalized($0.prompt) })
        var fallback: (Int,RecordedChat)?
        func make(_ i: Int, _ anchor: RecordedChat) -> Self {
            Self(anchor:anchor,turns:Array(rows[..<i]),via:.desktop,matched:rows[i],
                 following:Array(rows.dropFirst(i+1)))
        }
        for (i,row) in rows.enumerated().reversed() {
            let key = ChatHistoryTurn.normalized(row.prompt)
            guard let candidates = recorded[key], occurrences[key]?.count == 1, row.answer != nil else { continue }
            let exact = candidates.filter { $0.answer != nil && $0.matches(row) }
            if exact.count == 1 { return make(i,exact[0]) }
            if fallback == nil, candidates.count == 1, let candidate = candidates.first,
               candidate.answer == nil, RecordedChat.distinctive(key) { fallback = (i,candidate) }
        }
        if let (i,candidate) = fallback { return make(i,candidate) }
        return nil
    }
}

struct ChatHistoryPlan {
    var revised = [Entry]()
    var added = [Entry]()

    // Resolve duplicates against every stored observation, even excluded ones.
    // Nothing in a history scan creates a new live observation or a reply watch.
    init(_ batch: ChatHistoryBatch, project: Project, entries: [Entry], excluding: Set<UUID>, now: Date) {
        typealias Turn = ChatHistoryTurn
        guard !batch.turns.isEmpty || !batch.following.isEmpty || batch.matched?.answer != nil else { return }
        let pairs = RecordedChat.pairs(entries,excluding:excluding,allowMissing:true)
        guard let anchor = pairs.first(where: { $0.prompt.id == batch.anchor.prompt.id &&
            $0.answer?.id == batch.anchor.answer?.id && $0.prompt.text == batch.anchor.prompt.text &&
            $0.answer?.text == batch.anchor.answer?.text }) else { return }
        if anchor.answer == nil {
            guard let matched = batch.matched else { return }
            if batch.via == .export {
                guard anchor.matches(matched) else { return }
            } else {
                let key = Turn.normalized(anchor.prompt.text)
                guard RecordedChat.distinctive(key), Turn.normalized(matched.prompt) == key,
                      entries.filter({ $0.source == Policy.chatName && !$0.method.isReply &&
                          Turn.normalized($0.text) == key }).count == 1 else { return }
            }
        }
        let recorded = Dictionary(grouping:pairs.filter{$0.answer != nil},by:{ Turn.normalized($0.prompt.text) })
        let known = Dictionary(grouping: entries.filter {
            $0.source == Policy.chatName && !$0.method.isReply && !$0.method.isEarlier
        },by:{ Turn.normalized($0.text) })
        let occurrences = Dictionary(grouping:batch.turns + batch.following,by:{ Turn.normalized($0.prompt) })
        let answered = Set(entries.compactMap(\.replyTo))
        let prior = Dictionary(grouping:entries.filter { $0.method == .earlierPrompt },by:{ Turn.normalized($0.text) })
        let replies = Dictionary(grouping:entries.filter { $0.method == .earlierReply },by:{ $0.replyTo })
        var verified = [Int:RecordedChat]()
        for (i,turn) in batch.turns.enumerated() {
            guard let candidates = recorded[Turn.normalized(turn.prompt)] else { continue }
            let matches = candidates.filter { $0.prompt.id != anchor.prompt.id &&
                $0.prompt.updatedAt <= anchor.prompt.updatedAt && $0.matches(turn) }
            if matches.count == 1 { verified[i] = matches[0] }
        }
        let linked: [(RecordedChat,Turn?)] = [(anchor,batch.matched)] + verified.map { ($0.value,batch.turns[$0.key]) }
        let ids = Set(linked.compactMap { $0.0.prompt.conversationId })
        guard ids.count <= 1 else { return }
        let chat = ids.first ?? UUID()
        for (pair,turn) in linked {
            for var entry in [pair.prompt,pair.answer].compactMap({$0}) {
                let original = entry
                entry.conversationId = chat
                if entry.method == .visibleResponse, let turn, let final = turn.answer,
                   Turn.normalized(pair.prompt.text) == Turn.normalized(turn.prompt),
                   Turn.normalized(entry.text) == Turn.normalized(final), let updates = turn.updates {
                    // A complete transcript can restore public updates missed
                    // during minimization. Never remove a live-only update.
                    var timeline = AssistantTimeline()
                    timeline.observe(entry.allUpdates ?? [])
                    timeline.observe(updates)
                    if !timeline.messages.isEmpty && timeline.messages != entry.allUpdates {
                        entry.recoveredUpdates = Entry.RecoveredUpdates(id:UUID(),via:batch.via,messages:timeline.messages)
                    }
                }
                if entry != original { revised.append(entry) }
            }
        }
        var before = anchor.prompt.id, offset = 0
        var used = Set<UUID>()
        let removed = project.removedChatMessages ?? []
        func permitted(_ text: String) -> Bool {
            Turn.allowed(text) && (removed.isEmpty || !removed.contains(Turn.fingerprint(text,project:project.id)))
        }
        if anchor.answer == nil, !answered.contains(anchor.prompt.id),
           let match = batch.matched, let answer = match.answer, permitted(answer) {
            let evidence = ChatHistoryOrigin(via:batch.via,before:anchor.prompt.id,offset:1,sentAt:match.answeredAt)
            added.append(Entry(id:UUID(),source:Policy.chatName,method:.earlierReply,startedAt:now,updatedAt:now,
                               fragments:[answer],replyTo:anchor.prompt.id,history:evidence,conversationId:chat,
                               progressMessages:match.updates))
        }
        let preceding = batch.turns.enumerated().reversed().map { ($0.offset,$0.element,false) }
        let following = batch.following.enumerated().map { ($0.offset,$0.element,true) }
        for (i,turn,later) in preceding + following {
            if later { before = anchor.prompt.id; offset = 2 * (i+1) }
            else if let match = verified[i] { before = match.prompt.id; offset = 0; continue }
            else { offset -= 2 }
            let key = Turn.normalized(turn.prompt)
            guard permitted(turn.prompt) else { continue }
            func row(_ text: String, _ parent: UUID?, _ sent: Date?) -> Entry {
                let origin = ChatHistoryOrigin(via:batch.via,before:before,offset:offset + (parent == nil ? 0 : 1),sentAt:sent)
                return Entry(id:UUID(),source:Policy.chatName,method:parent == nil ? .earlierPrompt : .earlierReply,
                             startedAt:now,updatedAt:now,fragments:[text],replyTo:parent,history:origin,conversationId:chat,
                             progressMessages:parent == nil ? nil : turn.updates)
            }
            if let originals = known[key] {
                guard !originals.contains(where:{ excluding.contains($0.id) || answered.contains($0.id) ||
                        $0.id == anchor.prompt.id }) else { continue }
                if originals.count == 1, occurrences[key]?.count == 1,
                   var original = originals.first, original.canHaveReply,
                   original.conversationId == nil || original.conversationId == chat {
                    let timed = turn.askedAt.map { abs(original.updatedAt.timeIntervalSince($0)) <= 15 } ?? false
                    let positioned = later ? original.updatedAt >= anchor.prompt.updatedAt : original.updatedAt <= anchor.prompt.updatedAt
                    let distinctive = original.method == .field && RecordedChat.distinctive(key) && positioned
                    if batch.via == .export ? timed : distinctive {
                        if original.conversationId == nil {
                            original.conversationId = chat
                            revised.append(original)
                        }
                        guard let text = turn.answer, permitted(text) else { continue }
                        var reply = row(text,original.id,turn.answeredAt)
                        reply.history = ChatHistoryOrigin(via:batch.via,before:original.id,offset:1,sentAt:turn.answeredAt)
                        added.append(reply)
                        continue
                    }
                }
                // A coincidentally identical short draft cannot establish a
                // link. Keep the verified conversation's pair as unchecked
                // history instead of dropping the reply or guessing a parent.
                guard batch.via == .desktop else { continue }
            }
            let previous = prior[key]?.filter { $0.conversationId == chat && !used.contains($0.id) } ?? []
            if let stored = previous.first(where:{ e in
                if previous.count == 1 && occurrences[key]?.count == 1 { return true }
                guard let answer = replies[e.id]?.first else { return true }
                return turn.answer.map { Turn.normalized($0) == Turn.normalized(answer.text) } == true
                    || (e.history?.before == before && e.history?.offset == offset)
            }) {
                used.insert(stored.id)
                // A fuller archive can reveal a missing turn in the middle of
                // a desktop snapshot. Reposition the originals without changing
                // text, local IDs, or their inclusion choices.
                if batch.via == .export, stored.history?.before == before {
                    for var existing in [stored] + (replies[stored.id] ?? []) {
                        guard let old = existing.history else { continue }
                        let isReply = existing.method.isReply
                        let updated = ChatHistoryOrigin(via:old.via,before:before,offset:offset + (isReply ? 1 : 0),
                            sentAt:(isReply ? turn.answeredAt : turn.askedAt) ?? old.sentAt)
                        if old != updated { existing.history = updated; revised.append(existing) }
                    }
                }
                if !answered.contains(stored.id),
                   let text = turn.answer, permitted(text) {
                    added.append(row(text,stored.id,turn.answeredAt))
                }
                continue
            }
            let prompt = row(turn.prompt,nil,turn.askedAt)
            added.append(prompt)
            if let text = turn.answer, permitted(text) { added.append(row(text,prompt.id,turn.answeredAt)) }
        }
    }
}

// Read the participant's selected export locally. A current_node path is
// required: flattening mapping.values would mix edits, branches and retries.
enum ChatGPTArchive {
    typealias Object = [String:Any]
    enum Issue: Error { case format, size, canceled }
    static func turns(_ conversation: Object) -> [ChatHistoryTurn]? {
        guard let nodes = conversation["mapping"] as? Object, let leaf = conversation["current_node"] as? String,
              !nodes.isEmpty else { return nil }
        var path = [Object](), visited = Set<String>()
        var key = leaf
        while true {
            guard visited.insert(key).inserted, let node = nodes[key] as? Object else { return nil }
            if let message = node["message"] as? Object { path.append(message) }
            guard let parent = node["parent"], !(parent is NSNull) else { break }
            guard let value = parent as? String else { return nil }
            key = value
        }
        var turns = [ChatHistoryTurn]()
        var pending: Int?
        var timeline = AssistantTimeline()
        for message in path.reversed() {
            guard let author = message["author"] as? Object, let role = author["role"] as? String,
                  role == "user" || role == "assistant" else { continue }
            if role == "user" { pending = nil; timeline = AssistantTimeline() }
            let metadata = message["metadata"] as? Object
            let channel = message["channel"] as? String ?? "final"
            guard metadata?["is_visually_hidden_from_conversation"] as? Bool != true,
                  metadata?["is_user_system_message"] as? Bool != true,
                  (message["recipient"] as? String ?? "all") == "all",
                  channel == "final" || (channel == "commentary" && role == "assistant"),
                  (message["status"] as? String ?? "finished_successfully") == "finished_successfully",
                  let content = message["content"] as? Object,
                  let type = content["content_type"] as? String, ["text","multimodal_text"].contains(type),
                  let parts = content["parts"] as? [Any] else { continue }
            let text = parts.compactMap { $0 as? String }.joined(separator:"\n")
            guard ChatHistoryTurn.allowed(text) else { continue }
            let time = (message["create_time"] as? Double).flatMap {
                (0...32_503_680_000).contains($0) ? Date(timeIntervalSince1970:$0) : nil
            }
            if role == "user" {
                pending = turns.count
                turns.append(ChatHistoryTurn(prompt:text,answer:nil,askedAt:time))
            } else if let i = pending {
                if channel == "commentary" { timeline.observe([text]); continue }
                turns[i].answer = text
                turns[i].answeredAt = time
                turns[i].updates = timeline.updates(before:text)
            }
        }
        return turns
    }

    // Only ever hold one exported conversation at a time. The dialog may
    // select one JSON file, numbered JSON shards or the original ZIP.
    private static func stream(_ file: URL, member: String?, limit: Int, consume: (Data) throws -> Void) throws {
        let process = Process(), pipe = Pipe()
        let handle: FileHandle
        if let member {
            process.executableURL = URL(fileURLWithPath:"/usr/bin/unzip")
            process.arguments = member.isEmpty ? ["-Z1",file.path] : ["-p",file.path,member]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try process.run()
            handle = pipe.fileHandleForReading
        } else { handle = try FileHandle(forReadingFrom:file) }
        defer {
            try? handle.close()
            if member != nil && process.isRunning { process.terminate() }
        }
        var size = 0
        while let chunk = try handle.read(upToCount:262144), !chunk.isEmpty {
            size += chunk.count
            guard size <= limit else { throw Issue.size }
            try consume(chunk)
        }
        if member != nil {
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw Issue.format }
        }
    }

    static func read(_ files: [URL], pairs: [RecordedChat], canceled: () -> Bool = { false }) throws -> [ChatHistoryBatch] {
        guard !pairs.isEmpty else { return [] }
        let byPrompt = Dictionary(grouping:pairs,by:{ ChatHistoryTurn.normalized($0.prompt.text) })
        var matches = [ChatHistoryBatch]()
        var counts = [UUID:Int]()
        var inspected = 0, total = 0
        func consider(_ data: Data) throws {
            try autoreleasepool {
                guard let object = try JSONSerialization.jsonObject(with:data) as? Object,
                      let messages = turns(object) else { return }
                inspected += 1
                var latest: (Int,RecordedChat)?
                for (i,message) in messages.enumerated() {
                    guard let options = byPrompt[ChatHistoryTurn.normalized(message.prompt)] else { continue }
                    let found = options.filter { $0.matches(message) }
                    for choice in found { counts[choice.prompt.id, default:0] += 1 }
                    if found.count == 1 { latest = (i,found[0]) }
                }
                if let (i,match) = latest {
                    // Include completed exchanges after the last recorded
                    // prompt as well as those from before recording began.
                    let following = messages.dropFirst(i+1).filter { $0.answer != nil }
                    matches.append(ChatHistoryBatch(anchor:match,turns:Array(messages[..<i]),via:.export,
                                                    matched:messages[i],following:Array(following)))
                }
            }
        }
        for file in files {
            let props = try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
            guard file.isFileURL, props.isRegularFile == true, props.isSymbolicLink != true else { throw Issue.format }
            var members: [String?] = [nil]
            if file.pathExtension.lowercased() == "zip" {
                var names = Data()
                try stream(file,member:"",limit:8_388_608) { names.append($0) }
                let listed = String(decoding:names,as:UTF8.self).split(separator:"\n").map(String.init)
                    .filter { $0.range(of:#"^conversations(?:-[0-9]+)?\.json$"#,options:.regularExpression) != nil }
                guard !listed.isEmpty, listed.count <= 512, Set(listed).count == listed.count else { throw Issue.format }
                members = listed
            }
            for name in members {
                var object = Data(), depth = 0, quoted = false, escaped = false
                var started = false, ended = false, expectObject = true, hasObject = false
                try stream(file,member:name,limit:1_073_741_824) { bytes in
                    guard !canceled() else { throw Issue.canceled }
                    total += bytes.count
                    guard total <= 2_147_483_648 else { throw Issue.size }
                    for byte in bytes {
                        if depth == 0 {
                            if [9,10,13,32].contains(byte) { continue }
                            guard !ended else { throw Issue.format }
                            if !started && byte == 91 { started = true; continue }
                            guard started else { throw Issue.format }
                            if byte == 93 && (!expectObject || !hasObject) { ended = true; continue }
                            if byte == 44 && !expectObject { expectObject = true; continue }
                            guard expectObject && byte == 123 else { throw Issue.format }
                        }
                        object.append(byte)
                        guard object.count <= 67_108_864 else { throw Issue.size }
                        if escaped { escaped = false; continue }
                        if quoted && byte == 92 { escaped = true; continue }
                        if byte == 34 { quoted.toggle() }
                        if quoted { continue }
                        if byte == 123 { depth += 1 }
                        if byte == 125 {
                            depth -= 1
                            if depth == 0 {
                                try consider(object)
                                object.removeAll(keepingCapacity:true)
                                expectObject = false; hasObject = true
                            }
                        }
                    }
                }
                guard ended, depth == 0, !quoted else { throw Issue.format }
            }
        }
        guard inspected > 0 else { throw Issue.format }
        // A duplicate exchange across branches, files or chats is ambiguous.
        return matches.filter { counts[$0.anchor.prompt.id] == 1 }
    }
}

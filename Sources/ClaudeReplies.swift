import ApplicationServices
import Foundation

// Claude desktop exposes an ordered "Chat messages" region in the web area.
// The short accessibility heading and loose activity line are not the body.
// Read only the new numbered pair, even when older rows have been remounted.
struct ClaudeConversation<N: ChatHierarchy> where N.Child == N {
    private var deadline = Date().addingTimeInterval(0.85)
    private var budget = 440
    private var limited = false
    private var stopped = false
    private var transcript: N?
    private var ambiguous = false
    private(set) var lastShape = ""
    private(set) var observedFirstTurn = false

    static func page(of editor: N) -> N? {
        var current = editor
        for _ in 0..<32 {
            guard let parent = current.parentInChat, let info = parent.traits,
                  !ddReplyExcluded(info), !["AXWindow","AXApplication"].contains(info.role) else { return nil }
            if info.role == "AXWebArea" { return parent }
            current = parent
        }
        return nil
    }

    private mutating func traits(_ node: N) -> ChatTraits? {
        guard budget > 0, Date() < deadline else { limited = true; return nil }
        budget -= 1
        guard let info = node.traits, !ddReplyExcluded(info) else { return nil }
        return info
    }
    private func label(_ node: N) -> String {
        node.chatLabel().trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
    }
    // Only traverse structural wrappers in this page. Do not descend into the
    // sidebar, tools, links, a different web area or the message region itself.
    private mutating func locate(_ node: N, depth: Int) {
        guard depth > 0, let info = traits(node) else { return }
        if info.role == "AXButton" {
            if ["stop","stop generating","stop response","stop generating response","stop streaming"].contains(label(node)) {
                stopped = true
            }
            return
        }
        guard ["AXGroup","AXGenericElement","AXSection","AXScrollArea","AXList","AXDocument","AXSplitGroup","AXWebApplication"].contains(info.role) else { return }
        let name = label(node)
        if name == "chat messages" {
            if transcript != nil { ambiguous = true }
            transcript = node
            return
        }
        guard name.isEmpty || name == "primary pane" || info.subrole == "AXLandmarkMain",
              let children = node.childrenInChat, children.count <= 32 else { return }
        for child in children { locate(child,depth:depth-1) }
    }

    // Number and total must agree, including when only the tail is mounted.
    private func number(_ node: N) -> (index:Int, total:Int)? {
        let parts = label(node).split(whereSeparator: \.isWhitespace)
        guard parts.count == 4, parts[0] == "message", parts[2] == "of",
              let i = Int(parts[1]), let count = Int(parts[3]), i > 0, i <= count, count < 1_000_000 else { return nil }
        return (i,count)
    }
    private mutating func rows(_ pane: N, depth: Int = 0) -> [N]? {
        guard depth < 5, let children = pane.childrenInChat, children.count <= 5000 else { return nil }
        // Claude can append a non-message spacer or status after the last
        // numbered row. Find the numbered siblings, ignoring only controls.
        // An import must still account for every ordinal it requested.
        let groups = ["AXGroup","AXGenericElement","AXSection","AXList","AXListItem","AXArticle","AXRow"]
        var containers = [N]()
        for child in children.reversed() {
            guard let t = traits(child) else { continue }
            guard groups.contains(t.role) else { continue }
            if number(child) != nil {
                if let last = children.last, number(last) != nil { return children }
                return children.filter { number($0) != nil }
            }
            containers.append(child)
            if containers.count == 8 { break }
        }
        for child in containers {
            if let result = rows(child,depth:depth+1) { return result }
        }
        return nil
    }
    private func leaf(_ node: N) -> String {
        if let s = node.chatValue(), !s.isEmpty { return s }
        return node.chatLabel()
    }
    // Headings may be abbreviated. Never return one as the transcript body.
    private mutating func contents(_ row: N, speaker: String) -> (nodes: [N], heading: String)? {
        var current = row
        for _ in 0..<5 {
            guard let children = current.childrenInChat, let first = children.first,
                  children.count <= 64, let info = traits(first) else { return nil }
            if info.role == "AXHeading" {
                var name = leaf(first)
                if !name.lowercased().hasPrefix(speaker), let child = first.childrenInChat?.first,
                   let t = traits(child), t.role == "AXStaticText" { name = leaf(child) }
                guard name.lowercased().hasPrefix(speaker) else { return nil }
                return (Array(children.dropFirst()), String(name.dropFirst(speaker.count)))
            }
            // A model-switch announcement can follow the message wrapper.
            // Only the first structural child can supply the speaker and body.
            guard children.count == 1 || (children.count == 2 && speaker == "claude responded:" &&
                children.last?.traits?.role == "AXStaticText"),
                  ["AXGroup","AXGenericElement","AXSection"].contains(info.role) else { return nil }
            current = first
        }
        return nil
    }

    private mutating func body(_ nodes: [N], depth: Int = 0, inline: Bool = false) -> String? {
        guard depth < 24, nodes.count <= budget else { limited = true; return nil }
        var result = ""
        for n in nodes {
            guard let info = traits(n) else { return nil }
            if ["AXApplicationStatus","AXStatus"].contains(info.subrole) { continue }
            let text: String
            switch info.role {
            case "AXStaticText","AXText":
                text = leaf(n)
            case "AXListMarker":
                let marker = leaf(n).trimmingCharacters(in:.whitespacesAndNewlines)
                text = marker.isEmpty ? "• " : marker + " "
            case "AXGroup","AXGenericElement","AXSection","AXLink","AXParagraph","AXHeading",
                 "AXList","AXListItem","AXCode","AXPreformattedText","AXBlockQuote","AXTable","AXRow","AXCell":
                let join = inline || ["AXParagraph","AXLink","AXHeading","AXCode","AXPreformattedText"].contains(info.role)
                guard let children = n.childrenInChat, !children.isEmpty,
                      let value = body(children,depth:depth+1,inline:join) else { return nil }
                text = value
            case "AXButton" where ["copy","copy code","copy to clipboard"].contains(label(n)):
                continue // a code-block copy button is not a completion signal
            default: return nil
            }
            guard !text.isEmpty else { continue }
            if !inline, !result.isEmpty, result.last?.isWhitespace != true,
               text.first?.isWhitespace != true, text.first.map({ !",.;:!?)]}".contains($0) }) == true {
                result += "\n\n"
            }
            result += text
            guard result.utf8.count <= Guard.maxText else { return nil }
        }
        return result
    }
    private mutating func actions(_ node: N) -> Set<String>? {
        guard let t = traits(node), t.role == "AXToolbar", label(node) == "message actions",
              let children = node.childrenInChat, children.count <= 20 else { return nil }
        var names = Set<String>()
        for child in children {
            guard let info = traits(child), ["AXButton","AXCheckBox","AXToggleButton"].contains(info.role) else { continue }
            names.insert(label(child))
        }
        return names
    }
    private mutating func userText(_ row: N) -> String? {
        guard var nodes = contents(row,speaker:"you said:")?.nodes, !nodes.isEmpty else { return nil }
        if nodes.count == 1, let group = nodes.first, let t = traits(group),
           ["AXGroup","AXGenericElement"].contains(t.role), let children = group.childrenInChat { nodes = children }
        if let bar = nodes.last, actions(bar) != nil ||
            (bar.traits?.role == "AXButton" && label(bar) == "show message actions") { nodes.removeLast() }
        guard let text = body(nodes)?.trimmingCharacters(in:.whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    private mutating func matches(_ row: N, _ prompt: String) -> Bool {
        guard let text = userText(row) else { return false }
        return text.split(whereSeparator:\.isWhitespace) == prompt.split(whereSeparator:\.isWhitespace)
    }

    // Claude uses the first sentence as a heading, even on longer answers.
    // A heading corroborates a loose paragraph but is never itself the body.
    private func beginsWithHeading(_ text: String, _ heading: String) -> Bool {
        func normalized(_ value: String) -> String {
            value.split(whereSeparator:\.isWhitespace).joined(separator:" ")
                .replacingOccurrences(of:"’",with:"'").replacingOccurrences(of:"‘",with:"'")
                .replacingOccurrences(of:"“",with:"\"").replacingOccurrences(of:"”",with:"\"")
        }
        let answer = normalized(text)
        var prefix = normalized(heading)
        let abbreviated = prefix.hasSuffix("…") || prefix.hasSuffix("...")
        if abbreviated { prefix.removeLast(prefix.hasSuffix("…") ? 1 : 3) }
        guard !prefix.isEmpty, answer.hasPrefix(prefix) else { return false }
        if answer == prefix || abbreviated { return true }
        return answer.dropFirst(prefix.count).first?.isWhitespace == true
    }

    private mutating func answerText(_ message: (nodes:[N], heading:String)) -> (DesktopReplyStatus,String?) {
        let nodes = message.nodes
        guard let bar = nodes.last, let controls = actions(bar), controls.contains("copy"),
              !controls.isDisjoint(with:["good response","bad response","read aloud","retry"]),
              !controls.contains("edit") else { return (.noFinish,nil) }
        let parts = nodes.dropLast()
        let structured = parts.drop(while: { ["AXStaticText","AXText"].contains($0.traits?.role ?? "") })
        // Prefer a corroborated structured answer. In this layout any loose
        // preceding activity line can stay unread. Other layouts expose the
        // first and last paragraphs as text and middle paragraphs as groups.
        let main = structured.isEmpty ? nil : body(Array(structured))?.trimmingCharacters(in:.whitespacesAndNewlines)
        if let main, !main.isEmpty, (structured.count == parts.count || beginsWithHeading(main,message.heading)) {
            return (.checking,main)
        }
        guard let all = body(Array(parts))?.trimmingCharacters(in:.whitespacesAndNewlines),
              !all.isEmpty, beginsWithHeading(all,message.heading) else { return (.ambiguous,nil) }
        return (.checking,all)
    }

    // Electron sometimes inserts extra groups between a message, its
    // heading, the body and the toolbar. Walk only that numbered row and
    // require both the speaker marker and the final message controls.
    private mutating func flattened(_ row: N, speaker: String, streaming: Bool = false) -> String? {
        let assistant = speaker == "claude responded:"
        var header: String?, pieces = [String](), actions = Set<String>()
        var finished = false, unsafe = false
        #if WRITE_AGENT_CHECK
        var evidence = [String]()
        #endif
        func clean(_ value: String) -> String {
            value.replacingOccurrences(of:"\u{200b}",with:"")
                .trimmingCharacters(in:.whitespacesAndNewlines)
        }
        func isHeading(_ value: String) -> Bool { clean(value).lowercased().hasPrefix(speaker) }
        func walk(_ node:N, depth:Int, bar:Bool) {
            guard !unsafe, depth < 20, !Task.isCancelled else { unsafe = true; return }
            guard let info = traits(node) else { return }
            let role = info.role
            if ["AXApplicationStatus","AXStatus"].contains(info.subrole) { return }
            let name = node.chatLabel()
            let caption = clean(name).lowercased()
            let action = ["AXButton","AXCheckBox","AXToggleButton","AXRadioButton"].contains(role)
            let staticText = ["AXStaticText","AXText"].contains(role)
            if role == "AXListMarker", header != nil, !finished {
                let marker = clean(leaf(node))
                pieces.append(marker.isEmpty ? "• " : marker + " ")
                return
            }
            let heading = role == "AXHeading"
            let toolbar = role == "AXToolbar" || caption == "message actions"
            let tool = caption == "show message actions"
            #if WRITE_AGENT_CHECK
            if evidence.count < 90 {
                let label = heading ? "H" : staticText ? "T" : action ? "B" : toolbar ? "A" :
                    (role == "AXGroup" ? "G" : "X")
                evidence.append("\(depth)" + label + (isHeading(name) ? "+" : tool ? "!" : ""))
            }
            #endif
            if action || tool {
                if tool { finished = true }
                if ["copy","retry","edit","good response","bad response","read aloud"].contains(caption) {
                    actions.insert(caption)
                }
                return
            }
            if toolbar { finished = true }
            if header == nil, isHeading(name) {
                header = String(clean(name).dropFirst(speaker.count))
                if heading || staticText { return }
            }
            if staticText {
                guard !finished, !bar else { return }
                let text = leaf(node)
                if header == nil && isHeading(text) {
                    header = String(clean(text).dropFirst(speaker.count))
                } else if header != nil && !text.isEmpty && !(pieces.isEmpty && isHeading(text) &&
                              clean(String(clean(text).dropFirst(speaker.count))) == clean(header ?? "")) {
                    pieces.append(text)
                }
                return
            }
            guard !["AXApplication","AXWindow","AXWebArea","AXImage","AXMenuItem","AXDisclosureTriangle"].contains(role) else { return }
            let list = ["AXList","AXContentList","AXListItem","AXTable","AXRow"].contains(role) && header != nil && !finished
            let children = node.childrenInChat ?? []
            guard children.count <= budget else { unsafe = true; return }
            let start = pieces.count
            for child in children { walk(child,depth:depth+1,bar:bar || toolbar) }
            if list && pieces.count == start { unsafe = true }
        }
        walk(row,depth:0,bar:false)
        #if WRITE_AGENT_CHECK
        lastShape = "speaker \(header != nil) · text \(pieces.count) · actions \(actions.count) · excluded \(unsafe) · finished \(finished) " + evidence.joined(separator:" ")
        #endif
        guard !unsafe, !limited, let header, !pieces.isEmpty else { return nil }
        if assistant {
            guard !actions.contains("edit") else { return nil }
            if !streaming {
                guard finished, actions.contains("copy"),
                      !actions.isDisjoint(with:["retry","read aloud","good response","bad response"]) else { return nil }
            }
        } else {
            guard finished || actions.contains("edit") else { return nil }
        }
        // Skip optional activity before the first answer paragraph. Never treat
        // an uncorroborated activity label, heading or timestamp as the reply.
        // Collapsed activity can contain multiple summaries. Locate the
        // speaker's first visible words across inline runs without imposing
        // an arbitrary number of preceding activity nodes.
        var start = 0
        if assistant {
            func compact(_ text: String) -> String {
                clean(text).filter { !$0.isWhitespace }
                    .replacingOccurrences(of:"’",with:"'").replacingOccurrences(of:"‘",with:"'")
                    .replacingOccurrences(of:"“",with:"\"").replacingOccurrences(of:"”",with:"\"")
            }
            var key = compact(header)
            if key.hasSuffix("…") { key.removeLast() }
            else if key.hasSuffix("...") { key.removeLast(3) }
            guard !key.isEmpty else { return nil }
            let snippets = pieces.map(compact)
            guard let first = snippets.indices.first(where: { i in
                guard !snippets[i].isEmpty else { return false }
                var candidate = snippets[i]
                var end = i
                while candidate.count < key.count && key.hasPrefix(candidate) && end + 1 < snippets.count {
                    end += 1
                    candidate += snippets[end]
                }
                return candidate.hasPrefix(key)
            }) else { return nil }
            start = first
            if start > 0 && ["•","-","‣"].contains(snippets[start-1]) { start -= 1 }
        }
        var joined = ""
        for text in pieces.dropFirst(start) {
            if !joined.isEmpty && joined.last?.isWhitespace != true && text.first?.isWhitespace != true &&
                text.first.map({ !",.;:!?)]}".contains($0) }) == true { joined += "\n\n" }
            joined += text
            guard joined.utf8.count <= Guard.maxText else { return nil }
        }
        let result = joined.trimmingCharacters(in:.whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    private mutating func pair(_ rows: [N], after count: Int, prompt: String, route: String) -> DesktopReplySample {
        guard let last = rows.last, let n = number(last), n.index == n.total,
              n.total == count+1 || n.total == count+2 else { return DesktopReplySample(.noPrompt,route:route) }
        let hasAnswer = n.total == count+2
        guard let user = rows.dropLast(hasAnswer ? 1 : 0).last, traits(user) != nil,
              let u = number(user), u.total == n.total, u.index == count+1,
              matches(user,prompt) else { return DesktopReplySample(.noPrompt,route:route) }
        var result = DesktopReplySample(.noAnswer,user:user.identity,route:route)
        result.wholeUserBubble = true
        if stopped {
            result.status = .streaming
            result.stopControl = true
            return result
        }
        guard hasAnswer, let message = contents(last,speaker:"claude responded:") else { return result }
        (result.status,result.answer) = answerText(message)
        return result
    }

    // nil is reserved for a different Claude layout on the initial read.
    // Never fall back to unstructured text once a numbered pane was selected.
    mutating func read(page: N, before: ChatBaseline?, prompt: String?) -> DesktopReplySample? {
        guard let info = traits(page), info.role == "AXWebArea", let url = page.pageURL else {
            return before == nil ? nil : DesktopReplySample(.disconnected)
        }
        guard url.scheme == "https", ["claude.ai","www.claude.ai"].contains(url.host?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else {
            return before == nil ? nil : DesktopReplySample(.unsafePage)
        }
        let route = ChatBaseline.route(url)
        if let before, (before.route == nil || before.isClaudeRedraw), !CFEqual(before.page,page.identity) {
            return DesktopReplySample(.changed)
        }
        if let expected = before?.route, expected != route { return DesktopReplySample(.changed) }
        guard let roots = page.childrenInChat, roots.count <= 32 else { return DesktopReplySample(.noPage) }
        for root in roots { locate(root,depth:14) }
        if limited { return DesktopReplySample(.limit) }
        if ambiguous { return DesktopReplySample(.ambiguous) }
        guard page.pageURL == url else { return DesktopReplySample(.changed) }
        if before == nil, route == nil, ["/new","/new/","/"].contains(url.path), transcript == nil {
            return DesktopReplySample(.waiting,baseline:ChatBaseline(page:page.identity,route:nil,tail:[],claudeCount:0))
        }
        guard let pane = transcript else { return before == nil ? nil : DesktopReplySample(.noPane) }
        guard let rows = rows(pane), let last = rows.last, let n = number(last), n.index == n.total else {
            if before == nil, route == nil, url.path == "/new", !limited {
                return DesktopReplySample(.waiting,baseline:ChatBaseline(page:page.identity,route:nil,tail:[],claudeCount:0))
            }
            return DesktopReplySample(limited ? .limit : .noText)
        }
        let result: DesktopReplySample
        if let before {
            guard let count = before.claudeCount, let prompt, let route else { return DesktopReplySample(.noPrompt) }
            result = pair(rows,after:count,prompt:prompt,route:route)
        } else {
            guard let route else { return DesktopReplySample(.noPage) }
            result = DesktopReplySample(.waiting,baseline:ChatBaseline(page:page.identity,route:route,
                                        tail:[last.identity],claudeCount:n.total))
        }
        guard !limited, Date() < deadline else { return DesktopReplySample(.limit) }
        guard page.pageURL == url else { return DesktopReplySample(.changed) }
        return result
    }
}

enum ClaudeReadIssue: String, Error {
    case window = "Open a Claude chat and click its message box."
    case access = "Claude access unavailable. Check Accessibility."
    case page = "Couldn’t verify the open Claude conversation."
    case pane = "Waiting for the Claude message list."
    case rowsMissing = "Claude hasn’t exposed the numbered messages. Scroll to the latest reply."
    case prompt = "Claude’s prompt layout couldn’t be read."
    case speaker = "Claude’s reply label couldn’t be verified."
    case changed = "The conversation changed. Check the open chat and retry."
    case incomplete = "Some messages are missing. Load the older messages in Claude and retry."
    case streaming = "Waiting for Claude to finish."
    case shape = "Couldn’t separate the message body from Claude’s controls."
    case limit = "This chat exceeds the local reading limit."
    case sensitive = "A message failed the local content check. No batch was imported."
}

extension ClaudeConversation {
    var generating: Bool { stopped }

    // Never persist a streaming row directly. Its prompt, ordinal and route
    // must still agree when we see the normal completed pair twice.
    mutating func liveUpdate(page: N, route: String, after boundary: Int, count: Int) -> ClaudeExchange? {
        guard count.isMultiple(of:2), count > boundary, let transcript,
              let url = page.pageURL, ChatBaseline.route(url) == route else { return nil }
        budget = 3000
        deadline = Date().addingTimeInterval(1.4)
        guard let list = rows(transcript), list.count >= 2,
              let u = list.dropLast().last, let a = list.last,
              let q = number(u), let r = number(a), q.total == count, r.total == count,
              q.index == count-1, r.index == count, traits(u) != nil, traits(a) != nil,
              let prompt = userText(u) ?? flattened(u,speaker:"you said:"),
              let visible = flattened(a,speaker:"claude responded:",streaming:true),
              AssistantTimeline.allowed(prompt), AssistantTimeline.allowed(visible),
              !limited, !Task.isCancelled, page.pageURL == url else { return nil }
        return ClaudeExchange(index:q.index,prompt:prompt,answer:visible)
    }

    // Passing nil establishes the ordinal only. An automatic read can then
    // request rows above that boundary. Only explicit import starts at zero.
    mutating func transcript(page: N, route: String, after boundary: Int?) throws -> (Int,[ClaudeExchange]) {
        guard let url = page.pageURL, url.scheme == "https",
              ["claude.ai","www.claude.ai"].contains(url.host?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              ChatBaseline.route(url) == route, let t = traits(page), t.role == "AXWebArea",
              let roots = page.childrenInChat, roots.count <= 32 else { throw ClaudeReadIssue.page }
        budget = boundary == nil ? 512 : 20000
        deadline = Date().addingTimeInterval(boundary == nil ? 1 : 8)
        for root in roots { locate(root,depth:14) }
        guard !limited else { throw ClaudeReadIssue.limit }
        guard !ambiguous, let transcript else { throw ClaudeReadIssue.pane }
        guard let list = rows(transcript), let last = list.last, let n = number(last) else { throw ClaudeReadIssue.rowsMissing }
        observedFirstTurn = n.index == 1 && n.total <= 2
        if n.index < n.total && n.index % 2 == 1 && n.index + 1 == n.total { stopped = true }
        guard n.index == n.total else { throw ClaudeReadIssue.rowsMissing }
        guard page.pageURL == url else { throw ClaudeReadIssue.changed }
        let count = n.total
        guard let boundary else { return (count,[]) }
        guard !stopped, count % 2 == 0 else { throw ClaudeReadIssue.streaming }
        guard boundary <= count, boundary >= 0, boundary % 2 == 0 else { throw ClaudeReadIssue.changed }
        guard count - boundary <= 1000 else { throw ClaudeReadIssue.limit }
        let visible = Array(list.reversed().lazy.filter { node in
            let name = node.chatLabel().trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
            return name.hasPrefix("message ")
        }.prefix(count-boundary).reversed())
        guard visible.count == count-boundary else { throw ClaudeReadIssue.incomplete }
        var exchanges = [ClaudeExchange]()
        var bytes = 0
        for offset in stride(from:0,to:visible.count,by:2) {
            guard !Task.isCancelled, page.pageURL == url else { throw ClaudeReadIssue.changed }
            let u = visible[offset], a = visible[offset+1]
            guard traits(u) != nil, traits(a) != nil,
                  let q = number(u), let r = number(a),
                  q.total == count, r.total == count,
                  q.index == boundary + offset + 1, r.index == q.index + 1 else { throw ClaudeReadIssue.incomplete }
            guard let prompt = userText(u) ?? flattened(u,speaker:"you said:") else {
                throw limited ? ClaudeReadIssue.limit : ClaudeReadIssue.prompt
            }
            let message = contents(a,speaker:"claude responded:")
            let (status,value) = message.map { answerText($0) } ?? (.ambiguous,nil)
            guard let answer = value ?? flattened(a,speaker:"claude responded:") else {
                if message == nil { throw limited ? ClaudeReadIssue.limit : ClaudeReadIssue.speaker }
                if status == .noFinish && r.index == count { throw ClaudeReadIssue.streaming }
                throw limited ? ClaudeReadIssue.limit : ClaudeReadIssue.shape
            }
            guard prompt.utf8.count <= Guard.maxText, answer.utf8.count <= Guard.maxText else { throw ClaudeReadIssue.limit }
            guard !Guard.suspect(prompt), !Guard.suspect(answer) else { throw ClaudeReadIssue.sensitive }
            bytes += prompt.utf8.count + answer.utf8.count
            guard bytes <= 12 * 1024 * 1024 else { throw ClaudeReadIssue.limit }
            exchanges.append(ClaudeExchange(index:q.index,prompt:prompt,answer:answer))
        }
        guard !limited, Date() < deadline else { throw ClaudeReadIssue.limit }
        guard page.pageURL == url else { throw ClaudeReadIssue.changed }
        return (count,exchanges)
    }
}

import ApplicationServices
import Foundation

// Claude desktop exposes an ordered "Chat messages" region in the web area.
// The short accessibility heading and loose activity line are not the body.
// Read only the new numbered pair, even when older rows have been remounted.
struct ClaudeConversation<N: ChatHierarchy> where N.Child == N {
    private let deadline = Date().addingTimeInterval(0.85)
    private var budget = 440
    private var limited = false
    private var stopped = false
    private var transcript: N?
    private var ambiguous = false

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
        let parts = label(node).split(separator:" ")
        guard parts.count == 4, parts[0] == "message", parts[2] == "of",
              let i = Int(parts[1]), let count = Int(parts[3]), i > 0, i <= count, count < 1_000_000 else { return nil }
        return (i,count)
    }
    private mutating func rows(_ pane: N, depth: Int = 0) -> [N]? {
        guard depth < 5, let children = pane.childrenInChat, children.count <= 5000 else { return nil }
        for child in children.reversed().prefix(6) {
            guard let t = traits(child), ["AXGroup","AXGenericElement","AXSection","AXList","AXListItem","AXArticle"].contains(t.role) else { continue }
            if number(child) != nil { return children }
            if let result = rows(child,depth:depth+1) { return result }
        }
        return nil
    }
    private func leaf(_ node: N) -> String {
        if let s = node.chatValue(), !s.isEmpty { return s }
        return node.chatLabel()
    }
    // Use only the speaker prefix of the heading. The rest may be
    // abbreviated or punctuated differently from the actual answer.
    private mutating func contents(_ row: N, speaker: String) -> [N]? {
        var current = row
        for _ in 0..<5 {
            guard let children = current.childrenInChat, let first = children.first,
                  children.count <= 64, let info = traits(first) else { return nil }
            if info.role == "AXHeading" {
                var name = leaf(first)
                if !name.lowercased().hasPrefix(speaker), let child = first.childrenInChat?.first,
                   let t = traits(child), t.role == "AXStaticText" { name = leaf(child) }
                guard name.lowercased().hasPrefix(speaker) else { return nil }
                return Array(children.dropFirst())
            }
            guard children.count == 1, ["AXGroup","AXGenericElement","AXSection"].contains(info.role) else { return nil }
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
    private mutating func matches(_ row: N, _ prompt: String) -> Bool {
        guard var nodes = contents(row,speaker:"you said:"), !nodes.isEmpty else { return false }
        if nodes.count == 1, let group = nodes.first, let t = traits(group),
           ["AXGroup","AXGenericElement"].contains(t.role), let children = group.childrenInChat { nodes = children }
        if let bar = nodes.last, actions(bar) != nil { nodes.removeLast() }
        guard let text = body(nodes), !text.isEmpty else { return false }
        return text.split(whereSeparator:\.isWhitespace) == prompt.split(whereSeparator:\.isWhitespace)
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
        guard hasAnswer, let nodes = contents(last,speaker:"claude responded:") else { return result }
        result.status = .noFinish
        guard let bar = nodes.last, let controls = actions(bar), controls.contains("copy"),
              !controls.isDisjoint(with:["good response","bad response","read aloud","retry"]),
              !controls.contains("edit") else { return result }
        // Activity summaries are direct text siblings above the rendered
        // answer. The message's action toolbar follows the body container.
        var content = nodes.dropLast()
        while let first = content.first, let t = traits(first), ["AXStaticText","AXText"].contains(t.role) {
            content = content.dropFirst()
        }
        guard !content.isEmpty, content.allSatisfy({ node in
            guard let info = traits(node) else { return false }
            return ["AXGroup","AXGenericElement","AXSection","AXParagraph"].contains(info.role)
        }), let value = body(Array(content))?.trimmingCharacters(in:.whitespacesAndNewlines),
              !value.isEmpty else { result.status = .ambiguous; return result }
        result.status = .checking
        result.answer = value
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
        if let before, before.route == nil, !CFEqual(before.page,page.identity) {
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

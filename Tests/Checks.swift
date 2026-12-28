import Foundation
import AppKit
import CoreText
import SwiftUI
import Vision

private var count = 0
private var failures = 0
private func check(_ value: @autoclosure () throws -> Bool, _ title: String, line: Int = #line) rethrows {
    count += 1
    if try !value() { failures += 1; print("FAIL [\(line)] \(title)") }
}
private func step(_ name: String) { print(" • \(name)"); fflush(stdout) }
private func snap(_ s: String, _ pos: Int? = nil, _ length: Int = 0) -> Snapshot {
    Snapshot(value: s, selection: NSRange(location: pos ?? s.utf16.count, length: length))
}
private func append(_ data: Data, to url: URL) throws {
    if !FileManager.default.fileExists(atPath: url.path) { try data.write(to: url); return }
    let f = try FileHandle(forWritingTo: url)
    defer { try? f.close() }
    _ = try f.seekToEnd()
    try f.write(contentsOf: data)
}
private func prompt(_ text: String, _ tool: Tool, _ date: Date = Date()) throws -> Data {
    let item: [String:Any] = tool == .codex ?
        ["session_id":"never-export", "ts":Int(date.timeIntervalSince1970), "text":text] :
        ["display":text, "timestamp":Int(date.timeIntervalSince1970 * 1000), "project":"/private/project", "pastedContents":["1":["content":"unrelated payload"]]]
    var d = try JSONSerialization.data(withJSONObject: item)
    d.append(10)
    return d
}
let target = DocumentTarget(pid: 101, windowID: 21, frame: CGRect(x: 0,y: 0,width: 800,height: 500),
                            area: CGRect(x: 0,y: 60,width: 800,height: 440), context: "private-doc-url")
private func pages(_ s: [String]) -> Page {
    Page(lines: s.enumerated().map { Line(text: $0.element, x: 0.14, y: 0.15 + 0.07 * Double($0.offset)) })
}
private func fields() {
    step("Field baselines, edited spans, Unicode, replacements, repeated text and boundaries")
    var f = FieldDraft(snap("background text"), source: "Test")
    check(f.entry == nil, "opening a field saves nothing")
    check(f.observe(snap("background text my sentence"), recentActivity: true) == .changed, "append")
    check(f.fragments == [" my sentence"], "exclude background")
    let sameID = f.entry?.id
    _ = f.observe(snap("background text my sentence", 2), recentActivity: false)
    _ = f.observe(snap("baXYZckground text my sentence", 5), recentActivity: true)
    check(f.fragments == ["XYZ", " my sentence"], "preserve non-overlapping edits separately")
    check(f.entry?.id == sameID, "single draft ID")
    _ = f.observe(snap("baXYZckground text my sentence", 2, 3), recentActivity: false)
    _ = f.observe(snap("ba⚡️ckground text my sentence", 4), recentActivity: true)
    check(f.fragments == ["⚡️", " my sentence"], "Unicode replacement")
    let unrelated = f.observe(snap("new foreign paragraph"), recentActivity: false)
    check(unrelated == .rejected, "non-user change rejected")
    check(f.observe(snap(""), recentActivity: true) == .boundary, "send or clear ends the draft")
    var repeatText = FieldDraft(snap("aaaa",1), source: "Notes")
    _ = repeatText.observe(snap("aaaaa",2), recentActivity: true)
    check(repeatText.spans == [NSRange(location: 1,length: 1)], "identical characters anchored at caret")
    _ = repeatText.observe(snap("aaaa",1), recentActivity: true)
    check(repeatText.fragments == [], "backspace removes only inserted character")
    var d = FieldDraft(snap(""), source: "Test")
    _ = d.observe(snap("this is a tesr"), recentActivity: true)
    _ = d.observe(snap("this is a tes"), recentActivity: true)
    _ = d.observe(snap("this is a test"), recentActivity: true)
    check(d.fragments == ["this is a test"], "correction")
    check(d.observe(snap("Someone else wrote a test"), recentActivity: true) == .rejected, "ambiguous change")
    var e = FieldDraft(snap("abc", 0, 3), source:"Test")
    _ = e.observe(snap("first emoji 🐟"), recentActivity:true)
    _ = e.observe(snap("first emoji "), recentActivity:true)
    check(e.fragments == ["first emoji "], "surrogate pair removed")
    check(!snap("x", 7).valid && !snap("a", -1).valid, "ill-formed selections")
    var secret = FieldDraft(snap(""), source: "Test")
    _ = secret.observe(snap("api_key=do-not-save"), recentActivity:true)
    check(secret.blocked && secret.entry == nil, "obvious secrets")
    check(Guard.sensitive("AXSecureTextField") && Guard.sensitive("Verification code") && Guard.sensitive("Password"), "field label filter")
    check(Guard.suspect("sk-proj-examplesynthetic0011") && Guard.suspect("my_password=hi") && Guard.suspect("password=hi"), "credential patterns")
    check(Guard.suspect("123456") && Guard.suspect("4111 1111 1111 1111"), "PIN / card")
}
private func policies() {
    step("Scope checks for native apps and exact browser origins")
    var p = Policy()
    func source(_ s: String) -> String? { p.webSource(URL(string:s)!) }
    check(source("https://docs.google.com/document/d/test/edit?tab=t.0") == "Google Docs", "document")
    check(source("https://docs.google.com/document/u/3/d/demo-1/edit") == "Google Docs", "multi-account document")
    check(source("https://docs.google.com/document/d/demo/view") == nil && source("https://docs.google.com/forms/") == nil, "non-editing Google pages")
    check(source("https://docs.google.com.example.com/document/d/test/edit") == nil, "lookalike")
    check(source("https://app.slack.com/client/T1/C2") == "Slack", "Slack")
    check(source("https://app.slack.com/signin") == nil && source("http://app.slack.com/client/X") == nil, "login / http")
    check(source("https://editor.example.org/edit") == nil, "not opted in")
    p.domains = ["editor.example.org"]
    check(source("https://editor.example.org/edit") != nil && source("https://editor.example.org/billing") == nil && source("https://foo.editor.example.org") == nil,"approved site only")
    check(!Guard.allowedApp("com.apple.Terminal") && !Guard.allowedApp("com.1password.mac") && !Guard.allowedApp("com.apple.Safari"), "excluded apps")
    check(!Policy.allowedSite("*.example.org") && !Policy.allowedSite("accounts.google.com"),"no wildcard/login")
    let o = Options(["--record","--prompts-only"])
    check(o.record && !o.policy.needsAccess && o.policy.canStart,"no permission path")
    check(Options(["--bad"]).error != nil, "invalid command")
    check(Options(["--site","editor.example.org"]).policy.domains.contains("editor.example.org"),"specific domain")
}

private func logs(_ root: URL) throws {
    step("Only new user prompts, split writes, history replacement, symlinks and omitted metadata")
    let url = root.appendingPathComponent("cli.jsonl")
    try prompt("old prompt", .codex).write(to: url)
    var t = HistoryTail(.codex, at: url)
    check(t.poll().isEmpty, "no backfill")
    let line = try prompt("hello CLI", .codex)
    try append(line.prefix(8),to:url)
    check(t.poll().isEmpty, "incomplete")
    try append(line.dropFirst(8),to:url)
    let result = t.poll()
    check(result.map(\.text) == ["hello CLI"] && t.poll().isEmpty,"exactly once")
    try append(Data("bad\n{\"role\":\"assistant\",\"text\":\"not mine\",\"ts\":\(Int(Date().timeIntervalSince1970))}\n".utf8),to:url)
    try append(prompt("!echo test",.codex),to:url)
    try append(prompt("old date",.codex, Date().addingTimeInterval(-90)),to:url)
    try append(prompt("sk-proj-fake00testingabcdef",.codex),to:url)
    check(t.poll().isEmpty, "skip tool content, commands, stale data, secrets and malformed input")
    try prompt("replaced",.codex).write(to:url, options:.atomic)
    check(t.poll().isEmpty,"rotation not replayed")
    try append(prompt("new again", .codex),to:url)
    check(t.poll().map(\.text) == ["new again"],"after replacement")
    let absent = root.appendingPathComponent("claude_history.jsonl")
    var c = HistoryTail(.claude, at: absent, now:Date().addingTimeInterval(-0.2))
    check(!c.available && c.poll().isEmpty, "history missing at start")
    try append(prompt("new claude",.claude),to:absent)
    check(c.poll().map(\.text) == ["new claude"], "new file")
    let symlink = root.appendingPathComponent("link.jsonl")
    try FileManager.default.createSymbolicLink(at:symlink,withDestinationURL:absent)
    var link = HistoryTail(.claude,at:symlink)
    check(link.poll().isEmpty && link.warning,"ignore symlink")
}

private func docs() throws {
    step("Google Docs visual estimates, existing text, scrolling and concurrent edits")
    let base = pages(["Original", "Study"])
    let edit = pages(["Original", "Study plan"])
    check(base.insertion(to:edit) == " plan", "visible insertion")
    check(base.insertion(to:base) == nil, "no change")
    check(edit.insertion(to:base) == nil, "no previous text on deletion")
    check(base.insertion(to:pages(["Unrelated new page", "Another line"])) == nil, "unrelated content")
    var doc = DocumentDraft(target)
    let now = Date()
    _ = doc.accept(page:base,at:now, activity:3,scroll:99)
    _ = doc.accept(page:edit,at:now.addingTimeInterval(1),activity:4,scroll:99)
    check(doc.finish() == nil, "unaccompanied change")
    _ = doc.accept(page:pages(["Original","Study plan test"]),at:now.addingTimeInterval(2),activity:0.1,scroll:0.2)
    check(doc.finish() == nil,"scroll rebaseline")
    _ = doc.accept(page:pages(["Original","Study plan test continued"]),at:now.addingTimeInterval(3),activity:0.1,scroll:99)
    let last = doc.accept(page:pages(["Original","Study plan test continued by another"]),at:now.addingTimeInterval(5),activity:2.2,scroll:99)
    check(last?.text == " continued" && doc.finish() == nil,"do not append later changes")

}

@MainActor private func workflow(_ root: URL) throws {
    step("Start → edit → send → pause → resume → resize → review → export → remove")
    let cli = root.appendingPathComponent(".codex.jsonl")
    let cc = root.appendingPathComponent(".claude.jsonl")
    let r = Recorder(options: Options(["--record"]),base:root,simulated:true)
    try append(prompt("earlier",.codex),to:cli)
    let key = FieldID(pid: 44,field: AXUIElementCreateApplication(44),context:"ignored URL")
    let deliver: (String) -> Void = { text in r.observe(.field(key, "Slack", snap(text), true)) }
    r.includeEstimates = false
    r.appear()
    check(r.live && r.entries.isEmpty, "command autostarts")
    deliver("previous")
    deliver("previous first draft")
    deliver("")
    check(r.entries.map(\.text) == [" first draft"],"sent message saved once")
    try append(prompt("one prompt",.codex),to:cli)
    try append(prompt("Claude instruction",.claude,Date().addingTimeInterval(0.01)),to:cc)
    r.pause()
    check(r.entries.count == 3 && r.mode == .paused,"pause drains new prompts")
    try append(prompt("hidden during pause",.codex),to:cli)
    deliver("not recorded")
    r.start()
    deliver("began while paused")
    deliver("began while paused plus two")
    r.observe(.document(target))
    let stamp = Date()
    r.accept(pages(["Visible sentence"]),at:stamp,activity:9,scroll:99)
    r.accept(pages(["Visible sentence now"]),at:stamp.addingTimeInterval(0.6),activity:0.1,scroll:99)
    let half = DocumentTarget(pid:target.pid,windowID:target.windowID,frame:CGRect(x:0,y:0,width:400,height:500),area:target.area,context:target.context)
    r.observe(.document(half))
    r.accept(pages(["Wrap to a different line"]),at:stamp.addingTimeInterval(1),activity:0.1,scroll:99)
    r.stop()
    check(r.entries.count == 5 && r.included.count == 4 && r.entries.first?.text == " now", "resize resets; estimates excluded")
    check(r.entries.map(\.text).contains(" plus two"), "new baseline on resume")
    let v = try ProjectStore(root:root).vault(for:r.project!)
    let export = root.appendingPathComponent("result.jsonl")
    try v.export(r.included,to:export)
    let s = try String(contentsOf:export,encoding:.utf8)
    check(s.split(separator:"\n").count == 4,"four JSONL entries")
    let forbidden = ["earlier","previous","while paused","not recorded","hidden during pause","never-export","project","unrelated payload","Visible sentence","private-doc-url","ignored URL","Wrap to","docs_visual_change"]
    check(!forbidden.contains(where:s.contains),"no unrelated context, paths or excluded text")
    let fm = FileManager.default
    let file = try fm.contentsOfDirectory(at:v.directory,includingPropertiesForKeys:nil).first!
    for (url,mode) in [(export,0o600),(file,0o600),(v.directory,0o700)] {
        let attributes = try fm.attributesOfItem(atPath:url.path)
        check(attributes[.posixPermissions] as? Int == mode, "permissions on \(url.lastPathComponent)")
    }
    let restored = try v.all()
    check(restored.count == 5, "roundtrip storage")
    r.remove(restored[0].id)
    try check(v.all().count == 4, "delete")
    r.reviewing = true
    try render(r,"review")
}

@MainActor private func render(_ r: Recorder, _ name: String) throws {
    guard CommandLine.arguments.contains("--render") else { return }
    _ = NSApplication.shared
    let host = NSHostingView(rootView: Dashboard(r:r,navigate:{}).frame(width:600,height:625).background(Color(nsColor:.windowBackgroundColor)))
    host.frame = NSRect(x:0,y:0,width:600,height:625)
    host.layoutSubtreeIfNeeded()
    if let bitmap = host.bitmapImageRepForCachingDisplay(in:host.bounds) {
        host.cacheDisplay(in:host.bounds,to:bitmap)
        try bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:"build/preview-\(name).png"))
    }
}

@MainActor private func projectCycle(_ root: URL) throws {
    step("One-time configuration, automatic sleep recovery and login relaunch")
    let base = root.appendingPathComponent("persistent")
    let cli = base.appendingPathComponent(".codex.jsonl")
    let first = Recorder(options:Options(["--show"]),base:base,simulated:true)
    first.appear()
    check(first.configuring && first.project == nil && !first.live && !first.login.activeInTests, "installation waits for a choice")
    check(!first.access && !first.screens, "no required grants")
    try render(first,"setup")
    first.policy.apps.removeValue(forKey:"com.apple.Notes")
    first.policy.domains = ["editor.example.org"]
    first.openAtLogin = true
    first.start()
    let id = first.project?.id
    check(first.live && id != nil && first.login.activeInTests, "user-enabled login option")
    try append(prompt("morning",.codex),to:cli)
    first.interruption(.sleep,began:true)
    first.interruption(.switched,began:true)
    check(!first.live && first.entries.count == 1,"flush on sleep")
    try append(prompt("during sleep",.codex),to:cli)
    first.interruption(.sleep,began:false)
    check(!first.live,"waiting for active session")
    first.interruption(.switched,began:false)
    check(first.live, "auto resume once")
    try append(prompt("afternoon",.codex),to:cli)
    first.pollHistories()
    check(first.entries.count == 2, "does not backfill sleep")
    first.setIncluded(first.entries[0].id, false)
    first.closeForExit()
    try append(prompt("written while closed",.codex),to:cli)
    let second = Recorder(options: Options(),base:base,simulated:true)
    second.appear()
    check(second.live && second.consumeQuietLaunch() && !second.consumeQuietLaunch(),"relaunch to menu bar once")
    check(second.project?.id == id && second.policy == first.policy && !second.configuring,"same project and sources")
    check(second.included.map(\.text) == ["morning"],"exclusion survives relaunch")
    second.pause()
    second.interruption(.sleep,began:true)
    second.interruption(.sleep,began:false)
    check(!second.live && second.mode == .paused,"manual pause beats wake")
    second.closeForExit()
    let third = Recorder(options:Options(),base:base,simulated:true)
    third.appear()
    check(third.mode == .paused && !third.live, "pause survives restart")
    third.start()
    third.configure()
    third.policy.docs = false
    third.cancelSetup()
    check(third.live && third.policy.docs, "cancel settings preserves original project")
    try render(third,"active")
    step("Export cancellation, write failure, flush unsaved draft and prompt, end project")
    check(!third.finishExport(to:nil) && third.live, "cancel export keeps recording")
    check(!third.finishExport(to:base.appendingPathComponent("Current.json")) && third.live,"protect project metadata")
    check(!third.finishExport(to:root.appendingPathComponent("missing/entries.jsonl")) && third.live,"failed export stays live")
    let key = FieldID(pid: 101,field:AXUIElementCreateApplication(101),context:"private field")
    third.observe(.field(key,"Slack",snap("Old "),false))
    third.observe(.field(key,"Slack",snap("Old final draft"),true))
    try append(prompt("last prompt",.codex),to:cli)
    let output = root.appendingPathComponent("complete.jsonl")
    check(third.finishExport(to:output) && !third.live && third.mode == .finished,"one action exports and stops")
    check(third.project?.completed != nil && !third.openAtLogin && !third.login.activeInTests,"login removed")
    let data = try String(contentsOf:output,encoding:.utf8)
    check(data.contains("final draft") && data.contains("last prompt") && data.contains("morning") && data.split(separator:"\n").count == 3,"last prompt and uncommitted draft included exactly once")
    check(!data.contains("Old ") && !data.contains("afternoon") && !data.contains("during sleep") && !data.contains("while closed"),"no previous or excluded content")
    try render(third,"done")
    try append(prompt("post export",.codex),to:cli)
    third.pollHistories()
    let fourth = Recorder(options:Options(),base:base,simulated:true)
    fourth.appear()
    check(fourth.mode == .finished && !fourth.live && fourth.entries.count == 4,"finished stays closed")
    fourth.configure()
    fourth.start()
    check(fourth.project?.id != id && fourth.entries.isEmpty && fourth.excluded.isEmpty && fourth.policy == first.policy,"fresh project without old entries")
    fourth.observe(.document(target))
    let stamp = Date()
    fourth.accept(pages(["Study"]),at:stamp,activity:5,scroll:99)
    fourth.accept(pages(["Study completed"]),at:stamp.addingTimeInterval(0.6),activity:0.1,scroll:99)
    let docsURL = root.appendingPathComponent("estimates.jsonl")
    check(fourth.finishExport(to:docsURL), "flush pending Docs without review")
    let docs = try String(contentsOf:docsURL,encoding:.utf8)
    check(docs.contains("completed") && docs.contains("docs_visual_change") && !docs.contains("post export") && !docs.contains("morning"),"Docs estimate labeled, projects isolated")
    step("Permission-free CLI mode and readback of the earlier data layout")
    let skip = Recorder(options: Options(["--show"]),base:root.appendingPathComponent("skip-ui"),simulated:true)
    skip.appear()
    skip.confirmSetup()
    check(skip.live && !skip.policy.needsAccess && skip.project?.policy.needsAccess == false, "skip permission button freezes CLI-only scope")
    skip.pause(); skip.start()
    check(!skip.policy.needsAccess && !skip.configuring, "CLI-only remains limited after resume")
    let path = root.appendingPathComponent("permission-free")
    let cliOnly = Recorder(options:Options(["--show","--prompts-only"]),base:path,simulated:true)
    cliOnly.appear()
    check(cliOnly.live && !cliOnly.openAtLogin && !cliOnly.policy.needsAccess && !cliOnly.access && !cliOnly.screens,"permission-free launch")
    try append(prompt("isolated prompt",.claude),to:path.appendingPathComponent(".claude.jsonl"))
    check(cliOnly.finishExport(to:root.appendingPathComponent("isolated.jsonl")) && cliOnly.entries.count == 1,"permission-free full cycle")
    let afterExport = Recorder(options:Options(["--prompts-only"]),base:base,simulated:true)
    afterExport.appear()
    check(afterExport.mode == .finished && !afterExport.policy.needsAccess && afterExport.configuring,"launch flags apply to the next project without restarting the last")
    let legacy = root.appendingPathComponent("legacy")
    let old = try Vault(base:legacy)
    try old.put(fourth.entries[0])
    let migrated = Recorder(options:Options(["--record"]),base:legacy,simulated:true)
    migrated.appear()
    check(migrated.entries.count == 1 && !migrated.live && migrated.included.isEmpty,"legacy estimates and stopped state remain private")
    let damaged = root.appendingPathComponent("damaged")
    try Vault.makePrivate(damaged)
    try Data("invalid".utf8).write(to:damaged.appendingPathComponent("Current.json"))
    let failed = Recorder(options:Options(["--record"]),base:damaged,simulated:true)
    failed.appear()
    check(!failed.live && !failed.mayStart && failed.error != nil,"invalid project cannot silently start another")
}

private func row(_ object: [String:Any]) throws -> Data {
    var value = try JSONSerialization.data(withJSONObject:object)
    value.append(10)
    return value
}
private func event(_ message: String, at time: Date = Date().addingTimeInterval(0.1), type: String = "user_message") throws -> Data {
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
    return try row(["timestamp":iso.string(from:time),"type":"event_msg","payload":["type":type,"message":message]])
}

@MainActor private func fixSources(_ root: URL) throws {
    step("Saved 0.2 settings, upgrade, grant sequence, desktop chat and document capture")
    let base = root.appendingPathComponent("repair")
    let store = try ProjectStore(root:base)
    let v2 = """
    {"vision":false,"domains":[],"slackWeb":false,"docs":true,"tools":["Claude Code","Codex CLI"],"apps":{"com.tinyspeck.slackmacgap":"Slack"}}
    """
    var older = Project(policy:try JSONDecoder().decode(Policy.self,from:Data(v2.utf8)))
    older.mode = .paused
    older.includeEstimates = true
    try store.write(older)
    let vault = try store.vault(for:older)
    let oldEntry = Entry(id:UUID(),source:"Slack",method:.field,startedAt:Date(),updatedAt:Date(),fragments:["previously saved"])
    try vault.put(oldEntry)
    let upgrade = Options(["--installed","--docs-and-codex"])
    let r = Recorder(options:upgrade,base:base,simulated:true)
    r.appear()
    check(r.mode == .paused && r.configuring && r.repairSetup && !r.live,"no automatic capture on upgrade")
    check(r.policy.vision && r.policy.docs && r.policy.chats && r.policy.useEvents,"desired sources staged")
    check(!r.policy.slackWeb && r.policy.apps.keys.count == 2 && r.policy.apps[Policy.slackID] != nil && r.policy.tools == older.policy.tools, "no unrelated sources changed")
    try check(store.load()?.policy == older.policy,"changes await confirmation")
    try render(r,"repair")
    r.confirmSetup()
    check(!r.live && r.setupMissing && r.entries.map(\.id) == [oldEntry.id],"missing grant does not discard selections")
    r.simulateAccess(true,screen:false)
    check(!r.mayStart && r.grantHint?.contains("Screen Recording") == true,"require effective Docs capture during repair")
    r.simulateAccess(true,screen:true)
    check(r.mayStart,"ready after both grants")
    var plan = PermissionPlan()
    check(plan.next(policy:r.policy,access:false,screens:false,setup:true) == .accessibility,"first prompt")
    plan.requested.insert(.accessibility)
    check(plan.next(policy:r.policy,access:false,screens:false,setup:true) == nil,"no repeated permission loop")
    check(plan.next(policy:r.policy,access:true,screens:false,setup:true) == .screen,"screen after grant")
    plan.requested.insert(.screen)
    check(plan.next(policy:r.policy,access:true,screens:false,setup:true) == nil,"denial is respected")
    check(PermissionPlan().next(policy:r.policy,access:true,screens:true,setup:true) == nil,"all allowed")
    check(PermissionPlan().next(policy:r.policy,access:false,screens:false,setup:false) == nil,"no prompt while recording")
    check(PermissionPlan().next(policy:Options(["--prompts-only"]).policy,access:false,screens:false,setup:true) == nil,"CLI-only bypasses permission requests")
    check(PermissionPlan().next(policy:Options(["--no-vision"]).policy,access:true,screens:false,setup:true) == nil,"screen request only if needed")
    check(Options(["--docs-and-codex","--prompts-only"]).error != nil,"reject contradictory options")

    let sessions = base.appendingPathComponent("sessions/2026/12/27")
    try Vault.makePrivate(sessions)
    let file = sessions.appendingPathComponent("rollout-codex.jsonl")
    let meta = try row(["type":"session_meta","payload":["source":"vscode","originator":"codex_desktop","base_instructions":"private instructions"]])
    try append(meta,to:file)
    try append(event("old user prompt"),to:file)
    r.confirmSetup()
    check(r.live && r.project?.id == older.id && r.entries.count == 1,"same project, earlier session skipped")
    try check(store.load()?.policy == r.policy,"recording choice saved")
    try render(r,"connected")
    let key = FieldID(pid:42,field:AXUIElementCreateApplication(42),context:"testing")
    let test = "testing if diffdata is picking things up.\n\ntesting testing!"
    for fragment in ["", "tes","testing if","testing if diffdata", test] {
        r.observe(.field(key,Policy.chatName,snap(fragment,0),true))
    }
    r.observe(.field(key,Policy.chatName,snap(""),true))
    check(r.entries.filter { $0.text == test }.count == 1,"stale rich editor caret stores the full prompt once")
    let draftID = r.entries.first!.id
    r.setIncluded(draftID,false)
    try append(event(test),to:file)
    try append(event("model output",type:"agent_message"),to:file)
    try append(event("<environment_context>private file"),to:file)
    try append(row(["type":"response_item","payload":["role":"user","text":"injected context"]]),to:file)
    r.pollHistories(drain:true)
    check(r.entries.count == 2,"deduplicate field and event, skip model/context")
    check(r.entries.first?.method == .codex && r.entries.first?.id == draftID &&
          r.excluded.contains(draftID) && r.reviewRecords.first?.kind == .prompt,"confirmation preserves original identity and exclusion")
    r.setIncluded(draftID,true)
    try append(event(test),to:file)
    r.pollHistories(drain:true)
    check(r.entries.filter { $0.text == test }.count == 2,"preserve intentional repeated chat")
    let split = try event("from a local session")
    try append(split.prefix(18),to:file)
    r.pollHistories(drain:true)
    check(r.entries.count == 3,"wait for complete JSONL")
    try append(split.dropFirst(18),to:file)
    r.pollHistories(drain:true)
    check(r.entries.first?.text == "from a local session" && r.entries.first?.method == .codex,"read newly completed user event")
    let child = sessions.appendingPathComponent("rollout-child.jsonl")
    try append(row(["type":"session_meta","payload":["source":["subagent":"review"]]]),to:child)
    try append(event("subagent secret context"),to:child)
    let other = sessions.appendingPathComponent("rollout-other.jsonl")
    try append(meta,to:other)
    try append(event("stale event",at:Date().addingTimeInterval(-60)),to:other)
    try append(event("new window"),to:other)
    r.pollHistories(drain:true)
    check(r.entries.count == 5 && r.entries.first?.text == "new window","handle new session files, reject stale and subagent content")
    r.pause()
    try append(event("during pause"),to:file)
    r.start()
    try append(event("resumed"),to:file)
    r.pollHistories(drain:true)
    check(r.entries.count == 6 && r.entries.first?.text == "resumed","no paused history replay")
    let page = URL(string:"https://docs.google.com/document/u/0/d/mock/edit?tab=t.0")!
    let foreign = URL(string:"https://example.org/")!
    let otherDoc = URL(string:"https://docs.google.com/document/d/other/edit")!
    check(r.policy.resolvePage(webURLs:[],windowURL:page,focusRole:"AXGroup",hasWebArea:false) == page,"Safari window fallback")
    check(r.policy.resolvePage(webURLs:[page],windowURL:nil,focusRole:"AXWebArea",hasWebArea:true) == page,"web area")
    check(r.policy.resolvePage(webURLs:[page],windowURL:otherDoc,focusRole:"AXGroup",hasWebArea:true) == nil,"stale document tab")
    check(r.policy.resolvePage(webURLs:[foreign,page],windowURL:page,focusRole:"AXTextArea",hasWebArea:true) == nil,"foreign frame rejected")
    check(r.policy.resolvePage(webURLs:[],windowURL:page,focusRole:"AXTextField",hasWebArea:false) == nil,"no browser address field")
    check(FieldReader.visibleArea(window:target.frame,web:.zero)?.minY == 96,"zero sized editor iframe")
    check(FieldReader.sameWindow(target.frame,target.frame.offsetBy(dx:3,dy:2)) && !FieldReader.sameWindow(target.frame,target.frame.offsetBy(dx:100,dy:20)),"match window geometry")
    let first = pages(["Study notes","This is a paragraph"])
    let second = pages(["Study notes","This is a","paragraph extended"])
    check(first.insertion(to:second) == " extended","wrapping during typing")
    r.observe(.document(target))
    let now = Date()
    r.accept(first,at:now,activity:6,scroll:60)
    r.accept(second,at:now.addingTimeInterval(0.7),activity:0.15,scroll:60)
    let out = root.appendingPathComponent("both.jsonl")
    check(r.finishExport(to:out),"export desktop and Docs")
    let written = try String(contentsOf:out,encoding:.utf8)
    check(written.contains("docs_visual_change") && written.contains("codex_user_prompt") && written.contains("testing testing!") && written.contains("previously saved"),"end-to-end records")
    check(!["model output","stale event","during pause","old user prompt","subagent secret","base_instructions","Study notes","private file"].contains(where:written.contains),"export contains none of the context")
    var draft = FieldDraft(snap(""),source:"Slack")
    for part in ["one","one two","one two three"] { _ = draft.observe(snap(part,0),recentActivity:true) }
    check(draft.entry?.text == "one two three","Slack with unsynchronized caret")
    var lagging = FieldDraft(snap("preexisting",10),source:Policy.chatName)
    _ = lagging.observe(snap("preexisting new",14),recentActivity:true)
    _ = lagging.observe(snap("preexisting new text",19),recentActivity:true)
    check(lagging.entry?.text == " new text","consecutive lagging carets retain only inserted text")
    check(lagging.observe(snap("preexisting new text other",25),recentActivity:false) == .rejected, "ignore idle appends")
    let initial = Recorder(options:Options(["--installed"]),base:root.appendingPathComponent("clean-install"),simulated:true)
    initial.appear()
    initial.simulateAccess(true, screen:false)
    initial.confirmSetup()
    check(!initial.live && initial.setupMissing && initial.grantHint?.contains("Screen Recording") == true, "no silent start with Docs selected but missing permission")
    initial.policy.vision = false
    check(initial.mayStart, "explicitly disabling OCR does not require Screen Recording")
    initial.confirmSetup()
    initial.pause()
    initial.configure()
    initial.simulateAccess(false,screen:false)
    initial.confirmSetup()
    check(!initial.mayStart && initial.activeProject && !initial.live && initial.policy.chats && initial.policy.docs,
          "reconfiguration cannot drop an active project’s app sources")
}

@MainActor private func permissions(_ root: URL) throws {
    step("Permission retries, system restart, pending choices, cancellation and recheck")
    let path = root.appendingPathComponent("permission-regression")
    let store = try ProjectStore(root:path)
    var prior = Project(policy:Options(["--prompts-only"]).policy)
    prior.policy.apps = [Policy.slackID:"Slack"]
    prior.policy.docs = true
    prior.mode = .stopped
    try store.write(prior)
    let installer = Options(["--installed","--show","--permission-setup","--docs-and-codex"])
    let r = Recorder(options:installer,base:path,simulated:true)
    r.appear()
    check(installer.error == nil && r.repairSetup && r.configuring && !r.live,"repair starts in setup")
    check(r.policy.chats && r.policy.needsScreen && r.policy.apps.count == 2,"preselects without adding other apps")
    check(!r.showRecovery && !r.mayStart,"missing grants block resume")
    r.requestAccess(screen:true,automatic:true)
    check(!r.showRecovery,"screen prompt waits until accessibility is effective")
    r.requestAccess(screen:false,automatic:true)
    check(r.showRecovery && !r.access && !r.screens,"request does not count as approval")
    try render(r,"stale")
    var pending = PermissionPlan()
    pending.requested = [.screen,.accessibility]
    check(!pending.canRequest(.accessibility,policy:r.policy,access:false,screens:false,automatic:true),"no automatic repeat")
    check(pending.canRequest(.accessibility,policy:r.policy,access:false,screens:false,automatic:false),"manual AX retry reaches native request")
    check(pending.canRequest(.screen,policy:r.policy,access:true,screens:false,automatic:false),"manual screen retry reaches native request")
    check(!pending.canRequest(.screen,policy:r.policy,access:true,screens:true,automatic:false),"no request when already granted")
    check(!pending.canRequest(.screen,policy:Options(["--no-vision"]).policy,access:true,screens:false,automatic:false),"no request for disabled source")
    r.policy.apps.removeValue(forKey:Policy.slackID)
    r.includeEstimates = false
    r.openAtLogin = true
    r.simulateAccess(true,screen:false)
    r.requestAccess(screen:true,automatic:true)
    check(r.showRecovery && r.access && !r.screens && !r.mayStart,"grants are independent")
    try check(store.load() == prior,"request leaves existing stopped project intact")
    check(store.pending(for:prior)?.policy == r.policy,"save choices before asking")
    check(store.pending(for:Project(policy:r.policy)) == nil,"never apply to another project")
    var live = prior
    live.mode = .live
    check(store.pending(for:live) == nil,"stale pending state cannot replace an active project")
    // Simulate macOS killing the first process from the dialog, with no normal shutdown.
    let reopened = Recorder(options:Options(),base:path,simulated:true)
    reopened.appear()
    check(reopened.configuring && reopened.repairSetup && !reopened.live && !reopened.consumeQuietLaunch(),"macOS relaunch opens setup only")
    check(reopened.policy == r.policy && !reopened.includeEstimates && reopened.openAtLogin && !reopened.login.activeInTests,"restore choices without login changes")
    reopened.simulateAccess(false,screen:true)
    reopened.confirmSetup()
    check(!reopened.live && reopened.policy.chats && reopened.setupMissing,"no fallback if either permission is absent")
    reopened.simulateAccess(true,screen:true)
    check(reopened.mayStart && !reopened.live && !reopened.showRecovery,"even a full grant requires confirmation")
    try render(reopened,"granted")
    reopened.simulateAccess(true,screen:false)
    reopened.confirmSetup()
    check(!reopened.live,"revocation prevents setup confirmation")
    reopened.simulateAccess(true,screen:true)
    reopened.confirmSetup()
    check(reopened.live && reopened.project?.id == prior.id && store.pending(for:prior) == nil,"confirmed setup clears pending state")
    reopened.pause()
    let again = Recorder(options:Options(["--permission-setup"]),base:path,simulated:true)
    again.appear()
    check(again.policy == reopened.policy && !again.live,"repair without source flags preserves choices")
    again.cancelSetup()
    check(store.pending(for:prior) == nil && !again.live && again.mode == .paused,"cancel keeps pause and discards draft")
    check(Options(["--permission-setup","--prompts-only"]).error != nil,"repair cannot run with CLI-only launch")
    let first = root.appendingPathComponent("first-permission-setup")
    let initial = Recorder(options:Options(["--installed"]),base:first,simulated:true)
    initial.appear()
    initial.policy.apps = [Policy.codexID:Policy.chatName]
    initial.requestAccess(screen:false)
    let next = Recorder(options:Options(),base:first,simulated:true)
    next.appear()
    check(next.policy == initial.policy && !next.live && next.configuring,"new install also survives a system restart")
}

@MainActor private func permissionUpgrade(_ root: URL) async throws {
    step("Changed signing identity, selective permission refresh, stale prompt and restart")
    let directory = root.appendingPathComponent("changed-signature")
    let store = try ProjectStore(root:directory)
    var original = Project(policy:Policy())
    original.mode = .paused
    original.policy.apps = [Policy.slackID:"Slack",Policy.codexID:Policy.chatName]
    original.policy.slackWeb = false
    original.excluded = [UUID()]
    try store.write(original)
    let oldSetup = PendingSetup(projectID:original.id,policy:original.policy,openAtLogin:false,
        includeEstimates:true,requireGrants:false,requestOnInstall:true)
    try store.savePending(oldSetup)
    let upgrade = Options(["--installed","--identity-changed","--show"])
    let r = Recorder(options:upgrade,base:directory,simulated:true)
    r.appear()
    check(r.configuring && r.changedIdentity && r.showRecovery && r.mode == .paused && !r.mayStart,
          "upgrade from old pending setup shows recovery immediately")
    check(r.simulatedResets.isEmpty && r.missingAccess == [.accessibility,.screen],"an identity change by itself never resets access")
    check(r.saveSetup() && store.pending(for:original)?.identityChanged == true,"persist recovery across a system restart")
    let afterSwitch = Recorder(options:Options(),base:directory,simulated:true)
    afterSwitch.appear()
    check(afterSwitch.showRecovery && afterSwitch.changedIdentity && !afterSwitch.live,"Quit and Reopen keeps the upgrade hint")
    try render(afterSwitch,"upgrade")
    let choices = r.missingAccess
    await r.refreshMissingAccess(confirmed:[])
    check(r.simulatedResets.isEmpty && !r.restarting,"cancel leaves OS permissions untouched")
    r.simulateAccess(false,screen:true)
    await r.refreshMissingAccess(confirmed:choices)
    check(r.simulatedResets == [.accessibility] && r.restarting && !r.live,
          "screen access granted during confirmation is preserved")
    try check(store.load() == original && store.pending(for:original)?.requireGrants == true,
              "refresh never changes the saved project or exclusions")
    let fresh = Recorder(options:Options(),base:directory,simulated:true)
    fresh.appear()
    check(fresh.configuring && fresh.repairSetup && !fresh.changedIdentity && !fresh.showRecovery &&
          fresh.policy == original.policy && fresh.includeEstimates && !fresh.live,"fresh process restores setup without another reset")
    fresh.simulateAccess(true,screen:true,test:.checking)
    check(!fresh.mayStart,"new grants still need the capture test")
    fresh.simulateAccess(true,screen:true)
    await fresh.refreshMissingAccess(confirmed:choices)
    check(fresh.mayStart && fresh.simulatedResets.isEmpty && !fresh.live,"working grants are never reset or treated as consent to start")
    fresh.confirmSetup()
    await fresh.refreshMissingAccess(confirmed:choices)
    check(fresh.live && fresh.simulatedResets.isEmpty && fresh.project?.id == original.id &&
          store.pending(for:original) == nil,"a live recorder cannot reset access")
    fresh.pause()

    func setup(_ name:String) -> Recorder {
        let x = Recorder(options:upgrade,base:root.appendingPathComponent(name),simulated:true)
        x.appear()
        return x
    }
    let narrowed = setup("narrow")
    narrowed.policy.vision = false
    await narrowed.refreshMissingAccess(confirmed:choices)
    check(narrowed.simulatedResets == [.accessibility],"deselected Docs permission is never touched")
    let cli = setup("no-apps")
    cli.policy = Options(["--prompts-only"]).policy
    await cli.refreshMissingAccess(confirmed:choices)
    check(!cli.showRecovery && cli.simulatedResets.isEmpty,"CLI-only mode has no privacy repair")
    let single = setup("screen")
    single.simulateAccess(true,screen:false)
    let screen = single.missingAccess
    single.simulateAccess(false,screen:false)
    await single.refreshMissingAccess(confirmed:screen)
    check(single.simulatedResets == [.screen],"never expand the scope after confirmation")
    let failed = setup("failed-reset")
    failed.simulatedResetFailures = [.screen]
    await failed.refreshMissingAccess(confirmed:choices)
    check(failed.simulatedResets == [.accessibility,.screen] && !failed.restarting && !failed.live &&
          failed.refreshWarning?.contains("Screen Recording") == true && failed.showRecovery,
          "partial reset failure names the affected permission and leaves setup usable")
    try render(failed,"refresh-failed")
    let disabled = Recorder(options:Options(["--installed","--permission-setup"]),base:root.appendingPathComponent("explicit-repair"),simulated:true)
    disabled.appear()
    check(!disabled.changedIdentity && !disabled.showRecovery && disabled.simulatedResets.isEmpty,
          "explicit launcher repair does not trigger a second repair")
    check(PermissionPlan.Step.allCases.map(\.resetArguments) == [
        ["reset","Accessibility","org.diffdata.write"],["reset","ScreenCapture","org.diffdata.write"]
    ],"only the two app-specific reset commands can be issued")
}

@MainActor private func reinstallAccess(_ root: URL) async throws {
    step("Automatic one-time repair on reinstall, preserved grants and no reset on reopen")
    let path = root.appendingPathComponent("reinstall")
    let store = try ProjectStore(root:path)
    var prior = Project(policy:Policy())
    prior.mode = .paused
    prior.policy.apps = [Policy.slackID:"Slack",Policy.codexID:Policy.chatName]
    prior.policy.slackWeb = false
    prior.excluded = [UUID()]
    try store.write(prior)
    let pending = PendingSetup(projectID:prior.id,policy:prior.policy,openAtLogin:false,
        includeEstimates:true,requireGrants:false,requestOnInstall:true,identityChanged:true)
    try store.savePending(pending)
    let upgrade = Options(["--show","--reinstall","--identity-changed"])
    let r = Recorder(options:upgrade,base:path,simulated:true)
    r.appear()
    check(r.refreshingAccess && !r.mayStart && !r.live,"no recording or start while automatically refreshing")
    r.appear()
    await r.settleInstallRefresh()
    check(r.simulatedResets == [.accessibility,.screen] && r.restarting && !r.live,
          "one update refreshes both missing decisions without a button or duplicate calls")
    try check(store.load() == prior && store.pending(for:prior)?.policy == pending.policy &&
        store.pending(for:prior)?.includeEstimates == true,"preserve pending choices, project and exclusions")
    let reopened = Recorder(options:Options(["--show"]),base:path,simulated:true)
    reopened.appear()
    await reopened.settleInstallRefresh()
    check(reopened.configuring && !reopened.live && !reopened.restarting && !reopened.mayStart &&
          reopened.simulatedResets.isEmpty,"a system relaunch cannot repeat the automatic reset")
    reopened.simulateAccess(true,screen:true,test:.checking)
    check(!reopened.mayStart,"reapproval does not bypass the Docs check")
    reopened.simulateAccess(true,screen:true)
    check(reopened.mayStart && !reopened.live,"valid grants lead to Save and resume")
    reopened.confirmSetup()
    check(reopened.live && reopened.project?.id == prior.id && reopened.excluded == prior.excluded,
          "resume the same project only after confirmation")
    reopened.pause()
    for (access,screen,expected) in [(true,false,[PermissionPlan.Step.screen]),(false,true,[.accessibility]),(true,true,[])] {
        let repeatRun = Recorder(options:Options(["--show","--reinstall"]),base:path,simulated:true)
        repeatRun.simulateAccess(access,screen:screen)
        repeatRun.appear()
        await repeatRun.settleInstallRefresh()
        check(repeatRun.simulatedResets == expected && repeatRun.restarting == !expected.isEmpty,
              "repeat installation resets exactly the missing permissions")
    }
    let fixedInTime = Recorder(options:upgrade,base:path,simulated:true)
    fixedInTime.appear()
    fixedInTime.simulateAccess(true,screen:true)
    await fixedInTime.settleInstallRefresh()
    check(fixedInTime.simulatedResets.isEmpty && !fixedInTime.restarting,"skip access granted during startup")
    let failed = Recorder(options:upgrade,base:path,simulated:true)
    failed.simulatedResetFailures = [.accessibility]
    failed.appear()
    await failed.settleInstallRefresh()
    check(!failed.restarting && failed.showRecovery && !failed.refreshingAccess && failed.refreshWarning != nil,
          "partial failure offers manual recovery without a restart loop")
    for args in [["--installed"],["--show"],[],["--reinstall","--prompts-only"],["--reinstall","--permission-setup"]] {
        let ordinary = Recorder(options:Options(args),base:root.appendingPathComponent(UUID().uuidString),simulated:true)
        ordinary.appear()
        await ordinary.settleInstallRefresh()
        check(ordinary.simulatedResets.isEmpty,"no automatic reset on first install, app reopen, CLI or explicit repair")
        if ordinary.live { ordinary.pause() }
    }
    let narrow = Recorder(options:Options(["--reinstall","--no-vision"]),base:path,simulated:true)
    narrow.appear()
    await narrow.settleInstallRefresh()
    check(narrow.simulatedResets == [.accessibility],"respect deselected screen recognition")
}

@MainActor private func allSelected(_ root: URL) throws {
    step("All five selected connections, startup gating, chat redraws and end-to-end export")
    let dir = root.appendingPathComponent("all-selected")
    try Vault.makePrivate(dir)
    var p = Policy()
    p.apps = [Policy.codexID:Policy.chatName,Policy.slackID:"Slack"]
    p.slackWeb = false
    let cc = dir.appendingPathComponent(".claude.jsonl"), cli = dir.appendingPathComponent(".codex.jsonl")
    try append(prompt("never import this",.claude),to:cc)
    var touched = Set<String>()
    let health = SourceChecks.inspect(p,access:true,root:dir) { id,_ in
        touched.insert(id)
        return "App reachable"
    }
    check(health.count == 5 && health[.tool(.claude)] == "History readable" &&
          health[.tool(.codex)] == "Waiting for history","CLI checks reflect actual available files")
    check(health[.app(Policy.codexID)] == "App reachable" && health[.app(Policy.slackID)] == "App reachable" &&
          health[.docs] == "Browser reachable","all checked app and browser connections tested")
    check(!touched.contains("com.apple.TextEdit") && health[.slackWeb] == nil,"unselected inputs not tested")
    let cliOnly = SourceChecks.inspect(Options(["--prompts-only"]).policy,access:false,root:dir) { _,_ in
        fatalError("accessibility in CLI-only mode")
    }
    check(cliOnly.count == 2,"CLI-only checks use no screen or accessibility access")
    try Vault.makePrivate(dir.appendingPathComponent("sessions"))
    let fallback = SourceChecks.inspect(p,access:true,root:dir) { _,_ in "App reachable" }
    check(fallback[.tool(.codex)] == "Session folder found","distinguish local session availability from prompt history")
    var cliScope = p
    cliScope.apps.removeValue(forKey:Policy.codexID)
    let noFallback = SourceChecks.inspect(cliScope,access:true,root:dir) { _,_ in "App reachable" }
    check(noFallback[.tool(.codex)] == "Waiting for history","session metadata check respects desktop selection")
    let linked = dir.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at:linked,withDestinationURL:cc)
    check(SourceChecks.history(linked) == "History unavailable","ignore symlink at preflight")
    var opts = Options(["--installed","--docs-and-codex"])
    opts.policy = p
    let r = Recorder(options:opts,base:dir,simulated:true)
    r.appear()
    r.simulateAccess(true,screen:true,test:.checking)
    r.simulateConnections(fallback)
    r.confirmSetup()
    check(!r.live && !r.mayStart && r.entries.isEmpty,"direct window test must finish before starting")
    try render(r,"checking")
    for failed in [DocsCheck.screenFailed, .visionFailed] {
        r.simulateAccess(true,screen:true,test:failed)
        r.confirmSetup()
        check(!r.live && !r.mayStart && r.grantHint != nil,"failed probe blocks Docs start")
        r.retryDocsTest()
        check(r.docsCheck == .idle,"failed test can be retried")
    }
    r.policy.vision = false
    r.simulateAccess(true,screen:false)
    check(r.mayStart,"OCR disabled skips direct capture test")
    r.policy.vision = true
    r.simulateAccess(true,screen:true)
    check(r.mayStart && r.entries.isEmpty && r.checkLabel(.docs) == "Capture and OCR tested","successful probe saves no data")
    try render(r,"all-sources")
    r.confirmSetup()
    check(r.live && r.entries.isEmpty,"startup reads no old records")
    let now = Date()
    let window = AXUIElementCreateApplication(412)
    func editor(_ pid: pid_t, _ element: pid_t, _ x: CGFloat = 20, _ windowID: AXUIElement? = nil) -> FieldID {
        FieldID(pid:pid,field:AXUIElementCreateApplication(element),context:"composer",composer:
          ComposerLocation(window:windowID ?? window,role:"AXTextArea",identifier:"write",bounds:CGRect(x:x,y:510,width:340,height:32)))
    }
    func write(_ source:String, pid:pid_t, text:String) {
        var key = editor(pid,50)
        r.observe(.field(key,source,snap(""),false),now:now)
        var i = 0
        while i < text.count {
            i = min(i+3,text.count)
            let portion = String(text.prefix(i))
            let time = now.addingTimeInterval(Double(i)*0.16)
            if i > 3 {
                r.observe(.unavailable(pid,"editor redraw"),now:time.addingTimeInterval(-0.2))
                key = editor(pid,50+Int32(i))
            }
            r.observe(.field(key,source,snap(portion,max(0,portion.utf16.count-1)),true),now:time)
        }
        r.observe(.field(key,source,snap(""),true),now:now.addingTimeInterval(Double(i)*0.16+0.1))
    }
    var rich = FieldDraft(snap("Baseline\n"),source:Policy.chatName)
    for change in [" a"," a test"," a tes"," a test!"] {
        _ = rich.observe(snap("Baseline"+change+"\n"),recentActivity:true)
    }
    check(rich.entry?.text == " a test!","exclude editor sentinel and preexisting text across backspace")
    let long = "A sample message that continues through many brief editor redraws.\n\nThe whole draft should survive each change in the focused field and save once."
    write(Policy.chatName,pid:410,text:long)
    write("Slack",pid:411,text:"A small Slack draft")
    check(r.entries.count == 2 && r.entries.contains(where: { $0.text == long }) && r.entries.contains(where: { $0.text == "A small Slack draft" }),"short interruptions and rebuilt editors preserve whole drafts")
    try append(prompt("a new Claude prompt",.claude,Date().addingTimeInterval(0.05)),to:cc)
    try append(prompt("a new terminal prompt",.codex),to:cli)
    r.pollHistories(drain:true)
    check(r.entries.count == 4,"both CLI inputs saved including first-ever history creation")
    r.observe(.document(target))
    r.accept(pages(["Preexisting"]),at:now,activity:5,scroll:99)
    r.accept(pages(["Preexisting with additions"]),at:now.addingTimeInterval(0.7),activity:0.09,scroll:99)
    let out = root.appendingPathComponent("five.jsonl")
    check(r.finishExport(to:out),"single export with all checked sources")
    let records = try String(contentsOf:out,encoding:.utf8)
    check(records.split(separator:"\n").count == 5 && Set(r.entries.map(\.source)) == Set([Policy.chatName,"Slack","Google Docs","Claude Code","Codex CLI"]),"one record from each checked source")
    check(!records.contains("never import") && !records.contains("Preexisting") && !records.contains("looks promising"),"startup data and previous content excluded")

    let boundary = Recorder(options:Options(["--record"]),base:dir.appendingPathComponent("boundary"),simulated:true)
    boundary.appear()
    func deliver(_ key: FieldID, _ contents:String, _ offset: TimeInterval) {
        boundary.observe(.field(key,Policy.chatName,snap(contents),true),now:now.addingTimeInterval(offset))
    }
    let key = editor(50,10)
    deliver(key,"",0)
    deliver(key,"typed",0.1)
    deliver(editor(50,12,180),"typed elsewhere",0.4)
    boundary.observe(.idle("Different field"))
    check(boundary.entries.map(\.text) == ["typed"],"different field rectangle cannot inherit text")
    deliver(key,"already",1)
    deliver(editor(50,13,20,AXUIElementCreateApplication(413)),"already present",1.2)
    boundary.observe(.idle("Different window"))
    check(boundary.entries.count == 1,"different window rejects continuation")
    deliver(key,"old",2)
    boundary.observe(.unavailable(50,"transient"),now:now.addingTimeInterval(3.3))
    deliver(key,"old data",3.6)
    boundary.observe(.idle("Protected field"))
    deliver(key,"old data and other private material",3.8)
    boundary.pause()
    check(boundary.entries.count == 1,"long gaps, secure inputs and idle boundaries never continue drafts")
}

@MainActor private func structuredReview(_ root: URL) throws {
    step("Structured review, legacy timestamps, exact evidence, revisions and export exclusions")
    let dir = root.appendingPathComponent("review-model")
    let store = try ProjectStore(root:dir)
    var saved = Project(policy:Policy())
    saved.mode = .paused
    try store.write(saved)
    let v = try store.vault(for:saved)
    let epoch = Date(timeIntervalSince1970:1_800_000_000)
    func piece(_ text: String,_ offset:Double,_ source:String = "Slack",_ method:Entry.Method = .field) -> Entry {
        let stamp = epoch.addingTimeInterval(offset)
        return Entry(id:UUID(),source:source,method:method,startedAt:stamp,updatedAt:stamp,fragments:[text])
    }
    let originals = [piece("alpha",0),piece("excludeMe",0),piece("gamma",1),
                     piece("separate",11),piece("a",12,Policy.chatName),piece("b",13,Policy.chatName),
                     piece("addition",14,"Google Docs",.docs),piece("new line",15,"Google Docs",.docs)]
    let oldEncoder = JSONEncoder()
    oldEncoder.dateEncodingStrategy = .iso8601
    for (i,e) in originals.enumerated() {
        let url = v.directory.appendingPathComponent(e.id.uuidString+".json")
        try oldEncoder.encode(e).write(to:url)
        try FileManager.default.setAttributes([.modificationDate:epoch.addingTimeInterval(Double(i)/5)],ofItemAtPath:url.path)
    }
    let r = Recorder(options:Options(),base:dir,simulated:true)
    r.appear()
    check(r.entries.map(\.id) == originals.reversed().map(\.id),"old time ties ordered using original file timestamps")
    check(r.reviewRecords.count == 5 && r.reviewRecords.reversed().flatMap(\.observations) == originals,
          "time boundaries and changes of source preserved")
    let block = r.reviewRecords.last!
    check(block.kind == .fragments && block.preview == "alpha…excludeMe…gamma","display uncertainty explicitly")
    let encoded = try JSONSerialization.jsonObject(with:v.encoder.encode(block)) as! [String:Any]
    check(encoded["text"] == nil && encoded["fragments"] as? [String] == ["alpha","excludeMe","gamma"] &&
          encoded["hasGaps"] as? Bool == true && encoded["submissionConfirmed"] as? Bool == false &&
          (encoded["observations"] as? [[String:Any]])?.count == 3,"do not fabricate a continuous message")
    r.setIncluded(block,false)
    check(r.excluded == Set(originals.prefix(3).map(\.id)) && r.exportRecords.count == 4,"toggle entire group")
    r.setIncluded(block,true)
    r.setIncluded(originals[1].id,false)
    check(r.exportRecords.count == 6 && r.reviewRecords.count == 5,"excluded fragment splits the export without changing review")
    r.reviewing = true
    try render(r,"structured")
    let out = root.appendingPathComponent("review-selection.jsonl")
    check(r.finishExport(to:out),"structured export from old project")
    let output = try String(contentsOf:out,encoding:.utf8)
    check(!output.contains("excludeMe") && !output.contains(originals[1].id.uuidString) && output.split(separator:"\n").count == 6,
          "excluded text and identifiers never exported")
    try check(v.all().count == 8,"original files untouched by grouping or export")
    let times = [piece("late",0.912),piece("early",0.114)]
    let clock = try Vault(base:root.appendingPathComponent("clock"))
    for e in times { try clock.put(e) }
    try check(clock.all().map(\.id) == times.map(\.id),"subsecond precision round-trips")
    let more = [piece("one",0,"Notes"),piece("two",0,"Notes")]
    check(WritingRecord.group(more).count == 2,"never group unrelated text fields")

    let writing = Recorder(options:Options(["--record"]),base:root.appendingPathComponent("revisions"),simulated:true)
    writing.appear()
    let key = FieldID(pid:72,field:AXUIElementCreateApplication(72),context:"synthetic")
    func give(_ text:String,_ pos:Int?=nil,_ selection:Int=0) {
        writing.observe(.field(key,"Slack",snap(text,pos,selection),true))
    }
    give(""); give("Draft wrold"); give("Draft world",2); give("Draft world 🌏",3)
    give("Draft new world 🌏",4); give("Draft new world 🌏",5)
    give("")
    let draft = writing.reviewRecords.first!
    check(draft.kind == .draft && draft.preview == "Draft new world 🌏" &&
          draft.first.edit?.revisions == 4 && draft.first.edit?.end == .cleared,
          "save one revised composer snapshot with a clear boundary")
    let body = try JSONSerialization.jsonObject(with:v.encoder.encode(draft)) as! [String:Any]
    check(body["text"] as? String == draft.preview && body["submissionConfirmed"] as? Bool == false,
          "clearing a draft does not prove sending")
    give("two"); give(""); give("three"); give("")
    check(writing.reviewRecords.count == 3,"distinct cleared drafts stay distinct inside five seconds")
    writing.changeFocus()
    give("unrelated baseline"); give("unrelated baseline plus")
    writing.pause()
    check(writing.reviewRecords.first?.kind == .insertion && writing.reviewRecords.first?.preview == " plus",
          "do not claim an existing baseline")
    let end = root.appendingPathComponent("new-revisions.jsonl")
    check(writing.finishExport(to:end),"export revised drafts")
    let json = try String(contentsOf:end,encoding:.utf8)
    check(!json.contains("wrold") && !json.contains("unrelated baseline") && !json.contains("synthetic") &&
          json.contains("chat_draft") && json.contains("field_insertion"),"no old revisions, existing text, or field metadata")
    var guarded = FieldDraft(snap(""),source:Policy.chatName)
    _ = guarded.observe(snap("existing draft"),recentActivity:true)
    check(guarded.observe(snap("totally different"),recentActivity:true) == .rejected,"reject an unrelated chat change")
    check(guarded.observe(snap("existing draft external"),recentActivity:false) == .rejected,"require recent local activity")
    let switching = Recorder(options:Options(["--record"]),base:root.appendingPathComponent("switching"),simulated:true)
    switching.appear()
    let window = AXUIElementCreateApplication(74)
    func chat(_ element:Int32,_ text:String,_ seconds:Double) {
        let key = FieldID(pid:74,field:AXUIElementCreateApplication(element),context:"one",composer:
            ComposerLocation(window:window,role:"AXTextArea",identifier:"composer",bounds:CGRect(x:120,y:400,width:390,height:58)))
        switching.observe(.field(key,Policy.chatName,snap(text),true),now:epoch.addingTimeInterval(seconds))
    }
    chat(71,"",0)
    chat(72,"the first",0.15)
    switching.changeFocus()
    check(switching.entries.first?.text == "the first","first short change survives a named composer redraw")
    chat(72,"the first",34)
    chat(72,"the first and second",35)
    chat(72,"",36)
    check(switching.entries.map(\.text) == ["the first and second"],"return to exact unchanged draft merges in place")
    chat(72,"separate",37)
    switching.changeFocus()
    chat(72,"separate existing changes",41)
    chat(72,"separate existing changes plus",42)
    switching.pause()
    check(switching.entries.first?.text == " plus" && switching.entries.count == 3,"exclude unseen changes after switching apps")
    switching.start()
    chat(72,"separate",45)
    chat(72,"separate resumed",46)
    switching.pause()
    check(switching.entries.first?.text == " resumed","pause discards draft continuity")
    let partial = Entry(id:UUID(),source:"Notes",method:.field,startedAt:epoch,updatedAt:epoch,
                        fragments:["first","last"],edit:EditSummary(basis:.insertion,revisions:2,end:.focus))
    let split = WritingRecord.group([partial])[0]
    let decoded = try JSONSerialization.jsonObject(with:v.encoder.encode(split)) as! [String:Any]
    check(decoded["text"] == nil && decoded["hasGaps"] as? Bool == true,"disjoint insertions remain disjoint")
}

@MainActor private func composerInterruptions(_ root: URL) throws {
    step("Empty rich paragraphs, simultaneous redraw and correction, stale carets and prefilled chat")
    let r = Recorder(options:Options(["--record"]),base:root.appendingPathComponent("chat-stress"),simulated:true)
    r.appear()
    let t = Date()
    let window = AXUIElementCreateApplication(75)
    let bounds = CGRect(x:20,y:450,width:480,height:40)
    var clock = 0.0
    func field(_ source:String,_ element:pid_t,_ text:String,_ lag:Int = 0,_ context:String = "room") {
        clock += 0.17
        let key = FieldID(pid:75,field:AXUIElementCreateApplication(element),context:context,composer:
            ComposerLocation(window:window,role:"AXTextArea",identifier:"reply",bounds:bounds))
        r.observe(.field(key,source,snap(text,max(0,text.utf16.count-lag)),true),now:t.addingTimeInterval(clock))
    }
    for source in ["Slack",Policy.chatName] {
        for marker in ["\n","\r\n","\u{200b}","\u{feff}","\u{200b}\n",""] {
            let oldCount = r.entries.count
            field(source,1,marker)
            field(source,2,"Start"+marker,2)
            field(source,3,"Start with a drfat"+marker,2)
            r.observe(.unavailable(75,"refresh"),now:t.addingTimeInterval(clock+0.06))
            field(source,4,"Start with a draft 👩🏾‍💻"+marker,3)
            let final = "Start with a draft 👩🏾‍💻\n\nMore writing!"
            field(source,5,final+marker,1)
            field(source,5,marker)
            check(r.entries.count == oldCount+1 && r.entries[0].text == final &&
                  r.entries[0].edit?.basis == .draft && r.entries[0].edit?.end == .cleared,
                  "\(source) retains one revised draft and preserves interior paragraphs")
            r.changeFocus()
        }
    }
    var prefilled = FieldDraft(snap("Existing [] body",10),source:Policy.chatName)
    _ = prefilled.observe(snap("Existing [my saample] body",20),recentActivity:true)
    let original = prefilled.entry?.id
    _ = prefilled.observe(snap("Existing [my sample, revised] body",12),recentActivity:true)
    check(original != nil && prefilled.entry?.id == original && prefilled.entry?.text == "my sample, revised" &&
          prefilled.entry?.edit?.basis == .insertion,"preserve only the updated insertion with stable surrounding text")
    check(prefilled.observe(snap("Surprise [my sample, revised] body",8),recentActivity:true) == .rejected,
          "reject a changed baseline")
    _ = prefilled.observe(snap("Existing [] body"),recentActivity:true)
    check(prefilled.entry == nil,"backspacing the entire insertion removes it")
    var untrusted = FieldDraft(snap("\n"),source:"Slack")
    check(untrusted.observe(snap("unrelated\n"),recentActivity:false) == .rejected && untrusted.entry == nil,
          "an empty paragraph does not override activity checks")
    _ = untrusted.observe(snap("api_key=sensitive\n"),recentActivity:true)
    check(untrusted.blocked && untrusted.entry == nil,"sensitive rich composer input is still blocked")
    var ordinary = FieldDraft(snap("\n"),source:"Notes")
    _ = ordinary.observe(snap("\nnew"),recentActivity:true)
    check(ordinary.entry?.text == "new" && ordinary.entry?.edit?.basis == .insertion,"ordinary fields preserve their baseline")
    field("Slack",7,"\n")
    field("Slack",7,"first room\n")
    r.changeFocus()
    field("Slack",7,"first room\n")
    field("Slack",7,"first room continued\n")
    field("Slack",7,"first room continued unseen\n",0,"other room")
    r.pause()
    check(r.entries[0].text == "first room continued" && !r.entries.contains(where:{$0.text.contains("unseen")}),
          "normalized drafts return to the same composer only")
    r.start()
    let stable = FieldID(pid:75,field:AXUIElementCreateApplication(21),context:"same",composer:
        ComposerLocation(window:window,role:"AXTextArea",identifier:"reply",bounds:bounds))
    let different = FieldID(pid:75,field:stable.field,context:"same",composer:
        ComposerLocation(window:AXUIElementCreateApplication(76),role:"AXTextArea",identifier:"reply",bounds:bounds))
    check(stable != different && !stable.sameComposer(as:different),"do not follow a reused element across windows")
    let previous = r.entries.count
    for (i,value) in [snap(""),snap("I am writ"),snap("I am writting",5,8),snap("I am writing."),snap("")].enumerated() {
        r.observe(.field(stable,Policy.chatName,value,true),now:t.addingTimeInterval(Double(i)*0.1))
    }
    check(r.entries.count == previous + 1 && r.entries[0].text == "I am writing." &&
          r.entries[0].edit?.revisions == 2,"transient noncollapsed correction is skipped until stable")
    r.stop()
}

@MainActor private func composerRetries(_ root: URL) throws {
    step("Short activity gaps, inconsistent editor values and permanent input boundaries")
    let r = Recorder(options:Options(["--record"]),base:root.appendingPathComponent("retry"),simulated:true)
    r.appear()
    let key = FieldID(pid:90,field:AXUIElementCreateApplication(90),context:"same")
    let other = FieldID(pid:90,field:AXUIElementCreateApplication(92),context:"other")
    let t = Date()
    var clock = 0.0
    func give(_ text:String,_ recent:Bool = true,_ interval:Double = 0.11,_ id:FieldID? = nil) {
        clock += interval
        r.observe(.field(id ?? key,Policy.chatName,snap(text),recent),now:t.addingTimeInterval(clock))
    }
    var message = "Earlier unrelated field\n\n"
    give(message,false)
    for (chunk,recent) in [("W",false),("h",true),("e",true),("n ",false),("d",true),("o",true),(" ",true),
                           ("we",false),(" ",true),("s",true),("hi",true),("p",true),(" ",false),("t",true),("h",true),
                           ("i",false),("s",true),("?",true)] {
        message += chunk
        give(message,recent)
        if !recent { give(message,false,0.015) }
    }
    r.changeFocus()
    check(r.entries.map(\.text) == ["When do we ship this?"],"later edits independently confirm the missing short additions")
    check(r.entries.first?.edit?.basis == .insertion && r.entries.first?.edit?.interruption == nil,"prefill remains outside the confirmed text")
    give("")
    give("A draft")
    give("Unrelated temporary view")
    give("A draft works")
    give("")
    check(r.entries.count == 2 && r.entries.first?.text == "A draft works","one inconsistent value can be discarded without losing an established draft")
    give("Example")
    give("Example.",false)
    give("Example.",true)
    r.changeFocus()
    check(r.entries.count == 3 && r.entries[0].text == "Example" &&
          r.entries[0].edit?.interruption == .activity,"repeating an uncertain value alone does not validate it")
    let summary = try JSONSerialization.jsonObject(with:JSONEncoder().encode(r.reviewRecords[0])) as! [String:Any]
    check(summary["hasGaps"] as? Bool == true &&
          (summary["edit"] as? [String:Any])?["interruption"] as? String == "activity_unconfirmed",
          "uncertainty is machine-readable without storing the suspect sample")
    give(""); give("Keep"); give("KeepX",false); give("KeepX valid",true,0.51); r.changeFocus()
    check(r.entries[0].text == " valid" && r.entries[1].text == "Keep","late typing cannot import an inactive addition")
    give(""); give("First"); give("FirstX",false); give("FirstX next",true,0.1,other); r.changeFocus()
    check(r.entries[0].text == "First" && !r.entries.contains(where:{$0.text.contains("FirstX")}),"no continuation into a different field")
    give(""); give("Idle"); give("Idle longer unseen text",false); give("Idle longer unseen text typed"); r.changeFocus()
    check(r.entries[0].text == " typed" && r.entries[1].text == "Idle","large inactive changes always establish a new baseline")
    give(""); give("Before pause"); give("Before pauseX",false); r.pause()
    r.start()
    give("Before pauseX unseen"); give("Before pauseX unseen later"); r.pause()
    check(r.entries[0].text == " later" && r.entries[1].text == "Before pause","no uncertain text or state survives pause")
    let url = root.appendingPathComponent("retries.jsonl")
    check(r.finishExport(to:url),"export after temporary and persistent interruptions")
    let data = try String(contentsOf:url,encoding:.utf8)
    check(["Earlier unrelated","unseen","temporary view","Example.","FirstX","pauseX"].allSatisfy { !data.contains($0) },
          "no provisional snapshots, existing content or other fields in exported records")
}

private func documentInterruptions() {
    step("OCR jitter, mid-sentence pauses, reflow, deletion and ambiguous page changes")
    let t = Date()
    var doc = DocumentDraft(target)
    @discardableResult func read(_ lines:[String],_ offset:Double,_ age:Double = 0.05) -> Entry? {
        doc.accept(page:pages(lines),at:t.addingTimeInterval(offset),activity:age,scroll:99)
    }
    read(["Heading","Earlier notes"],0,10)
    read(["Heading","Earlier notes and new"],0.3)
    check(read(["Heading","Earlier notes and new"],3,2.75) == nil,"brief thinking pause keeps the same sentence")
    read(["Head1ng","Earlier notes and new words"],3.5)
    read(["Head1ng","Earlier notes and new words."],3.8)
    check(doc.finish()?.text == " and new words.","track only the anchored line through unrelated OCR jitter")
    read(["Head1ng","Earlier notes and new words. More"],4.2)
    read(["Unreadable","Distorted"],4.5)
    check(doc.finish()?.text == " More","a single failed comparison cannot erase confirmed text")
    read(["Title"],5,10)
    read(["Title","A long sentence"],5.3)
    read(["Title","A long sentence","continues here."],5.6)
    check(doc.finish()?.text == "A long sentence\ncontinues here.","new lines are not lost at the end of an anchored insertion")
    read(["Title"],6,10)
    read(["Title","Delete this"],6.5)
    read(["Title"],6.8)
    check(doc.finish() == nil,"deletion back to baseline cancels a pending edit")
    read(["Title","Quick test"],7)
    read(["Title","Quick test completed"],7.3)
    read(["Title","Quick test wrong"],7.1)
    check(doc.finish()?.text == "Quick test completed","out-of-order results cannot revert a later sample")
    read(["Title"],8,10)
    read(["Title","A valid prefix"],8.2)
    read(["Title","A valid prefix api_key=test"],8.6)
    check(doc.finish() == nil,"sensitive content suppresses a pending document estimate")
    read(["Old"],9,20)
    read(["Old addition"],9.5)
    let idle = read(["Old addition"],19,9.55)
    check(idle?.text == " addition" && doc.finish() == nil,"long inactivity finishes once")
    check(pages(["Same text","Same text"]).continuing("text",to:pages(["Same text","Same text changed"])) == nil,
          "ambiguous row anchors never promote unrelated text")
    check(pages(["Same text"]).continuing("text",to:pages(["Other","Same text changed"])) == nil,
          "shifted lines cannot anchor a noisy page")
    read([],20,10)
    read(["One observed sentence"],20.4)
    read(["Unrelated overlay text"],20.7)
    check(doc.finish()?.text == "One observed sentence","an unrelated overlay on a blank document cannot replace the draft")
    read(["Notes"],22,10)
    read(["Notes","New words"],22.4)
    read(["N0tes","New words"],24.4,2)
    read(["Notes","New words after a pause"],24.9)
    check(doc.finish()?.text == "New words after a pause","idle OCR noise on other rows does not split writing")
    read(["Body"],26,10)
    read(["Body short"],26.3)
    read([],26.5)
    check(doc.finish()?.text == " short","one empty OCR result on an established page is inconclusive")
    check(Page.related("A longer example","A longer\nexample") && !Page.related("Original text","Different page"),
          "continuity tolerates wrapping while rejecting unrelated replacements")
}

@MainActor private func queuedImages(_ root: URL) async throws {
    step("Verified Docs images drain on a focus switch, cancel on pause and stay out of later projects")
    let r = Recorder(options:Options(["--record"]),base:root.appendingPathComponent("delayed-ocr"),simulated:true)
    r.appear()
    r.simulateAccess(true,screen:true)
    let t = Date()
    let image = CGContext(data:nil,width:2,height:2,bitsPerComponent:8,bytesPerRow:0,
                          space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
    func queue(_ offset:Double,_ activity:Double = 0.05) {
        let frame = DocFrame(image:image,time:t.addingTimeInterval(offset),activity:activity,scroll:99)
        r.simulateFrame(frame) { f in
            let delta = f.time.timeIntervalSince(t)
            if delta < 0.1 { return pages(["Private baseline"]) }
            if delta < 0.5 { return pages(["Private baseline partial"]) }
            if delta < 0.8 { return pages(["Private baseline complete."]) }
            return pages(["Private baseline must not appear"])
        }
    }
    r.observe(.document(target))
    queue(0,10); queue(0.3); queue(0.6); queue(3.5,2.9)
    r.changeFocus()
    let key = FieldID(pid:42,field:AXUIElementCreateApplication(42),context:"test")
    r.observe(.field(key,"Slack",snap(""),false),now:t.addingTimeInterval(4))
    r.observe(.field(key,"Slack",snap("another app"),true),now:t.addingTimeInterval(4.2))
    r.changeFocus()
    await r.settleImages()
    check(r.entries.map(\.text) == ["another app"," complete."],"last typing frame wins and preserves chronology across apps")
    check(r.entries.last?.updatedAt == t.addingTimeInterval(0.6),"use capture time, not recognition completion time")
    r.observe(.document(target))
    r.accept(pages(["Private baseline"]),at:t.addingTimeInterval(5),activity:10,scroll:99)
    queue(5.4)
    r.changeFocus()
    r.pause()
    r.start()
    await Task.yield()
    check(r.entries.count == 2,"pause invalidates the last pending image even on an immediate resume")
    r.observe(.document(target))
    r.accept(pages(["Private baseline"]),at:t.addingTimeInterval(5.5),activity:10,scroll:99)
    queue(5.7)
    r.changeFocus()
    r.simulateAccess(true,screen:false)
    r.simulateAccess(true,screen:true)
    await Task.yield()
    check(r.entries.count == 2,"revoking access drops the previous document's late result")
    r.observe(.document(target))
    r.accept(pages(["Private baseline"]),at:t.addingTimeInterval(6),activity:10,scroll:99)
    queue(6.3)
    let file = root.appendingPathComponent("timing.jsonl")
    check(r.finishExport(to:file),"export while recognition is pending")
    await Task.yield()
    let data = try String(contentsOf:file,encoding:.utf8)
    check(r.entries.count == 2 && data.contains(" complete.") && !data.contains("Private baseline") &&
          !data.contains("must not appear") && !data.contains("partial"),"export includes only completed, eligible text")
}

@MainActor private func freeWriting(_ root: URL) async throws {
    step("Free writing, corrections, isolated output previews and error recovery")
    let base = root.appendingPathComponent("free-writing")
    let recorder = Recorder(options:Options(["--diagnose"]),base:base,simulated:true)
    let session = WriteSession(recorder)
    recorder.appear()
    check(recorder.testKind == .free && !recorder.live && recorder.freePreview.isEmpty,"free writing is the initial choice and waits for Start")
    let key = FieldID(pid:72,field:AXUIElementCreateApplication(72),context:"private")
    let before = "Previously visible text. "
    let typo = "Blue kites fly over fourty two trees"
    let fixed = "Blue kites fly over forty two trees."
    for source in [TestSource.codex,.slack] {
        recorder.selectTestSource(source)
        recorder.simulateAccess(true,screen:false)
        recorder.confirmSetup()
        recorder.selectTestKind(.sentence)
        check(recorder.live && recorder.trace?.kind == .free && recorder.testKind == .free,"test choice locked while live")
        let trace = recorder.trace!
        func write(_ s:String,_ t:Double,_ recent:Bool = true) {
            recorder.observe(.field(key,source.rawValue,snap(s),recent),now:trace.start.addingTimeInterval(t))
        }
        write(before,0,false)
        check(recorder.freePreview.isEmpty,"a prefilled draft is not shown")
        write(before + typo,0.1)
        check(recorder.freePreview.map(\.text) == [typo],"arbitrary pending words visible before a checkpoint")
        let id = recorder.freePreview.first?.id
        write(before + fixed,0.3)
        check(recorder.freePreview.map(\.text) == [fixed] && recorder.freePreview.first?.id == id,"autocorrect changes the live draft in place")
        write("",0.4)
        write("Café ☕\nAnother line.",0.6)
        recorder.changeFocus()
        write("",0.8,false)
        write("password=privateCanary",0.9)
        check(recorder.freePreview.map(\.text) == [fixed,"Café ☕\nAnother line."],"sensitive edit, prefill and superseded text stay out")
        recorder.stop()
        check(recorder.freePreview.map(\.text) == [fixed,"Café ☕\nAnother line."] && !recorder.canExport,"final preview contains arbitrary Unicode and no project export")
        let rows = try CaptureTest.load(base:base,source:source)
        let report = DiagnosticReport(rows:rows)
        try check(report.kind == .free && !report.passed && report.replay() == nil && report.verdict == "2 records captured.","no exact scoring or replay for arbitrary text")
        check(!report.text.contains("29/29") && !report.text.contains("Unmatched") && !report.text.contains("Blue"),"offline summary has no fixture scoring")
        let log = try String(contentsOf:CaptureTest.folder(base).appendingPathComponent(source.logName),encoding:.utf8)
        check(["fourty","forty","Blue","Café","Previously","privateCanary","directPrefix","fixture","outputStart"].allSatisfy { !log.contains($0) },"no free text in chat logs")
        if source == .codex { try render(recorder,"free-chat") }
        recorder.configure()
        check(recorder.freePreview.isEmpty && trace.previewEntries.isEmpty,"Test again clears the previous preview")
    }
    recorder.selectTestSource(.docs)
    recorder.simulateAccess(true,screen:true)
    try render(recorder,"free-setup")
    recorder.confirmSetup()
    let docs = recorder.trace!
    let t = docs.start
    recorder.observe(.document(target))
    recorder.accept(pages([before]),at:t,activity:4,scroll:20)
    recorder.accept(pages([before,typo]),at:t.addingTimeInterval(0.2),activity:0.1,scroll:20)
    check(recorder.freePreview.map(\.text) == [typo],"Docs previews the new line only")
    try render(recorder,"free-live")
    let image = CGContext(data:nil,width:64,height:48,bitsPerComponent:8,bytesPerRow:0,
                          space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
    let error = NSError(domain:VNErrorDomain,code:9,userInfo:[NSLocalizedDescriptionKey:"privateCanary"])
    var attempts = 0
    let ok = LocalVision.read(image) { bitmap, level in
        attempts += 1
        if level == .accurate { throw error }
        check(bitmap !== image && bitmap.width == image.width && bitmap.height == image.height && bitmap.bitsPerComponent == 8,"fallback uses the same crop in an independent bitmap")
        return pages([before,fixed])
    }
    check(attempts == 2 && ok.retriedAfter == OCRIssue(.vision,code:9) && ok.failure == nil,"one retry recovers a failed frame")
    attempts = 0
    let failed = LocalVision.read(image) { _,_ in attempts += 1; throw error }
    check(attempts == 2 && failed.page == nil && failed.failure == OCRIssue(.vision,code:9),"a repeated error is reported after exactly one retry")
    attempts = 0
    let oversized = LocalVision.read(image) { _,_ in attempts += 1; throw CocoaError(.fileReadTooLarge) }
    let cancelled = LocalVision.read(image) { _,_ in attempts += 1; throw CancellationError() }
    let empty = LocalVision.read(image) { _,_ in attempts += 1; return pages([]) }
    check(attempts == 3 && oversized.failure?.category == .pageLimit && cancelled.failure?.category == .cancelled && empty.page?.lines.isEmpty == true,"no retry on oversized, cancelled or blank frames")
    let cancelledByVision = LocalVision.read(image) { _,_ in throw NSError(domain:VNErrorDomain,code:VNErrorCode.requestCancelled.rawValue) }
    let outOfMemory = LocalVision.read(image) { _,_ in throw NSError(domain:VNErrorDomain,code:VNErrorCode.outOfMemory.rawValue) }
    check(cancelledByVision.failure?.category == .cancelled && cancelledByVision.retriedAfter == nil &&
          outOfMemory.failure?.category == .vision && outOfMemory.retriedAfter == nil,"cancelled or memory-limited requests do not allocate another bitmap")
    let uncertain = LocalVision.read(image) { _,level in
        if level == .accurate { throw error }
        return pages([])
    }
    check(uncertain.failure?.category == .emptyRetry && uncertain.page == nil,"a blank retry cannot erase confirmed writing")
    for (i,result) in [ok,failed].enumerated() {
        let frame = DocFrame(image:image,time:t.addingTimeInterval(0.45+Double(i)*0.25),activity:0.1,scroll:20)
        recorder.simulateRecognition(frame,result:result)
        await recorder.settleImages()
    }
    recorder.stop()
    check(recorder.freePreview.map(\.text) == [fixed],"last confirmed Docs edit survives a recognition failure")
    let docsReport = DiagnosticReport(rows:try CaptureTest.load(base:base,source:.docs))
    check(docsReport.text.contains("OCR retries 2  ·  Recovered 1") && docsReport.text.contains("OCR failures 1") &&
          docsReport.text.contains("Vision (9)"),"distinguish retries, recovered frames and failure category")
    let docLog = try String(contentsOf:CaptureTest.folder(base).appendingPathComponent(TestSource.docs.logName),encoding:.utf8)
    check(["privateCanary","Previously","Blue","trees","recognizedPrefix","fixture"].allSatisfy { !docLog.contains($0) },"no OCR text or exception strings on disk")
    try render(recorder,"free-docs")
    session.navigate()
    check(!session.current.diagnosticMode && docs.previewEntries.isEmpty && !session.current.live,"Back to app clears free writing and never starts a project")
    session.navigate()
    let again = session.current
    again.simulateAccess(true,screen:false)
    again.confirmSetup()
    let log = again.trace!
    let entry = Entry(id:UUID(),source:again.diagnosticSource.rawValue,method:.field,startedAt:t,updatedAt:t,fragments:[typo])
    let replacement = Entry(id:entry.id,source:entry.source,method:.field,startedAt:t,updatedAt:t,fragments:[fixed])
    log.output(entry); log.output(replacement)
    check(again.freePreview.map(\.text) == [fixed],"updated checkpoints replace a prior draft")
    log.remove(entry.id)
    check(again.freePreview.isEmpty,"deletion removes a checkpoint from the preview")
    log.output(entry)
    again.interruption(.sleep,began:true)
    check(log.previewEntries.isEmpty && !again.live && again.freePreview.isEmpty,"a suspended session cannot expose prior edits")
    check(!FileManager.default.fileExists(atPath:base.appendingPathComponent("Current.json").path),"free writing stays out of the project")
}

@MainActor private func diagnostics(_ root: URL) throws {
    step("Local diagnostics, observed AX decisions, export replay and project isolation")
    let base = root.appendingPathComponent("probe")
    let project = try ProjectStore(root:base)
    var paused = Project(policy:Policy())
    paused.mode = .paused
    try project.write(paused)
    let existing = try project.vault(for:paused)
    let sentinel = Entry(id:UUID(),source:"Slack",method:.field,startedAt:Date(),updatedAt:Date(),fragments:["Never touch me"])
    try existing.put(sentinel)
    let pending = PendingSetup(projectID:paused.id,policy:Policy(),openAtLogin:true,includeEstimates:true,requireGrants:true,requestOnInstall:true)
    try project.savePending(pending)
    let manifest = base.appendingPathComponent("Current.json")
    let settings = base.appendingPathComponent("PendingSetup.json")
    let before = try Data(contentsOf:manifest), beforeSettings = try Data(contentsOf:settings)
    let opts = Options(["--reinstall","--show","--diagnose"])
    check(opts.diagnose && opts.foreground && opts.error == nil && !opts.record,"diagnostic launch options")
    check(Options(["--diagnose","--record"]).error != nil,"no silent launch option")
    let r = Recorder(options:Options(["--diagnose"]),base:base,simulated:true)
    check(r.diagnosticMode && r.configuring && r.project == nil && r.entries.isEmpty && !r.live,"no project loaded")
    check(r.policy == TestSource.codex.policy && !r.policy.needsScreen && r.policy.tools.isEmpty && !r.policy.useEvents,"only the local Codex composer")
    r.appear()
    r.confirmSetup()
    check(r.trace == nil && !r.live,"require a grant and explicit start")
    r.selectTestKind(.sentence)
    r.simulateAccess(true,screen:false)
    try render(r,"test-setup")
    r.confirmSetup()
    check(r.live && r.trace != nil && !r.configuring && !r.canExport,"separate diagnostic sink")
    r.selectTestSource(.docs)
    check(r.diagnosticSource == .codex,"cannot expand scope while testing")
    try render(r,"test-running")
    let value = FixtureValue.phrase
    let dir = CaptureTest.folder(base)
    var file: URL { dir.appendingPathComponent(r.diagnosticSource.logName) }
    let fm = FileManager.default
    func mode(_ url:URL) throws -> Int { (try fm.attributesOfItem(atPath:url.path)[.posixPermissions] as? Int) ?? 0 }
    try check(mode(dir) == 0o700 && mode(file) == 0o600,"private directory and log")
    let id = FieldID(pid:23,field:AXUIElementCreateApplication(23),context:"private-editor-title")
    func time(_ s:Double) -> Date { r.trace!.start.addingTimeInterval(s) }
    func read(_ s:String, _ at:Double, _ recent:Bool = true, _ meta:ProbeRow? = nil) {
        r.observe(.field(id,r.diagnosticSource.rawValue,snap(s),recent),now:time(at),input:meta)
    }
    func result() throws -> DiagnosticReport { DiagnosticReport(rows:try CaptureTest.load(base:base,source:r.diagnosticSource)) }
    func again(_ source:TestSource = .codex) {
        r.configure()
        r.selectTestSource(source)
        r.simulateAccess(true,screen:source == .docs)
        r.confirmSetup()
        check(r.live && r.diagnosticSource == source && r.trace?.rows.count == 1,"new run replaces only the previous test")
    }
    read("",0,false)
    read("Bl",0.1,false,ProbeRow(event:.field,trigger:.notification,path:.direct,readMS:19,ageMS:901,reportedCount:1,directCount:2,directPrefix:2))
    read("Blue",0.2,true,ProbeRow(event:.field,trigger:.retry,path:.range,fallbackCaret:true))
    r.observe(.unavailable(23,"untrusted text"),now:time(0.3),input:ProbeRow(event:.unreadable,failure:.noValue))
    read("Blue kites fly",0.4)
    read(value,0.6,true,ProbeRow(event:.field,trigger:.poll,path:.direct,reportedCount:value.count,directCount:value.count,directPrefix:value.count))
    try check(result().text.contains("provisional"),"streaming report")
    read("",0.8)
    r.stop()
    try render(r,"test-result")
    let report = try result()
    check(!r.live && r.trace?.finished == true && report.exact && report.peak == value.count,"one exact candidate at save")
    check(report.text.contains("Recovered 1") && report.text.contains("noValue 1") &&
          report.text.contains("AX length disagreements 1") && report.text.contains("Estimated carets 1"),"instrumentation counters")
    let events = report.rows.map(\.event)
    check(events.firstIndex(of:.output)! > events.lastIndex(of:.field)!,"read is logged before the checkpoint it caused")
    check(report.preview.map(\.value) == [value.debugDescription,value.debugDescription],"preview distinguishes seen text from the single matching record")
    let run = try report.replay()
    check(run?.exact == true && run?.inputCount == 6 && run?.partial == false && run?.exportCount == 1,"replay real retry path through isolated JSONL export")
    try check(result().rows.count == report.rows.count,"replaying does not change measurements")
    let data = try String(contentsOf:file,encoding:.utf8)
    check(!data.contains("Blue") && !data.contains("untrusted") && !data.contains("private-editor-title"),"no draft, field identifier or OS message")
    check(r.project == nil && r.entries.isEmpty && !r.login.activeInTests,"no local project or login item created")
    let legacy = dir.appendingPathComponent(CaptureTest.legacyName)
    try fm.moveItem(at:file,to:legacy)
    check(CaptureTest.reports(base:base).first?.exact == true && fm.fileExists(atPath:legacy.path),"0.6.0 single log can be inspected without changing it")
    again(.slack)
    r.stop()
    let codex = dir.appendingPathComponent(TestSource.codex.logName)
    try check(!fm.fileExists(atPath:legacy.path) && String(contentsOf:codex,encoding:.utf8) == data &&
              CaptureTest.reports(base:base).count == 2,"first Slack test leaves previous Codex evidence intact")
    again()
    read("",0)
    read("Blue",0.1)
    read(value,0.8,false)
    r.stop()
    let rejected = try result()
    let denied = try rejected.replay()
    check(rejected.peak == value.count && !rejected.exact && rejected.text.contains("activity unconfirmed"),"distinguish exposed but rejected")
    check(denied?.exact == false && denied?.completeInput == true && denied?.exportCount == 1,"replay preserves activity rejection")
    check(denied?.fragments == [["Blue"]],"replay shows the actual surviving fragment")
    check(rejected.preview.map(\.value) == [value.debugDescription,"Blue".debugDescription],"preview does not fill an incomplete record from the best read")
    again()
    read("",0,false); read(String(value.prefix(21)),0.1)
    read(String(value.prefix(22)),0.2,false); read(String(value.prefix(23)),0.31,false)
    try check(result().preview.last?.value == "Pending","preview does not claim a draft before a checkpoint")
    try render(r,"test-partial")
    read(String(value.prefix(24)),0.61); read(value,0.76); read("",0.88)
    r.stop()
    let split = try result()
    check(!split.passed && split.preview.map(\.value) == [value.debugDescription,"Blue kites fly over 4".debugDescription,"trees.".debugDescription],
          "verified prefix and suffix shown separately with missing characters absent")
    check(split.text.contains("Record 2 · \"trees.\""),"offline report previews verified pieces")
    let encoded = try String(contentsOf:file,encoding:.utf8)
    check(!encoded.contains("Blue") && !encoded.contains("trees."),"verified preview stores only match positions and lengths")
    try render(r,"test-split")
    let missing = DiagnosticReport(rows:split.rows.map { row in
        var item = row
        item.outputStart = nil
        return item
    })
    check(missing.preview.last?.value == "6 characters · text unavailable","an older length is never a basis for guessing")
    let edited = DiagnosticReport(rows:[ProbeRow(event:.output,length:6,outputID:1,outputStart:Int.max),
                                      ProbeRow(event:.output,length:Int.max,outputID:2,outputStart:3),
                                      ProbeRow(event:.output,length:6,outputID:3,outputStart:23),
                                      ProbeRow(event:.removed,outputID:3),ProbeRow(event:.stop)])
    check(edited.preview.count == 3 && edited.preview.dropFirst().allSatisfy { $0.value.contains("unavailable") },
          "ignore invalid offsets and removed records")
    again()
    let window = AXUIElementCreateApplication(45)
    let composer = ComposerLocation(window:window,role:"AXTextArea",identifier:"private-id",bounds:CGRect(x:7,y:9,width:300,height:40))
    for (n,text) in ["","Bl","Blue",value].enumerated() {
        let key = FieldID(pid:45,field:AXUIElementCreateApplication(pid_t(n+1)),context:"private-context",composer:composer)
        r.observe(.field(key,Policy.chatName,snap(text),true),now:time(Double(n)*0.1))
    }
    r.stop()
    let rebound = try result()
    let redrawn = try rebound.replay()
    check(rebound.text.contains("Continued drafts 3") && rebound.exact,"recognized three redraws of one composer")
    check(redrawn?.exact == true && redrawn?.partial == false && redrawn?.inputCount == 4,"replay preserves verified element changes")
    try check(!String(contentsOf:file,encoding:.utf8).contains("private-"),"no geometry, title or identifiers serialized")
    again(.slack)
    read("\n",0)
    read("Blue kites\n",0.3)
    r.changeFocus()
    r.stop()
    let clipped = try result()
    let fragment = try clipped.replay()
    check(clipped.peak == 10 && !clipped.exact && fragment?.completeInput == false && fragment?.exact == false,"missing tail is never synthesized")
    check(fragment?.emptyStart == true && fragment?.exportCount == 1,"preserve observed paragraph marker")
    again()
    read("",0)
    read("Blue",0.1)
    read("Unrelated composer text",0.2)
    read(value,0.3)
    read("password=do-not-store",0.4)
    r.observe(.idle("private app"),now:time(0.5))
    r.interruption(.sleep,began:true)
    r.interruption(.sleep,began:false)
    check(!r.live && r.trace?.finished == true,"no resume after sleep")
    let scrubbed = try String(contentsOf:file,encoding:.utf8)
    check(["password","private","Unrelated","do-not-store","Blue"].allSatisfy { !scrubbed.contains($0) },"nonmatching and blocked input stays off disk")
    let skipped = try result().replay()
    check(skipped?.partial == true && skipped?.completeInput == false && skipped?.inputCount == 2,"stop at first unknown snapshot")
    again()
    read("Unrelated prior text",0)
    read("",0.2)
    read(value,0.4)
    read("",0.6)
    read("",0.8)
    r.stop()
    let retry = try result().replay()
    check(retry?.partial == true && retry?.emptyStart == true && retry?.exact == true,"replay can begin from a real clear after unknown content")
    again()
    read(value,0)
    r.tick(now:time(CaptureTest.limit + 1))
    check(!r.live && r.trace?.finished == true,"three minute timer ends the test")
    let late = try result().replay()
    check(late?.emptyStart == false && late?.exportCount == 0 && late?.exact == false,"never invent an empty baseline")
    again()
    r.observe(.unavailable(23,"arbitrary"),now:time(0.2))
    r.stop()
    try check(result().replay() == nil && result().text.contains("No readable samples"),"failed reads cannot be replayed")
    r.configure()
    r.selectTestSource(.docs)
    r.simulateAccess(true,screen:true,test:.checking)
    r.confirmSetup()
    check(!r.live && !r.mayStart,"Docs requires a completed image check")
    r.simulateAccess(true,screen:true)
    r.confirmSetup()
    r.observe(.document(target))
    r.accept(pages([]),at:time(0.1),activity:4,scroll:20)
    r.accept(pages([value]),at:time(0.3),activity:0.1,scroll:20)
    r.changeFocus()
    r.observe(.document(target))
    r.accept(pages(["Unrelated document notes"]),at:time(0.8),activity:0.1,scroll:20)
    r.closeForExit()
    let vision = try result()
    try check(vision.exact && vision.peak == value.count && vision.replay() == nil,"Docs exposes phrase matches, never replays images")
    check(vision.preview.map(\.value) == [value.debugDescription,value.debugDescription],"OCR preview matches only test text")
    let bytes = try String(contentsOf:file,encoding:.utf8)
    check(!bytes.contains("Unrelated") && !bytes.contains("private-doc") && !bytes.contains("Blue"),"no OCR or document content in logs")
    try check(before == Data(contentsOf:manifest) && beforeSettings == Data(contentsOf:settings) &&
        existing.all().map(\.text) == ["Never touch me"],"real project, choices and entries untouched")
    check(!fm.fileExists(atPath:dir.appendingPathComponent("Current.json").path) &&
          !fm.fileExists(atPath:dir.appendingPathComponent("Entries").path),"no alternate project recording")
    let savedTests = CaptureTest.reports(base:base)
    check(savedTests.map { $0.rows.first?.source } == [.codex,.slack,.docs],"all three sources remain independently available")
    check(savedTests.count == 3 && savedTests[1].peak == 10 && savedTests[2].exact && savedTests[0].peak == 0,"reports are per-source and only the latest for each")
    check((try? CaptureTest.load(base:base,source:.slack))?.first?.source == .slack,"load one selected source")
    try append(Data("{\"event\":".utf8),to:file)
    try check(result().rows.count == vision.rows.count,"partial final line safely ignored")
    try fm.setAttributes([.posixPermissions:0o644],ofItemAtPath:file.path)
    check((try? result()) == nil,"refuse nonprivate trace")
    try fm.removeItem(at:file)
    try fm.createSymbolicLink(at:file,withDestinationURL:manifest)
    check((try? result()) == nil,"refuse symlink on reads")
    again(.docs)
    for _ in 0...CaptureTest.capacity { r.trace?.add(ProbeRow(event:.unreadable)) }
    r.tick()
    try check(!r.live && result().rows.count == CaptureTest.capacity && result().rows.last?.event == .stop,"event limit includes final stop")
    try check(before == Data(contentsOf:manifest),"test replacement did not follow symlink")
    check(FixtureValue("BlueX") == nil && FixtureValue("Blue\r\n")?.value == "Blue\r\n","only exact prefixes and known markers")
    let normal = Recorder(options:Options(),base:base,simulated:true)
    check(!normal.diagnosticMode && normal.trace == nil && normal.project?.mode == .paused,"normal run unaffected")
}

@MainActor private func testNavigation(_ root: URL) async throws {
    step("Open tests from the app after a system relaunch, then return to the paused project")
    let base = root.appendingPathComponent("navigation")
    let store = try ProjectStore(root:base)
    let docSettings = try ProjectStore(root:CaptureTest.folder(base))
    let manifest = base.appendingPathComponent("Current.json")
    func launch(_ flags:[String]) -> WriteSession {
        let model = Recorder(options:Options(flags),base:base,simulated:true)
        let session = WriteSession(model)
        model.appear()
        return session
    }

    let setup = launch(["--show"])
    let initial = setup.current
    initial.policy.apps.removeValue(forKey:"com.apple.Notes")
    initial.includeEstimates = false
    let selected = initial.policy
    check(initial.navigationTitle == "Test capture" && initial.canNavigate,"test button on first setup")
    setup.navigate()
    check(setup.current.diagnosticMode && setup.current.configuring && !setup.current.live,"opening tests does not start one")
    check(store.pending(for:nil)?.policy == selected && !FileManager.default.fileExists(atPath:manifest.path),
          "visiting tests saves only pending setup on first run")
    setup.navigate()
    check(setup.current === initial && initial.policy == selected && !initial.includeEstimates && !initial.live,
          "back to unconfirmed choices")
    initial.simulateAccess(true,screen:true)
    initial.openAtLogin = true
    initial.confirmSetup()
    let committed = initial.policy
    let id = initial.project?.id
    let field = FieldID(pid:96,field:AXUIElementCreateApplication(96),context:"ordinary")
    initial.observe(.field(field,"Slack",snap(""),false))
    initial.observe(.field(field,"Slack",snap("Project draft"),true))
    check(initial.live && initial.navigationTitle == "Pause & test","live action announces pause")
    setup.navigate()
    check(initial.mode == .paused && initial.entries.map(\.text) == ["Project draft"],"pause commits the pending field")
    try check(store.load()?.mode == .paused && store.load()?.openAtLogin == true,"pause is durable and preserves login preference")
    check(setup.current.diagnosticMode && setup.current.entries.isEmpty && !setup.current.canExport,"separate recorder with no project access")
    setup.navigate()
    check(setup.current === initial && !initial.live && initial.navigationTitle == "Test capture","return never resumes a paused project")
    try render(initial,"navigation-paused")

    // The app can have two different pending setups when macOS drops the
    // --diagnose argument. Nothing in one should overwrite the other.
    initial.configure()
    initial.policy.domains = ["example.org"]
    let unconfirmed = initial.policy
    setup.navigate()
    let docs = setup.current
    docs.simulateAccess(true,screen:false)
    docs.selectTestKind(.sentence)
    docs.selectTestSource(.docs)
    docs.requestAccess(screen:true)
    check(docSettings.pending(for:nil)?.policy == TestSource.docs.policy,"test persists the chosen source before the prompt")
    try check(store.pending(for:store.load())?.policy == unconfirmed,"the project draft is independent")
    let saved = try Data(contentsOf:manifest)
    docs.closeForExit()

    let reopened = launch([])
    let main = reopened.current
    check(!main.diagnosticMode && main.configuring && main.canNavigate && main.policy == unconfirmed,
          "macOS relaunch without arguments can open tests from regular setup")
    reopened.navigate()
    let test = reopened.current
    await test.settleInstallRefresh()
    check(test.diagnosticSource == .docs && test.policy == TestSource.docs.policy && test.testKind == .sentence && test.trace == nil &&
          test.simulatedResets.isEmpty && !test.live,"restore Docs without starting a test or resetting access")
    test.simulateAccess(true,screen:false)
    test.confirmSetup()
    check(!test.live,"a saved source never substitutes for a grant")
    test.simulateAccess(true,screen:true,test:.checking)
    test.confirmSetup()
    check(!test.live,"wait for the startup check")
    test.simulateAccess(true,screen:true)
    check(test.mayStart && test.navigationTitle == "Back to app","test ready after system restart")
    try render(test,"navigation-docs")
    test.confirmSetup()
    reopened.navigate()
    check(reopened.current === test && test.live && !test.canNavigate,"stop a running test before leaving")
    let t = test.trace!.start
    test.observe(.document(target))
    test.accept(pages([]),at:t.addingTimeInterval(0.1),activity:5,scroll:99)
    test.accept(pages([FixtureValue.phrase]),at:t.addingTimeInterval(0.4),activity:0.1,scroll:99)
    test.stop()
    check(CaptureTest.reports(base:base).first?.passed == true && test.canNavigate,"finish the Docs test after a bare relaunch")
    reopened.navigate()
    try check(reopened.current === main && main.configuring && main.policy == unconfirmed &&
          main.project?.id == id && main.mode == .paused && Data(contentsOf:manifest) == saved,
          "return preserves unconfirmed setup and leaves the paused manifest untouched")
    check(main.entries.map(\.text) == ["Project draft"] && main.excluded.isEmpty,"no test output in project")
    main.cancelSetup()
    check(!main.live && main.mode == .paused,"cancel after a test leaves the original project paused")
    check(main.policy == committed,"cancel restores the confirmed sources including the session event setting")
    main.interruption(.sleep,began:true)
    reopened.navigate()
    check(reopened.current === main && !main.canNavigate,"suspension blocks switching")
    main.interruption(.sleep,began:false)
    reopened.navigate()
    reopened.current.selectTestSource(.slack)
    reopened.current.restartForPermissions()
    let pending = reopened.current
    reopened.navigate()
    check(reopened.current === pending && pending.restarting,"a restart cannot race navigation")

    let direct = launch(["--show","--diagnose"])
    check(direct.current.diagnosticSource == .slack && !direct.current.live,"app-initiated restart restores test setup directly")
    direct.navigate()
    check(!direct.current.diagnosticMode && direct.current.project?.id == id && !direct.current.live,
          "standalone test can return to project without a second launcher invocation")
    direct.current.start()
    direct.current.configure()
    direct.navigate()
    direct.navigate()
    direct.current.cancelSetup()
    check(!direct.current.live && direct.current.mode == .paused,"no delayed resume via Cancel after switching from configuration")
}

@MainActor private func laterScreenAccess(_ root: URL) async throws {
    step("Chat-only reinstall, permission relaunch, Test again, then Docs with missing or working access")
    func instance(_ name: String, _ flags: [String] = ["--reinstall","--diagnose"]) -> Recorder {
        Recorder(options:Options(flags),base:root.appendingPathComponent("late-screen-" + name),simulated:true)
    }
    let initial = instance("switch")
    initial.appear()
    await initial.settleInstallRefresh()
    check(initial.restarting && initial.simulatedResets == [.accessibility],"chat reinstall never touches Screen Recording")
    let chat = instance("switch",["--show","--diagnose"])
    chat.simulateAccess(true,screen:false)
    chat.appear()
    await chat.settleInstallRefresh()
    check(chat.simulatedResets.isEmpty && chat.mayStart && chat.diagnosticSource == .codex,"relaunch can start the approved Codex test")
    chat.confirmSetup()
    chat.stop()
    chat.configure()
    chat.selectTestSource(.slack)
    chat.confirmSetup()
    chat.stop()
    chat.configure()
    check(!chat.live && chat.simulatedResets.isEmpty,"Codex and Slack tests leave screen access untouched")
    chat.selectTestSource(.docs)
    chat.sourceSelectionChanged()
    check(chat.refreshingAccess && !chat.mayStart,"lock Start during the deferred permission refresh")
    await chat.settleInstallRefresh()
    check(chat.simulatedResets == [.screen] && chat.restarting && !chat.live,"selecting Docs refreshes only missing Screen Recording once")
    let reopened = instance("switch",["--show","--diagnose"])
    reopened.simulateAccess(true,screen:false)
    reopened.appear()
    await reopened.settleInstallRefresh()
    check(!reopened.mayStart && reopened.diagnosticSource == .docs && reopened.simulatedResets.isEmpty,
          "after the refresh, return to Docs and still require approval")
    reopened.selectTestSource(.slack)
    reopened.selectTestSource(.docs)
    await reopened.settleInstallRefresh()
    check(reopened.simulatedResets.isEmpty,"source changes cannot repeat a completed refresh")
    reopened.simulateAccess(true,screen:true,test:.checking)
    reopened.confirmSetup()
    check(!reopened.live,"the window test is required after approval")
    reopened.simulateAccess(true,screen:true)
    reopened.confirmSetup()
    check(reopened.live && reopened.trace?.source == .docs && !reopened.activeProject,"test starts only when both checks pass")
    reopened.stop()
    for (label,allowed) in [("granted",true),("missing",false)] {
        let r = instance(label)
        r.simulateAccess(true,screen:allowed)
        r.appear()
        await r.settleInstallRefresh()
        r.selectTestSource(.docs)
        r.simulateAccess(true,screen:allowed)
        await r.settleInstallRefresh()
        check(r.simulatedResets == (allowed ? [] : [.screen]),"check actual Screen Recording state on selecting Docs")
        check(r.restarting != allowed && r.mayStart == allowed,"preserve working grants and require reapproval after a reset")
    }
    let quick = instance("just-approved")
    quick.simulateAccess(true,screen:false)
    quick.appear()
    quick.selectTestSource(.docs)
    quick.simulateAccess(true,screen:true)
    await quick.settleInstallRefresh()
    check(quick.simulatedResets.isEmpty && !quick.restarting && quick.mayStart,"an intervening screen grant cancels the reset")
    let failure = instance("failed")
    failure.simulatedResetFailures = [.screen]
    failure.simulateAccess(true,screen:false)
    failure.appear()
    failure.selectTestSource(.docs)
    await failure.settleInstallRefresh()
    failure.selectTestSource(.codex)
    failure.selectTestSource(.docs)
    await failure.settleInstallRefresh()
    check(failure.showRecovery && !failure.restarting && failure.simulatedResets == [.screen],"failed late reset offers recovery without looping")
    let fresh = instance("fresh",["--installed","--diagnose"])
    fresh.simulateAccess(true,screen:false)
    fresh.appear()
    fresh.selectTestSource(.docs)
    await fresh.settleInstallRefresh()
    check(fresh.simulatedResets.isEmpty && !fresh.mayStart,"first install asks normally")
    let regular = instance("project",["--reinstall","--no-vision"])
    regular.simulateAccess(true,screen:false)
    regular.appear()
    regular.policy.vision = true
    regular.sourceSelectionChanged()
    await regular.settleInstallRefresh()
    check(regular.simulatedResets == [.screen] && !regular.live,"late OCR selection during normal reinstall also refreshes missing access")
}

@MainActor private func activityBursts(_ root: URL) throws {
    step("Consecutive activity delays with independent confirmation, expiry and edit boundaries")
    for source in [TestSource.slack, .codex] {
        let dir = root.appendingPathComponent("bursts-" + source.rawValue)
        let r = Recorder(options:Options(["--diagnose"]),base:dir,simulated:true)
        r.appear()
        r.selectTestKind(.sentence)
        r.selectTestSource(source)
        r.simulateAccess(true,screen:false)
        r.confirmSetup()
        let t = r.trace!.start
        let key = FieldID(pid:91,field:AXUIElementCreateApplication(91),context:"fixture")
        let phrase = FixtureValue.phrase
        func give(_ text:String,_ time:Double,_ recent:Bool) {
            r.observe(.field(key,source.rawValue,snap(text),recent),now:t.addingTimeInterval(time))
        }
        give("\n",0,false)
        for i in 1...phrase.count {
            let text = String(phrase.prefix(i))
            let inactive = [1,4,5,10,14,15,19,20,25,28].contains(i)
            give(text,Double(i)*0.1,!inactive)
            if i == 5 || i == 20 { give(text,Double(i)*0.1+0.02,true) }
        }
        give("",3.1,false)
        r.stop()
        let report = DiagnosticReport(rows:try CaptureTest.load(base:dir,source:source))
        let run = try report.replay()
        check(report.exact && run?.exact == true && run?.exportCount == 1 && run?.partial == false,
              "one exact record after multiple short bursts in \(source.rawValue)")
        check(!report.rows.contains { $0.outcome == .rejected },"no false split within a confirmed prefix")
        check(report.rows.filter { $0.retryResumed == true }.count == 7,"each interrupted burst waits for a later eligible edit")
    }
    let r = Recorder(options:Options(["--record"]),base:root.appendingPathComponent("limits"),simulated:true)
    r.appear()
    let key = FieldID(pid:92,field:AXUIElementCreateApplication(92),context:"fixture")
    let origin = Date()
    func read(_ s: String,_ t: Double,_ active: Bool) {
        r.observe(.field(key,"Slack",snap(s),active),now:origin.addingTimeInterval(t))
    }
    read("",0,false); read("Left",0.1,true); read("Left1",0.2,false); read("Left12",0.3,false); read("Left12",0.4,true)
    r.changeFocus()
    check(r.entries.map(\.text) == ["Left"],"repeating the extended value cannot confirm it")
    read("",1,false); read("Start",1.1,true); read("Start1",1.2,false); read("Start12",1.5,false); read("Start123",1.6,true)
    r.changeFocus()
    check(r.entries.prefix(2).map(\.text) == ["3","Start"],"the deadline never slides on a second inactive addition")
    read("",2,false); read("OK",2.1,true); read("OK12",2.2,false); read("OK1234",2.3,false); read("OK12345",2.4,true)
    r.changeFocus()
    check(r.entries.prefix(2).map(\.text) == ["5","OK"],"total unconfirmed growth stays capped at three UTF-16 units")
    read("",3,false); read("Begin",3.1,true); read("Begina",3.2,false); read("Beginab",3.3,false); read("",3.4,true)
    r.stop()
    check(r.entries.first?.text == "Begin","a clear cannot validate pending text")
}

@MainActor private func delayedChatSignal(_ root: URL) throws {
    step("Activity returns between chat edits while the field is unchanged")
    let key = FieldID(pid:95,field:AXUIElementCreateApplication(95),context:"chat")
    let origin = Date()
    for source in [Policy.chatName,"Slack"] {
        let r = Recorder(options:Options(["--record"]),base:root.appendingPathComponent("signal-" + source),simulated:true)
        r.appear()
        func send(_ text:String,_ at:Double,_ recent:Bool) {
            r.observe(.field(key,source,snap(text),recent),now:origin.addingTimeInterval(at))
        }
        // Two additions arrive before the activity update. Two polls see
        // the update before the next character arrives 407 ms after the first.
        func episode(_ at:Double,_ prefix:String,_ wait:Double, signal:Bool = true) {
            send("\n",at,false)
            send(prefix,at + 0.1,true)
            send(prefix + "7",at + 0.2,false)
            send(prefix + "7 ",at + 0.309,false)
            send(prefix + "7 ",at + 0.406,signal)
            send(prefix + "7 ",at + 0.538,signal)
            send(prefix + "7 k",at + 0.2 + wait,true)
            send(prefix + "7 km.",at + 0.2 + wait + 0.1,true)
            send("\n",at + 0.2 + wait + 0.2,true)
            r.changeFocus()
        }
        episode(0,"Distance 1",0.407)
        check(r.entries.map(\.text) == ["Distance 17 km."],"\(source) keeps a delayed number and space in the draft")
        check(r.entries.first?.edit?.interruption == nil,"a confirmed draft has no gaps")
        episode(2,"Limit 2",0.407,signal:false)
        check(r.entries.prefix(2).map(\.text) == ["km.","Limit 2"],"no late recovery without a renewed signal")
        episode(4,"Late 3",0.61)
        check(r.entries.prefix(2).map(\.text) == ["km.","Late 3"],"repeated polls never extend the original hard limit")
        send("",6,false); send("Old",6.1,true); send("Oldx",6.2,false)
        send("Oldx",6.4,true); send("Oldx",6.61,true); r.changeFocus()
        check(r.entries.first?.text == "Old" && r.entries.first?.edit?.interruption == .activity,
              "a recovered signal alone cannot authorize a change")
        send("",7,false); send("Desk",7.1,true); send("Desks",7.2,false)
        send("Desks",7.4,true); send("Deskso",7.48,false); send("Deskson",7.61,true)
        r.stop()
        check(!r.entries.contains { $0.text == "Deskson" },"an activity update applies only to the observed pending value")
    }
}

@MainActor private func composerCorrections(_ root: URL) throws {
    step("New chat starts over a nonempty field, delayed backspaces, private baselines and retries")
    let clock = Date()
    let key = FieldID(pid:93,field:AXUIElementCreateApplication(93),context:"fixture")
    let other = FieldID(pid:93,field:AXUIElementCreateApplication(94),context:"other")
    let text = FixtureValue.phrase
    let old = "Earlier draft only"
    func enter(_ r: Recorder, _ source: String, _ s: String, _ t: Double, _ recent: Bool,
               _ element: FieldID? = nil, _ pos: Int? = nil, _ length: Int = 0) {
        let at = (r.trace?.start ?? clock).addingTimeInterval(t)
        r.observe(.field(element ?? key,source,snap(s,pos,length),recent),now:at)
    }
    func script(_ r: Recorder, _ name: String) {
        // Synthetic changing editor values. The first two and one of the
        // backspaces arrive before the activity signal advances.
        enter(r,name,old,0,false)
        enter(r,name,"B",0.1,false)
        enter(r,name,"B",0.2,false)
        enter(r,name,"Bl",0.34,false)
        enter(r,name,"Bl",0.4,true)
        enter(r,name,"Blqq",0.47,true)
        enter(r,name,"Blqq",1.25,true)
        enter(r,name,"Blq",1.30,false)
        enter(r,name,"Blq",1.36,false)
        enter(r,name,"Bl",1.46,true)
        enter(r,name,"Blu",1.56,true)
        enter(r,name,"Blue",1.68,true)
        enter(r,name,"Blue ",1.80,false)
        enter(r,name,"Blue ki",1.90,true)
        enter(r,name,text,2.10,true)
        enter(r,name,"\n",2.2,false)
    }
    for source in [TestSource.codex,.slack] {
        let folder = root.appendingPathComponent("corrections-" + source.rawValue)
        let user = Recorder(options:Options(["--record","--no-vision","--no-prompts"]),base:folder,simulated:true)
        user.appear()
        script(user,source.rawValue)
        user.stop()
        check(user.entries.map(\.text) == [text] && user.exportRecords.first?.kind == .draft,
              "single final draft after replacing an initial value and correcting an early typo")
        check(user.entries.first?.edit?.basis == .replacement && user.entries.first?.edit?.end == .cleared &&
              user.entries.first?.edit?.interruption == nil,"replacement has its own evidence and a real boundary")
        let out = root.appendingPathComponent(source.rawValue + "-corrected.jsonl")
        check(user.finishExport(to:out),"replacement survives export")
        let json = try String(contentsOf:out,encoding:.utf8)
        check(json.contains(text) && json.contains("composer_replacement") && !json.contains(old) &&
              !json.contains("Blq") && json.contains("\"hasGaps\":false"),"no previous text, abandoned typo or false gap")
        if source == .codex, let draft = user.entries.first {
            var pairs = PromptPairs()
            let prompt = Entry(id:UUID(),source:source.rawValue,method:.codex,startedAt:clock,updatedAt:clock,fragments:[text])
            _ = pairs.match(draft)
            if case let .confirm(id) = pairs.match(prompt) {
                check(id == draft.id,"a later matching submission confirms the replacement")
            } else { check(false,"replacement would be duplicated by a submission") }
        }
        let r = Recorder(options:Options(["--diagnose"]),base:folder,simulated:true)
        r.appear()
        r.selectTestKind(.sentence)
        r.selectTestSource(source)
        r.simulateAccess(true,screen:false)
        r.confirmSetup()
        script(r,source.rawValue)
        r.stop()
        let rows = try CaptureTest.load(base:folder,source:source)
        let report = DiagnosticReport(rows:rows)
        check(report.passed && report.exact && report.peak == text.count,"one complete record in isolated mode")
        check(rows.contains { $0.retryChange == .replacement } && rows.contains { $0.retryChange == .deletion },
              "report can distinguish a delayed start from a delayed backspace")
        let run = try report.replay()
        check(run?.partial == true && run?.initialPrefix == 2 && run?.exact == false &&
              run?.fragments == [[String(text.dropFirst(2))]],"offline replay omits the unknown initial edits and uses the real first known value")
        let raw = try String(contentsOf:CaptureTest.folder(folder).appendingPathComponent(source.logName),encoding:.utf8)
        check(!raw.contains("Blq") && !raw.contains(old) && !raw.contains(text),"test logs remain text-free")
        if source == .codex { try render(r,"replacement") }
    }

    let r = Recorder(options:Options(["--record"]),base:root.appendingPathComponent("replacement-safety"),simulated:true)
    r.appear()
    func give(_ s:String,_ t:Double,_ recent:Bool = true,_ id:FieldID? = nil) {
        enter(r,Policy.chatName,s,t,recent,id)
    }
    give(old,0,false); give("B",0.12,false); give("B",0.25); r.changeFocus()
    check(r.entries.isEmpty,"an activity update with no growth cannot claim a replacement")
    give(old,1,false); give("B",1.10,false); give("Bl",1.29,false); give("Bl",1.4); r.changeFocus()
    check(r.entries.isEmpty,"a repeated pending prefix never confirms itself")
    give(old,2,false); give("B",2.10,false); give("Blue",2.82,true); r.changeFocus()
    check(r.entries.map(\.text) == ["lue"],"late growth cannot recover an uncertain first character")
    give("Base value",3,false); give("B",3.1,false); give("Blue",3.3); r.changeFocus()
    check(r.entries.first?.text == "lue" && r.entries.count == 2,"retain no shared character from a prefilled value")
    give(old,4,false); give("B",4.1,false); give("Blue",4.3,true,other); r.changeFocus()
    check(r.entries.count == 2,"a different field cannot authorize a replacement")
    give(old,5,false); give("B",5.1,false); r.observe(.unavailable(key.pid,"lost focus"),now:clock.addingTimeInterval(5.2))
    give("Blue",5.3); r.changeFocus()
    check(r.entries.count == 2,"an unreadable interval breaks the retry")
    give(old,6,false); give("B",6.1,false); give("Blue",6.3,false); give("Blue",6.4); r.changeFocus()
    check(r.entries.count == 2,"large unconfirmed replacement is a new baseline")
    give(old,7,false); give("B",7.1,false); r.pause(); r.start(); give("Blue",7.2); r.changeFocus()
    check(r.entries.count == 2,"no starting prefix survives pause")
    give("",8); give("Keep",8.1); give("Kee",8.2,false); give("Kee",8.3); r.changeFocus()
    check(r.entries.first?.text == "Keep" && r.entries.first?.edit?.interruption == .activity,
          "a stalled deletion does not overwrite an established draft")
    give("Prefix",9,false); give("Prefixxy",9.1); give("Prefixx",9.2,false); give("Prefix",9.3); r.changeFocus()
    check(r.entries.count == 3,"correcting away the entire inserted span cannot import the prefill")
    give("Body",10,false); give("Bodyx",10.1); give("Bod",10.2,false); give("Bo",10.3); r.changeFocus()
    check(r.entries.first?.text == "x" && !r.entries.contains { $0.text.contains("Bo") },
          "never extend deletion tracking into an existing baseline")
    give("",11,false); give("B",11.1,false); give("Bl",11.32,false); give("Blue",11.51); r.changeFocus()
    check(r.entries.first?.text == "Blue" && r.entries.first?.edit?.basis == .draft,"slow first activity update in an actual blank composer")
    give("password=123",12,false); give("B",12.1,false); give("Blue",12.2); r.stop()
    check(r.entries.first?.text == "lue" && !r.entries.contains { $0.text.contains("password") },"sensitive baselines cannot start a replacement")
}

@MainActor private func delayedDocs(_ root: URL) throws {
    step("Delayed activity during rapid OCR, changing page chrome and diagnostic output")
    let folder = root.appendingPathComponent("docs-delayed")
    let fixed = FixtureValue.phrase
    let r = Recorder(options:Options(["--diagnose"]),base:folder,simulated:true)
    r.appear()
    r.selectTestKind(.sentence)
    r.selectTestSource(.docs)
    r.simulateAccess(true,screen:true)
    r.confirmSetup()
    let t = r.trace!.start
    r.observe(.document(target))
    func page(_ text:String, noisy:Bool = false) -> Page {
        var lines = [Line(text:"Existing line",x:0.1,y:0.05)]
        if !noisy { lines.append(Line(text:"Outside heading",x:0.1,y:0.10)) }
        if !text.isEmpty { lines.append(Line(text:text,x:0.32,y:0.40)) }
        return Page(lines:lines)
    }
    // Reported activity advances every other sample, never within 250 ms
    // of the previous image. Page line counts fluctuate independently.
    let lengths = [0,0,2,4,6,8,11,14,16,19,21,23,26,28,29,29,29]
    for (i,n) in lengths.enumerated() {
        var text = String(fixed.prefix(n))
        if i == 9 || i == 11 { text += "?" }
        r.accept(page(text,noisy:(8...14).contains(i)),at:t.addingTimeInterval(Double(i)*0.28),
                 activity:i.isMultiple(of:2) ? 0.68 : 0.96,scroll:90)
    }
    r.changeFocus()
    r.stop()
    let rows = try CaptureTest.load(base:folder,source:.docs)
    let result = DiagnosticReport(rows:rows)
    check(result.exact && result.passed && result.peak == fixed.count,"full OCR estimate from advancing delayed activity")
    check(rows.contains { $0.docActivity == .advanced } && rows.contains { $0.docActivity == .continuing } &&
          rows.contains { $0.docDecision == .updated },"log the actual activity and comparison decisions")
    check(rows.filter { $0.event == .output }.count == 1,"one complete estimate with no duplicate on stop")
    let log = try String(contentsOf:CaptureTest.folder(folder).appendingPathComponent(TestSource.docs.logName),encoding:.utf8)
    check(!log.contains(fixed) && !log.contains("Existing line") && !log.contains("Outside heading"),"no screen text in the report")
    try render(r,"docs-delayed")

    var draft = DocumentDraft(target)
    @discardableResult func read(_ text:String,_ offset:Double,_ age:Double,_ scroll:Double = 99) -> Entry? {
        draft.accept(page:page(text),at:t.addingTimeInterval(offset),activity:age,scroll:scroll)
    }
    read("",0,0.75); read("Remote",0.28,1.03); read("Remote later",0.56,1.31)
    check(draft.finish() == nil && draft.signal == .idle,"an aging event cannot start capture")
    read("Remote later",1,50); read("Remote later",1.28,0.65); read("Foreign line",1.56,0.93)
    check(draft.finish() == nil,"a delayed update without a pending edit cannot authorize the next frame")
    read("",2,50); read("Mine",2.28,0.71); read("Mine only",2.56,0.99)
    let prior = read("Mine only remote",3.50,1.93)
    check(prior?.text == "Mine only" && draft.finish() == nil,"later changes do not extend a delayed edit")
    read("",4,10); read("Typing",4.28,0.72)
    let scrolled = read("Some other row",4.56,0.58,0.08)
    check(scrolled?.text == "Typing" && draft.signal == .scroll && draft.finish() == nil,"scroll still breaks the edit")
    read("",5,10); read("Test",5.28,0.71); read("Test password=private",5.56,0.99)
    check(draft.finish() == nil,"sensitive content blocks the pending estimate")
    read("",6,10); read("Ab",6.28,0.7); read("Other text",6.56,0.98)
    check(draft.finish()?.text == "Ab","a delayed frame cannot substitute unrelated text for a short insertion")
    read("",7,10); read("Old",7.28,0.7); read("",7.56,0.98)
    check(draft.finish() == nil,"visible deletion back to baseline cancels the estimate")
}

// Exercise the three separate focus intervals with synthetic OCR text.
// No screenshots or captured drafts are available for replay. The row counts,
// approximate sample spacing and delayed activity model the failure pattern.
@MainActor private func repeatedDocs(_ root: URL) throws {
    step("Pasted notes, repeated lines, an unstable first word and delayed activity")
    let folder = root.appendingPathComponent("docs-repeated")
    let r = Recorder(options:Options(["--diagnose"]),base:folder,simulated:true)
    r.appear()
    r.selectTestSource(.docs)
    r.simulateAccess(true,screen:true)
    r.confirmSetup()
    let t = r.trace!.start
    let sentence = FixtureValue.phrase
    let pasted = ["Earlier notes","Second paragraph",sentence,sentence,sentence,
                  "Written with words","Other wording","Wide spacing","Last pasted line"]
    // OCR sometimes tokenizes an unrelated paragraph into extra boxes.
    func sample(_ completed:Int, _ partial:String, _ time:Double, _ age:Double,
                split:Int = 0, scroll:Double = 99) {
        var lines = pages(pasted + Array(repeating:sentence,count:completed) + (partial.isEmpty ? [] : [partial])).lines
        if split > 0 {
            for i in 0..<split {
                let offset = i * 2
                let old = lines[offset]
                lines[offset] = Line(text:String(old.text.prefix(4)),x:old.x,y:old.y)
                lines.insert(Line(text:String(old.text.dropFirst(4)),x:old.x+0.12,y:old.y),at:offset+1)
            }
        }
        r.accept(Page(lines:lines),at:t.addingTimeInterval(time),activity:age,scroll:scroll)
    }
    func type(_ line:Int, _ offsets:[(Double,Double,Int,Int)]) {
        for (time,age,n,noise) in offsets { sample(line,String(sentence.prefix(n)),time,age,split:noise) }
    }
    func expect(_ n:Int) {
        r.changeFocus()
        let actual = r.freePreview.map(\.text)
        check(actual == Array(repeating:sentence,count:n),"focus interval \(n) keeps each typed line once. Synthetic output \(actual)")
    }

    r.observe(.document(target))
    r.accept(pages([]),at:t.addingTimeInterval(1.8),activity:3,scroll:99)
    sample(0,"",5.28,0.64,split:1)
    sample(0,"",5.52,0.88,split:1)
    sample(0,"",6.10,1.45,split:1)
    check(r.freePreview.isEmpty,"a large paste establishes the starting page")
    type(0,[(6.82,0.68,4,0),(7.08,0.94,7,0),(7.38,0.74,9,0),(7.62,0.98,11,0),
            (7.93,0.79,14,0),(8.2,0.56,17,0),(8.48,0.84,19,0),(8.76,0.62,21,0),
            (9.04,0.90,23,0),(9.33,0.69,25,0),(9.63,0.99,26,0),(9.86,0.72,28,0),
            (10.18,0.54,29,0),(10.45,0.81,29,0)])
    expect(1)

    r.observe(.document(target))
    sample(1,"",23.37,0.73,scroll:0.73)
    sample(1,"",24.16,1.51)
    sample(1,"",24.73,0.59)
    sample(1,"",25.0,0.86)
    sample(1,"Bluf",25.27,0.63)
    type(1,[(25.54,0.90,6,0),(25.84,0.70,8,0),(26.15,0.50,10,1),
            (26.40,0.75,13,1),(26.67,0.53,15,1),(26.96,0.82,17,1),(27.23,0.59,19,1),
            (27.53,0.89,21,1),(27.8,0.66,23,1),(28.11,0.96,24,1),(28.36,0.71,26,1),
            (28.65,0.50,27,1),(28.92,0.77,28,1),(29.21,0.57,29,1)])
    expect(2)

    r.observe(.document(target))
    sample(2,"",33.97,0.83,scroll:2.33)
    sample(2,"",34.53,1.39)
    sample(2,"",35.78,0.64)
    type(2,[(36.08,0.94,2,0),(36.34,0.70,2,0),(36.62,0.98,4,0),(36.90,0.76,4,0),
            (37.18,0.54,6,1),(37.44,0.80,7,1),(37.75,0.61,9,0),(38.01,0.87,10,0),
            (38.34,0.70,12,0),(38.54,0.90,14,0),(38.88,0.74,16,0),(39.13,0.99,18,0),
            (39.41,0.77,20,0),(39.73,0.58,21,2),(39.95,0.81,23,2),(40.29,0.65,24,2),
            (40.55,0.91,25,2),(40.82,0.67,26,2),(41.11,0.97,28,2),(41.68,0.54,29,2),
            (41.94,0.8,29,2),(42.79,1.65,29,2)])
    expect(3)
    r.stop()
    let stored = try CaptureTest.load(base:folder,source:.docs)
    check(stored.filter { $0.event == .output }.map(\.length) == [29,29,29],"three separate complete outputs")
    check(Set(r.freePreview.map(\.id)).count == 3,"identical sentences keep separate identities")
    let report = DiagnosticReport(rows:stored).text
    check(stored.contains { $0.docLine == .confirmed } && stored.contains { $0.docLine == .tracked } &&
          report.contains("Docs line tracking") && report.contains("draft length 29"),"report line decisions and draft lengths")
    try render(r,"docs-repeated")
    let trace = try String(contentsOf:CaptureTest.folder(folder).appendingPathComponent(TestSource.docs.logName),encoding:.utf8)
    check(!trace.contains("Blue") && !trace.contains("pasted") && !trace.contains("Bluf"),"synthetic page and draft text stay out of diagnostics")
}

private func lineEvidenceChecks() {
    step("New lines require position, fresh activity and growth across uncertain frames")
    let t = Date()
    let original = ["Previous paragraph","Keep this line out"]
    var draft = DocumentDraft(target)
    @discardableResult func read(_ page:Page, _ offset:Double, _ age:Double, scroll:Double = 99) -> Entry? {
        draft.accept(page:page,at:t.addingTimeInterval(offset),activity:age,scroll:scroll)
    }
    func stage(_ word:String) {
        draft = DocumentDraft(target)
        read(pages(original),0,4)
        read(pages(original),0.9,0.62)
        read(pages(original+[word]),1.18,0.90)
        check(draft.lineEvidence == .waiting && draft.preview == nil,"no output solely from an idle appearance")
    }
    stage("Rust")
    read(pages(original+["Rust"]),1.44,0.66)
    check(draft.finish() == nil,"a static line and a new activity signal are insufficient")
    stage("Remote")
    read(pages(original+["Remote changes"]),1.45,1.17)
    check(draft.finish() == nil,"growth without independent activity cannot authorize an edit")
    stage("Old")
    read(pages(original+["Old words"]),2.7,0.1)
    check(draft.lineEvidence == .discarded && draft.finish() == nil,"late activity cannot claim a previous line")
    stage("New")
    read(pages(original+["New thoughts"]),1.43,0.5,scroll:0.1)
    check(draft.finish() == nil,"scroll cancels a pending line")
    stage("Hi")
    read(pages(original+["Hi again","Different author"]),1.44,0.55)
    check(draft.finish() == nil,"two new lines cannot confirm one tentative line")
    stage("More")
    read(pages(original+["More password=hidden"]),1.44,0.6)
    check(draft.finish() == nil,"sensitive changes cancel pending confirmation")
    stage("Long")
    read(pages(original+["Long " + String(repeating:"x",count:60)]),1.44,0.5)
    check(draft.finish() == nil,"a large block cannot confirm a short uncertain prefix")
    stage("Cat")
    read(pages(original+["Dog and friends"]),1.44,0.5)
    check(draft.finish() == nil,"an unrelated replacement cannot confirm a line")
    stage("Old")
    var shifted = pages(original+["Old message"]).lines
    shifted[2] = Line(text:"Old message",x:0.45,y:shifted[2].y)
    read(Page(lines:shifted),1.44,0.5)
    check(draft.finish() == nil,"different horizontal positions cannot confirm an edit")
    stage("Yes")
    read(pages(["Previous paragraph","A new heading","Yes indeed"]),1.44,0.6)
    check(draft.finish() == nil,"a new neighbor invalidates a tentative row")
    stage("Bru")
    read(pages(original+["Brush 🖌️"]),1.44,0.6)
    check(draft.lineEvidence == .confirmed && draft.finish()?.text == "Brush 🖌️","same-line Unicode growth with fresh activity")
    draft = DocumentDraft(target)
    read(pages(original),0,4)
    read(pages(original+["Plaf"]),0.3,0.1)
    let id = draft.preview?.id
    read(pages(original+["Plan"]),0.6,0.1)
    check(draft.preview?.text == "Plan" && draft.preview?.id == id,"a corrected last glyph stays in the draft")
    read(pages(original+["Plan for three"]),0.9,0.1)
    read(pages(original+["Plan for three items"]),1.2,0.1)
    check(draft.finish()?.text == "Plan for three items","read the observed wording instead of matching a fixture")
    draft = DocumentDraft(target)
    let duplicate = "Repeated words."
    let baseline = [duplicate,"Context",duplicate]
    read(pages(baseline),0,8)
    read(pages(baseline+["Repeated"]),0.3,0.1)
    read(pages(baseline+[duplicate]),0.6,0.1)
    read(pages(["Repeated woras.","Context",duplicate,duplicate]),1.5,1.0)
    read(pages(["Repeated woras.","Context",duplicate,duplicate+" More."]),1.8,0.1)
    check(draft.finish()?.text == duplicate+" More.","older duplicate lines cannot steal or split an active edit")
    draft = DocumentDraft(target)
    read(pages(original),0,4)
    read(pages(original+["Valid"]),0.30,0.1)
    read(pages(original),0.6,0.1)
    check(draft.finish() == nil,"deleting an active line cancels the estimate")
}

@MainActor private func longChatDrafts(_ root: URL) throws {
    step("Sustained chat typing, delayed activity, corrections and independent messages")
    let key = FieldID(pid:90,field:AXUIElementCreateApplication(90),context:"chat")
    for source in [TestSource.codex, .slack] {
        for initial in ["\n\n","XY"] {
            let base = root.appendingPathComponent("sustained-\(source.logName)-\(initial == "XY" ? "existing" : "empty")")
            let r = Recorder(options:Options(["--diagnose"]),base:base,simulated:true)
            r.appear()
            r.selectTestSource(source)
            r.simulateAccess(true,screen:false)
            r.confirmSetup()
            let t = r.trace!.start
            let prefill = initial == "XY" ? initial : ""
            func write(_ text:String,_ ms:Int,_ fresh:Bool = true) {
                r.observe(.field(key,source.rawValue,snap(prefill+text),fresh),now:t.addingTimeInterval(Double(ms)/1000))
            }
            r.observe(.field(key,source.rawValue,snap(initial),false),now:t)
            check(r.testChatReady == prefill.isEmpty && r.trace?.initialCharacters == prefill.count,"detect an empty first read, including paragraph markers")
            if source == .codex && prefill.isEmpty { try render(r,"chat-ready") }
            let prefix = "A longer draft"
            write("A ",100); write("A longer",180); write(prefix,250)
            let id = r.freePreview.first?.id
            // An activity update while unchanged, then a second delayed
            // burst. Repeated reads never authorize the pending addition.
            for (ms,n,fresh) in [(335,1,false),(440,2,false),(490,2,true),(620,2,true),
                                (770,2,true),(900,2,false),(1170,3,false),(1300,4,false),
                                (1420,5,false),(1460,6,false)] {
                write(prefix+String(" about".prefix(n)),ms,fresh)
            }
            check(r.freePreview.map(\.text) == [prefix],"pending additions remain outside the preview")
            let full = prefix+" about research"
            write(prefix+" about ",1510)
            write(full,1620)
            check(r.freePreview.map(\.text) == [full] && r.freePreview.first?.id == id,"keep the same ID after delayed confirmation")
            write(String(full.dropLast(6)),1780,false)
            write(String(full.dropLast(9)),1910)
            check(r.freePreview.map(\.text) == [String(full.dropLast(9))],"a burst of backspaces only edits the current span")
            write(full+"?",2020)
            write(full+".",2130,false)
            write(full+". ",2250,false)
            write(full+". N",2280)
            let edited = full+". Next"
            write(edited,2370)
            write(edited+"x",2490,false)
            write(edited+"xy",2580,false)
            write(edited+"xy",2690,true)
            write(edited+"x",2790)
            check(r.freePreview.map(\.text) == [edited+"x"],"confirmed backspace can retract a pending character")
            write(edited+"xy",2900,false)
            write(edited+"xy",3030,true)
            write(edited,3180)
            write(edited+" steps.",3250)
            check(r.freePreview.first?.id == id && r.freePreview.count == 1,"backspacing past a tentative edit does not split a message")
            r.changeFocus()
            check(!r.testChatReady,"leaving a composer clears its ready indication")
            r.stop()
            check(r.freePreview.map(\.text) == [edited+" steps."],"final preview keeps the draft and excludes prefill")
            let rows = try CaptureTest.load(base:base,source:source)
            check(!rows.contains { $0.interruption != nil && $0.event == .finishField } &&
                  rows.contains { $0.retryChange == .correction } && rows.contains { $0.retryChange == .deletion },
                  "one draft survives correction and backspace delays")
            check(DiagnosticReport(rows:rows).summary.contains(prefill.isEmpty ? "empty draft" : "2 existing characters"),
                  "show whether the initial read excluded text")
            if source == .codex && !prefill.isEmpty { try render(r,"chat-existing") }
        }
    }

    // Test normal project recording and export. A renewal must never
    // substitute for an edit, persist across focus or extend indefinitely.
    let r = Recorder(options:Options(["--record"]),base:root.appendingPathComponent("chat-guard"),simulated:true)
    r.appear()
    let t = Date()
    let a = "Existing message"
    var ms = 0
    func send(_ text:String,_ gap:Int = 100,_ recent:Bool = true) {
        ms += gap
        r.observe(.field(key,Policy.chatName,snap(text),recent),now:t.addingTimeInterval(Double(ms)/1000))
    }
    func renew() {
        send(""); send("Ex"); send("Exist"); send(a)
        send(a+"!",100,false); send(a+"!",140)
    }
    renew(); send(a+"!",200,false); r.changeFocus()
    check(r.entries.first?.text == a,"focus ends an unconfirmed addition")
    renew(); send(a+"!",190,false); send(a+"!",190,false); send(a+"abcd",100)
    r.changeFocus()
    check(!r.entries.contains { $0.text == a+"abcd" },"an unrelated edit after a renewal cannot absorb pending text")
    renew(); send(a+"!",190,false); send(a+"!",190,false); send(a+"!",190,false)
    send(a+"!",190,false); send(a+"!",190,false); send(a+"! next",190)
    r.changeFocus()
    check(r.entries.first?.text == " next","the extended deadline is anchored to the first uncertain edit")
    renew(); send(a+"! delayed",400); r.changeFocus()
    check(r.entries.first?.text == " delayed","a gap between samples breaks the longer retry")
    renew(); send(a+"!abc",120,false); send(a+"!abcdef",120,false); send(a+"!abcdef.",100)
    r.changeFocus()
    check(r.entries.first?.text == ".","a renewed burst cannot silently grow past six units")
    renew(); send(""); send("Separate message"); send("")
    check(r.entries.prefix(2).map(\.text) == ["Separate message",a],"a clear remains a boundary despite recent activity")
    renew(); r.pause(); r.start(); send(a+"!"); send(a+"! new"); r.pause()
    check(r.entries.first?.text == " new","pause drops pending additions and their evidence")
    let exported = root.appendingPathComponent("long-chat-export.jsonl")
    check(r.finishExport(to:exported),"export sustained drafts")
    let data = try String(contentsOf:exported,encoding:.utf8)
    check(!data.contains(a+"!"),"no unconfirmed text in project exports")
}

@MainActor private func measuredChatEdits(_ root: URL) throws {
    step("Delayed activity at the start of a chat, repeated pastes, undo and export")
    let key = FieldID(pid:93,field:AXUIElementCreateApplication(93),context:"chat")
    let other = FieldID(pid:94,field:AXUIElementCreateApplication(94),context:"other")
    let block = String(String(repeating:"A paragraph with 🪁 and punctuation. ",count:10).prefix(339)) + "\n"
    let original = "First line\n" + block
    let repeated = original + block
    func sample(_ text:String,_ age:Int) -> Snapshot {
        var value = snap(text)
        value.activityAge = Double(age)/1000
        return value
    }
    for source in [TestSource.codex,.slack] {
        let base = root.appendingPathComponent("measured-" + source.logName)
        let r = Recorder(options:Options(["--diagnose"]),base:base,simulated:true)
        r.appear()
        r.selectTestSource(source)
        r.simulateAccess(true,screen:false)
        r.confirmSetup()
        let t = r.trace!.start
        func send(_ text:String,_ ms:Int,_ age:Int) {
            r.observe(.field(key,source.rawValue,sample(text,age),age < 850),
                      now:t.addingTimeInterval(Double(ms)/1000),input:ProbeRow(event:.field,ageMS:age))
        }
        send("\n",0,13166)
        send("F",28,13193); send("Fi",77,13243); send("Fir",182,13348); send("Firs",272,13438)
        check(r.freePreview.isEmpty,"the initial burst waits for activity")
        send("First",344,510)
        check(r.freePreview.map(\.text) == ["First"],"recover the first four characters when activity catches up")
        let id = r.freePreview.first?.id
        send("First lin",500,666)
        send("First line",710,876); send("First line\n",840,506)
        send("First line\n\n",950,616)
        check(r.freePreview.map(\.text) == ["First line\n"],"ignore a marker appearing during the retry")
        for i in stride(from:10,to:block.count,by:10) {
            send("First line\n"+block.prefix(i),960+i,540)
        }
        send(original+"\n",1310,570)
        send(original+"\n",3810,2586)
        // Let one editor expose the paste before the caret moves.
        if source == .slack {
            var lagging = snap(repeated+"\n",original.utf16.count)
            lagging.activityAge = 2.693
            r.observe(.field(key,source.rawValue,lagging,false),now:t.addingTimeInterval(3.917))
        } else { send(repeated+"\n",3917,2693) }
        send(repeated+"\n",3944,2720); send(repeated+"\n",4098,2874)
        check(r.freePreview.map(\.text) == [original],"stale polls alone cannot confirm a paste")
        send(repeated+"\n",4232,508)
        check(r.freePreview.map(\.text) == [repeated] && r.freePreview.first?.id == id,
              "a repeated paragraph remains twice within one draft even without another edit")
        send(repeated+"\n",6472,2748)
        send(original+"\n",6521,2797); send(original+"\n",6613,2889); send(original+"\n",6755,531)
        check(r.freePreview.map(\.text) == [original],"a confirmed undo removes just the second paragraph")
        send(original+"new clause",6940,716)
        send(original+"new clause",7100,876)
        send(original+"new",7200,976); send(original+"ne",7310,1086)
        send(original+"nex",7430,1206); send(original+"next",7570,540)
        check(r.freePreview.map(\.text) == [original+"next"],"slow backspace and correction stay inside the draft")
        send(original+"next.",7690,660)
        send("\n",7820,790)
        r.stop()
        check(r.freePreview.map(\.text) == [original+"next."] && r.freePreview.first?.id == id,
              "one final record contains only the corrected text")
        let rows = try CaptureTest.load(base:base,source:source)
        check(rows.compactMap(\.largeEdit) == [340,-340] && DiagnosticReport(rows:rows).summary.contains("+340   -340"),
              "count each confirmed large edit once in characters, including undo")
        check(!rows.contains { $0.event == .finishField && $0.interruption != nil },"no false boundary")
        let json = try String(contentsOf:CaptureTest.folder(base).appendingPathComponent(source.logName),encoding:.utf8)
        check(!json.contains("paragraph") && !json.contains("First") && !json.contains("🪁"),"no test text in the log")
        if source == .codex { try render(r,"chat-paste") }

        let project = Recorder(options:Options(["--record","--no-prompts"]),
                               base:root.appendingPathComponent("export-" + source.logName),simulated:true)
        project.appear()
        func record(_ text:String,_ ms:Int,_ age:Int) {
            project.observe(.field(key,source.rawValue,sample(text,age),age < 850),
                            now:t.addingTimeInterval(Double(ms)/1000))
        }
        record("",0,1800); record(original,80,510); record(original,1850,2280)
        record(repeated,1950,2380); record(repeated,2120,2550); record(repeated,2265,508)
        record("",2320,563)
        let url = root.appendingPathComponent("repeated-" + source.logName)
        check(project.finishExport(to:url),"export repeated text")
        let exported = try JSONSerialization.jsonObject(with:Data(contentsOf:url)) as? [String:Any]
        check(exported?["text"] as? String == repeated && exported?["hasGaps"] as? Bool == false,
              "a delayed duplicate survives export twice in one complete record")
    }

    let t = Date()
    let fixture = FixtureValue.phrase
    let timed = DiagnosticReport(rows:[
        ProbeRow(event:.start,source:.codex,testKind:.sentence),
        ProbeRow(event:.field,ageMS:2500,length:0,fixture:FixtureValue(""),caret:0,selection:0,
                 recent:false,newField:true,outcome:.baseline),
        ProbeRow(event:.field,us:100000,ageMS:2600,length:fixture.count,fixture:FixtureValue(fixture),
                 caret:fixture.count,selection:0,recent:false,newField:false),
        ProbeRow(event:.field,us:245000,ageMS:2745,length:fixture.count,fixture:FixtureValue(fixture),
                 caret:fixture.count,selection:0,recent:false,newField:false),
        ProbeRow(event:.field,us:380000,ageMS:510,length:fixture.count,fixture:FixtureValue(fixture),
                 caret:fixture.count,selection:0,recent:true,newField:false),
        ProbeRow(event:.stop,us:500000)])
    try check(timed.replay()?.exact == true,"a complete measurement series replays a delayed paste into an empty composer")
    let r = Recorder(options:Options(["--record","--no-prompts"]),base:root.appendingPathComponent("measured-guard"),simulated:true)
    r.appear()
    var ms = 0
    func read(_ text:String,_ age:Int,_ gap:Int = 100,_ field:FieldID? = nil) {
        ms += gap
        r.observe(.field(field ?? key,Policy.chatName,sample(text,age),age < 850),
                  now:t.addingTimeInterval(Double(ms)/1000))
    }
    func pending() { read("",1600); read("Known",550); read("Known",2400,1850); read("Known"+block,2500) }
    pending(); read("Known"+block,2600); read("Known"+block,2700); r.changeFocus()
    pending(); read("Known"+block,2600); read("Known"+block,2700); read("Known"+block,2800)
    read("Known"+block,2900); read("Known"+block,3000); read("Known"+block,3100); read("Known"+block,510)
    r.changeFocus()
    pending(); read("Known"+block,510,300); r.changeFocus()
    pending(); read("Known"+block,2600); read("Known"+block,20,200); r.changeFocus()
    pending(); read("Known"+block,510,120,other); r.changeFocus()
    pending(); r.observe(.unavailable(key.pid,"gap"),now:t.addingTimeInterval(Double(ms+10)/1000))
    read("Known"+block,510); r.changeFocus()
    pending(); r.pause(); r.start(); read("Known"+block,510); r.changeFocus()
    pending(); read("",550); r.changeFocus()
    pending(); read("unrelated text",525); r.changeFocus()
    read("prefill",1200); read("prefill"+block,1300); read("prefill"+block,520); r.changeFocus()
    read("",1600); read("Known",550); read("Known api_key=hidden",1600); read("Known api_key=hidden",510)
    r.stop()
    check(!r.entries.isEmpty && r.entries.allSatisfy { $0.text == "Known" },
          "timeouts, unrelated activity, focus, pause, clear, unavailability, secrets and prefill never confirm a pending paste")
}

@MainActor private func interiorChatEdits(_ root: URL) throws {
    step("Revise earlier words without splitting a message or losing the next paragraph")
    let key = FieldID(pid:97,field:AXUIElementCreateApplication(97),context:"chat")
    let lead = "Can we share the 🪁 notes with "
    let word = "authors ", replacement = "reviewers "
    let end = "as well? "
    let location = lead.utf16.count, right = location + word.utf16.count
    let original = lead + word + end, revised = lead + replacement + end
    let first = "A separate message."
    let last = "Another message."
    let expected = revised + "\nOh! Check the blue page.\nAlso check the next page.\nOf course."
    let t = Date()
    for source in [Policy.chatName,"Slack"] {
        for mode in 0...2 {
            let name = "interior-\(source)-\(mode)"
            let r = Recorder(options:Options(["--record","--no-prompts"]),base:root.appendingPathComponent(name),simulated:true)
            r.appear()
            func send(_ text:String,_ ms:Int,_ age:Int,_ pos:Int? = nil,_ length:Int = 0) {
                var value = snap(text,pos,length)
                value.activityAge = Double(age)/1000
                r.observe(.field(key,source,value,age < 850),now:t.addingTimeInterval(Double(ms)/1000))
            }
            send("\n",0,1400); send(first,100,550); send("\n",200,650)
            send(original,300,750)
            // Selection, word backspace, or a click that fell between reads.
            if mode == 0 { send(original,5800,650,location,word.utf16.count) }
            if mode == 1 { send(original,5800,650,right) }
            if mode == 2 { send(original,5800,650) }
            send(lead+end,6000,999,location)
            send(lead+end,6033,532,location)
            send(lead+"r"+end,6361,859,location+1)
            send(lead+"re"+end,6444,942,location+2)
            send(lead+"re"+end,6591,590,location+2)
            send(revised,6730,729,location+replacement.utf16.count)
            send(revised,7000,999)
            // An empty paragraph marker turns into the next initial.
            send(revised+"\n",7110,1109)
            send(revised+"\n\n",7230,1229)
            send(revised+"\nO",7330,515)
            let line = revised + "\nOh! Check the page."
            send(line,7430,615)
            let p = line.utf16.count - "page.".utf16.count
            send(line,7730,915,p)
            let corrected = revised + "\nOh! Check the blue page."
            send(corrected,7810,995,p+5)
            send(corrected,7940,625,p+5)
            send(corrected,8070,755)
            send(corrected+"\n\n",8200,885)
            send(corrected+"\nA",8330,515)
            let more = corrected + "\nAlso check the next page."
            send(more,8450,635); send(more+"\n\n",8690,875)
            send(more+"\nO",8840,525); send(expected,8950,635)
            send("\n",9050,735); send(last,9140,825); send("\n",9260,545)
            check(r.entries.map(\.text) == [last,expected,first],"\(name) keeps three messages and every paragraph initial")
            guard r.entries.count == 3 else { continue }
            let saved = r.entries[1]
            check(saved.edit?.basis == .draft && saved.edit?.end == .cleared && saved.edit?.interruption == nil,
                  "an earlier edit keeps the original draft intact")
            let url = root.appendingPathComponent(name+".jsonl")
            check(r.finishExport(to:url),"export three separate messages")
            let rows = try Data(contentsOf:url).split(separator:10).map { try JSONSerialization.jsonObject(with:Data($0)) as! [String:Any] }
            check(rows.compactMap { $0["text"] as? String } == [first,expected,last] &&
                  rows.allSatisfy { $0["hasGaps"] as? Bool == false && $0["submissionConfirmed"] as? Bool == false },
                  "export only the final wording in order without treating a clear as proof of send")
        }
    }

    var draft = FieldDraft(snap(""),source:Policy.chatName)
    check(draft.observe(snap(original),recentActivity:true) == .changed,"establish ownership of the draft before selection")
    check(draft.observe(snap(original,location,word.utf16.count),recentActivity:true) == .unchanged,
          "selecting earlier text leaves the draft intact")
    let edit = snap(revised,location+replacement.utf16.count)
    check(draft.measuredChange(edit) == .correction,"a selected word can be replaced in one read")
    check(draft.measuredChange(snap(revised+"!",location+replacement.utf16.count)) == nil,
          "a second change outside the selected range cannot borrow the same activity")
    check(draft.measuredChange(snap("x"+String(revised.dropFirst()),location+replacement.utf16.count)) == nil,
          "a changed left anchor also invalidates a delayed replacement")
    check(draft.measuredChange(snap(revised,location+replacement.utf16.count-1)) == nil,
          "a selection replacement requires the corresponding caret")
    let prefilled = FieldDraft(snap(original,location,word.utf16.count),source:Policy.chatName)
    check(prefilled.measuredChange(edit) == nil,"a prefilled composer cannot use delayed whole-draft confirmation")
    _ = draft.observe(snap(original,0,original.utf16.count),recentActivity:true)
    check(draft.measuredChange(snap("another message")) == nil,"a wholly unrelated replacement has no anchor")
    _ = draft.observe(snap(original),recentActivity:true)
    check(draft.measuredChange(snap(lead+String(repeating:"x",count:24)+word+end,location+24)) == nil,
          "no large unanchored insertion when the earlier click was not observed")
}

@MainActor private func returningChatEdits(_ root: URL) throws {
    step("Exact chat draft returns and blank lines in a prefilled Slack composer")
    let rect = CGRect(x:25,y:200,width:420,height:70)
    func key(_ id:pid_t, _ frame:CGRect?, window:pid_t = 133, context:String = "chat", identifier:String? = nil) -> FieldID {
        FieldID(pid:120,field:AXUIElementCreateApplication(id),context:context,composer:
            ComposerLocation(window:AXUIElementCreateApplication(window),role:"AXTextArea",identifier:identifier,bounds:frame))
    }
    let a=key(140,nil), b=key(141,rect), c=key(142,rect)
    let lead="The first paragraph is finished."
    let next=lead+"\nPoint two."
    let final=next+"\nAfter a second switch."
    let t=Date()
    func send(_ r:Recorder,_ id:FieldID,_ text:String,_ ms:Int,_ age:Int,_ pos:Int? = nil,source:String = Policy.chatName) {
        var s=snap(text,pos)
        s.activityAge=Double(age)/1000
        r.observe(.field(id,source,s,age<850),now:(r.trace?.start ?? t).addingTimeInterval(Double(ms)/1000),
                  input:ProbeRow(event:.field,ageMS:age))
    }
    for diagnostic in [true,false] {
        let base=root.appendingPathComponent("return-\(diagnostic)")
        let r=Recorder(options:Options(diagnostic ? ["--diagnose"] : ["--record","--no-prompts"]),base:base,simulated:true)
        r.appear()
        if diagnostic { r.simulateAccess(true,screen:false); r.confirmSetup() }
        send(r,a,"\n",0,2500); send(r,a,lead,180,500)
        r.changeFocus()
        let id=(diagnostic ? r.freePreview : r.entries).first?.id
        send(r,a,lead,3100,3420)
        send(r,a,lead,3350,3670)
        send(r,a,lead+"\n",3430,3750)
        send(r,a,lead+"\n\n",3550,3870)
        send(r,a,lead+"\nP",3670,3990)
        send(r,a,lead+"\nPo",3810,510)
        send(r,a,next,3950,650)
        // The same editor now exposes updated bounds before the switch.
        send(r,key(140,rect),next,4070,770)
        r.changeFocus()
        send(r,b,next,9100,5800)
        send(r,b,next,9300,6000)
        send(r,b,next+"\n\n",9410,6110)
        send(r,b,next+"\nA",9520,6220)
        send(r,b,next+"\nAf",9640,6340)
        send(r,b,next+"\nAft",9760,6460)
        send(r,b,next+"\nAfter",9860,530)
        send(r,b,final,9960,630)
        send(r,b,"\n",10060,730)
        r.stop()
        let entries=diagnostic ? r.freePreview : r.entries
        check(entries.map(\.text)==[final] && entries.first?.id==id,"two app switches preserve both initials and one stable ID")
        if diagnostic {
            let rows=try CaptureTest.load(base:base,source:.codex)
            check(rows.compactMap(\.draftReturn) == [.sameEditor,.rebuiltEditor] && DiagnosticReport(rows:rows).text.contains("Draft returns"),
                  "distinguish reused and recreated editors in the numeric report")
            check(!rows.contains{$0.outcome == .rejected || $0.event == .finishField && $0.interruption != nil},"no fragmentation")
        } else {
            let file=root.appendingPathComponent("returns.jsonl")
            check(r.finishExport(to:file),"export the resumed draft")
            let lines=try Data(contentsOf:file).split(separator:10)
            let row=try lines.first.flatMap { try JSONSerialization.jsonObject(with:Data($0)) as? [String:Any] }
            check(lines.count == 1 && row?["text"] as? String == final && row?["hasGaps"] as? Bool == false,"one complete revision in export")
        }
    }
    // No reattachment across different windows, changed text, expired
    // redraw evidence, unanchored controls or a short, common phrase.
    let cases:[(FieldID,String,String,Int)] = [
        (key(141,rect,window:134),lead,lead,1500), (key(141,rect,context:"elsewhere"),lead,lead,1500),
        (key(141,rect,identifier:"another"),lead,lead,1500), (c,lead,"X"+lead.dropFirst(),1500),
        (c,lead,lead,17000), (c,"Hello","Hello",1500), (key(142,nil),lead,lead,1500),
        (key(142,rect.offsetBy(dx:90,dy:0)),lead,lead,1500), (b,lead,lead,121000)]
    for (i,item) in cases.enumerated() {
        let (other,first,returned,ms)=item
        let r=Recorder(options:Options(["--record","--no-prompts"]),base:root.appendingPathComponent("different-\(i)"),simulated:true)
        r.appear()
        send(r,b,"",0,1400);send(r,b,first,100,560);r.changeFocus()
        send(r,other,returned,ms,1300);send(r,other,returned+" new",ms+100,550);r.stop()
        check(r.entries.map(\.text)==[" new",first],"decline an ambiguous return \(i)")
    }

    let rootSlack=root.appendingPathComponent("slack-lines")
    let r=Recorder(options:Options(["--record","--no-prompts"]),base:rootSlack,simulated:true)
    r.appear()
    let prefill="Before"
    func slack(_ typed:String,_ ms:Int,_ age:Int,_ marker:Bool=false) {
        let text=prefill+typed
        send(r,b,text,ms,age,marker ? text.utf16.count-1:nil,source:"Slack")
    }
    slack("",0,2400); slack(" ",100,2500); slack(" o",230,2630); slack(" on",350,520)
    slack(" one",600,880); slack(" one\n",740,1020); slack(" one\n\n",880,1160,true)
    slack(" one\n\n",1000,540,true); slack(" one\n\n",1150,690,true); slack(" one\n\n",1290,830,true)
    slack(" one\nT",1370,910); slack(" one\nT",1420,510); slack(" one\nTwo",1550,640)
    slack(" one\nTwo\n",1800,890); slack(" one\nTwo\n\n",1947,1037,true)
    slack(" one\nTwo\n\n",2100,590,true); slack(" one\nTwo\n\n",2260,750,true); slack(" one\nTwo\n\n",2400,890,true)
    let body=" one\nTwo\n"
    slack(body+"H",2450,940); slack(body+"Hi",2594,1084); slack(body+"Hit",2678,1168)
    slack(body+"Hits",2737,26)
    slack(body+"Hits!",2840,129); r.stop()
    check(r.entries.map(\.text)==[body+"Hits!"] && r.entries.first?.edit?.basis == .insertion,
          "keep the first letter after each blank line, exclude pre-existing text and accept continued typing")
    let file=root.appendingPathComponent("slack-lines.jsonl")
    check(r.finishExport(to:file),"export edited Slack lines")
    let data=try Data(contentsOf:file)
    let lines=data.split(separator:10)
    let row=try lines.first.flatMap { try JSONSerialization.jsonObject(with:Data($0)) as? [String:Any] }
    check(lines.count == 1 && row?["text"] as? String == body+"Hits!" && !String(decoding:data,as:UTF8.self).contains(prefill),
          "neither the original field nor temporary newlines leak into the export")
    var partial=FieldDraft(snap(prefill),source:"Slack")
    _=partial.observe(snap(prefill+" chapter"),recentActivity:true)
    check(partial.measuredChange(snap("Changed chapter")) == nil && partial.measuredChange(snap("Befor")) == nil,
          "no delayed edit may cross the beginning of a recorded span")
    let untouched=FieldDraft(snap(prefill),source:"Slack")
    check(untouched.measuredChange(snap(prefill+" and a long unrelated value")) == nil,
          "an unconfirmed large change to an existing field cannot start a draft")
}

// Paired generated images differ only by the shape of a text insertion
// point. Comparing every pixel also checks that neighboring glyphs survive.
private func documentCursors() -> (CGImage,OCRResult) {
    step("Generated document crops, literal letters, descenders and ambiguous strokes")
    func picture(_ text:String, _ size:CGFloat, width:CGFloat = 0, lines:Int = 1) -> CGImage {
        let ctx = CGContext(data:nil,width:640,height:180,bitsPerComponent:8,bytesPerRow:0,
                            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray:1,alpha:1))
        ctx.fill(CGRect(x:0,y:0,width:640,height:180))
        ctx.setFillColor(CGColor(gray:0,alpha:1))
        let font = CTFontCreateWithName("Arial" as CFString,size,nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string:text,attributes:[.font:font]))
        for n in 0..<lines {
            let y = CGFloat(125 - 80*n)
            ctx.textPosition = CGPoint(x:90,y:y)
            CTLineDraw(line,ctx)
            if width > 0 {
                let x = (90 + CGFloat(CTLineGetTypographicBounds(line,nil,nil,nil))).rounded() + 1
                ctx.fill(CGRect(x:x,y:y-(size*0.24).rounded(),width:width,height:(size*1.21).rounded()))
            }
        }
        return ctx.makeImage()!
    }
    func pixels(_ image:CGImage) -> Data { image.dataProvider!.data! as Data }
    for word in ["Typing on a page","A literal I","A final l","Score is 1","Ending in |","pixel","A complete sentence"] {
        for size:CGFloat in [16,22,29,32,42] {
            let plain = DocumentImage.prepare(picture(word,size))
            let cursor = DocumentImage.prepare(picture(word,size,width:2))
            check(!plain.filtered && cursor.filtered && pixels(cursor.image) == pixels(plain.image),
                  "only the extra cursor is removed for \(word) at \(size)")
        }
    }
    check(!DocumentImage.prepare(picture("Several",32,width:2,lines:2)).filtered,"multiple candidates leave the crop intact")
    check(!DocumentImage.prepare(picture("Wide bar",32,width:10)).filtered,"a thick block is not a blinking cursor")
    check(!DocumentImage.prepare(picture("",32,width:2)).filtered,"a lone vertical line lacks neighboring text")
    let image = picture("A literal I",32,width:2)
    let expected = pixels(DocumentImage.prepare(picture("A literal I",32)).image)
    var attempts = 0
    let result = LocalVision.read(image) { crop, level in
        attempts += 1
        check(pixels(crop) == expected,"both OCR passes see the clean image")
        if level == .accurate { throw CocoaError(.fileReadUnknown) }
        return pages(["Private heading","A literal I"])
    }
    check(attempts == 2 && result.filteredCaret && result.retriedAfter != nil,"retry preserves the cursor flag")
    return (image,result)
}

@MainActor private func wrappedDocs(_ root: URL) async throws {
    let (image,result) = documentCursors()
    step("One Docs estimate through a word wrap, unrelated OCR changes and an idle cursor")
    let first = "A literal I can be a word"
    let last = "when a sentence is completed."
    let expected = first + "\n" + last
    for testing in [true,false] {
        let folder = root.appendingPathComponent(testing ? "docs-wrap-test" : "docs-wrap-export")
        let r = Recorder(options:Options(testing ? ["--diagnose"] : ["--record","--no-prompts"]),base:folder,simulated:true)
        r.appear()
        if testing { r.selectTestSource(.docs) }
        r.simulateAccess(true,screen:true)
        if testing { r.confirmSetup() }
        let t = r.trace?.start ?? Date()
        r.observe(.document(target))
        r.accept(pages(["Private heading"]),at:t,activity:10,scroll:99)
        let frame = DocFrame(image:image,time:t.addingTimeInterval(0.3),activity:0.1,scroll:99)
        r.simulateRecognition(frame,result:result)
        await r.settleImages()
        func update(_ time:Double, _ age:Double, _ title:String, _ words:String...) {
            r.accept(pages([title]+words),at:t.addingTimeInterval(time),activity:age,scroll:99)
        }
        update(0.62,0.40,"Private heading",first+" wh")
        update(0.90,0.64,"Private head1ng",first,"when")
        update(1.18,0.92,"Private heeding",first,"when a sen")
        update(1.46,0.65,"Private head1ng",first,"when a sentence is")
        update(1.74,0.93,"Private heeding",first,"when a sentence is completd")
        update(2.02,1.21,"Private head1ng",first,"when a sentence is completdI")
        update(2.30,1.49,"Private head1ng",first,"when a sentence is completdI")
        update(2.58,0.53,"Private heeding",first,last)
        update(3.86,1.81,"Private head1ng",first,last+"l")
        update(4.20,2.15,"Private head1ng",first,last+"1")
        r.changeFocus()
        if testing {
            r.stop()
            check(r.freePreview.map(\.text) == [expected],"one observed snapshot replaces the typo, excluding the idle glyph. Synthetic output \(r.freePreview.map(\.text))")
            let stored = try CaptureTest.load(base:folder,source:.docs)
            let report = DiagnosticReport(rows:stored)
            check(stored.filter { $0.event == .output }.count == 1 && stored.contains { $0.docLine == .paragraph } &&
                  stored.contains { $0.docLine == .flicker },"the report identifies the wrap and held cursor without splitting")
            check(report.docsMetrics.contains("Frames with a likely cursor removed  ·  1"),"cursor count survives recognition and diagnostics")
            let data = try String(contentsOf:CaptureTest.folder(folder).appendingPathComponent(TestSource.docs.logName),encoding:.utf8)
            check(!data.contains("Private heading") && !data.contains("literal") && !data.contains("sentence is"),
                  "the test trace contains decisions without image text")
            try render(r,"docs-wrap")
        } else {
            let url = root.appendingPathComponent("docs-wrap.jsonl")
            check(r.entries.map(\.text) == [expected] && r.finishExport(to:url),"one estimate in a real project export")
            if let data = try? Data(contentsOf:url) {
                let row = try JSONSerialization.jsonObject(with:data) as? [String:Any]
                check(row?["text"] as? String == expected && row?["kind"] as? String == "document_change" &&
                      row?["fragments"] as? [String] == [expected] && !String(decoding:data,as:UTF8.self).contains("Private"),
                      "the exported estimate contains one final paragraph and no original heading")
                let quality = row?["quality"] as? [String:Any]
                check(quality?["tier"] as? String == "review" &&
                      quality?["flags"] as? [String] == ["visual_estimate","authorship_uncertain"],
                      "an OCR estimate cannot silently enter the direct-message group")
            }
        }
    }
}

private func paragraphBoundaries() {
    step("Wrapped estimates respect position, activity, scrolling, limits and prior text")
    let prefix = "Earlier notes"
    let addition = " plus a few wor"
    let prior = pages(["Title",prefix+addition])
    let next = pages(["T1tle",prefix+" plus a few","words"])
    check(prior.followingParagraph(addition,to:next) == " plus a few\nwords","a wrapped word excludes preexisting text")
    let newer = pages(["Tit1e",prefix+" plus a few","words that span two","rows"])
    let middle = pages(["Tltle",prefix+" plus a few","words that span two ro"])
    check(middle.followingParagraph(" plus a few\nwords that span two ro",to:newer) == " plus a few\nwords that span two\nrows",
          "follow a second visual wrap")
    check(prior.followingParagraph(addition,to:pages(["Other","Changed plus a few","words"])) == nil,
          "a changed left anchor cannot introduce text")
    check(prior.followingParagraph(addition,to:pages(["Other",prefix+addition,"Remote"])) == nil &&
          prior.followingParagraph(addition,to:pages(["Other",prefix+" plus a few","Remote"])) == nil,
          "an unrelated new row does not count as word wrap")
    var moved = next.lines
    moved[2] = Line(text:"words",x:0.32,y:moved[2].y)
    check(prior.followingParagraph(addition,to:Page(lines:moved)) == nil,"a different text column is not continuation")
    check(prior.followingParagraph(addition,to:Page(lines:next.lines + [next.lines[1]])) == nil,"ambiguous anchors fail closed")
    check(prior.followingParagraph(addition,to:pages(["T","Other",prefix+" plus a few","words"])) == nil,
          "a shifted paragraph cannot supply a matching suffix")
    let duplicate = pages([prefix+addition,prefix+addition])
    check(duplicate.followingParagraph(addition,to:next) == nil,"a duplicate suffix needs independent line evidence")
    check(pages([prefix+" xy"]).followingParagraph(" xy",to:pages([prefix+" no"])) == nil,
          "a long left anchor cannot authorize a different short suffix")
    let start = Date()
    var draft = DocumentDraft(target)
    @discardableResult func read(_ text:Page, _ offset:Double, _ age:Double, scroll:Double = 99) -> Entry? {
        draft.accept(page:text,at:start.addingTimeInterval(offset),activity:age,scroll:scroll)
    }
    func stage() {
        draft = DocumentDraft(target)
        read(pages(["Title",prefix]),0,9)
        read(prior,0.3,0.05)
        read(next,0.6,0.05)
    }
    func uncertainWrap() {
        draft = DocumentDraft(target)
        read(pages(["Title",prefix]),0,9)
        read(prior,0.3,0.34)
        read(next,0.58,0.62)
        check(draft.decision == .held && draft.preview?.text == addition,"a delayed wrap cannot replace the last confirmed text")
    }
    uncertainWrap()
    read(next,0.9,0.05)
    check(draft.finish()?.text == addition,"a static wrapped row and unrelated activity do not authorize more text")
    uncertainWrap()
    let longer = pages(["T1tle",prefix+" plus a few","words here"])
    let late = read(longer,2.1,0.05)
    check(late?.text == addition && draft.finish() == nil,"a later event after the wrap deadline cannot claim the row")
    uncertainWrap()
    let abandoned = read(longer,0.9,0.05,scroll:0.1)
    check(abandoned?.text == addition && draft.finish() == nil,"scroll discards an unconfirmed wrap")
    uncertainWrap()
    read(longer,0.9,0.05)
    check(draft.finish()?.text == " plus a few\nwords here","fresh growth can confirm an early wrap")
    stage()
    let firstID = draft.preview?.id
    read(pages(["T1tle",prefix+" plus a few","wordsI"]),2,1.45)
    check(draft.decision == .held && draft.preview?.id == firstID,"a blink does not replace the paragraph. Signal \(draft.signal), decision \(draft.decision)")
    read(pages(["T1tle",prefix+" plus a few","words I"]),2.3,0.12)
    check(draft.preview?.id == firstID && draft.preview?.text == " plus a few\nwords I","a real final I is retained on fresh input")
    let stopped = read(pages(["Other page"]),2.6,0.05,scroll:0.04)
    check(stopped?.id == firstID && draft.finish() == nil,"scroll commits one estimate and resets the page")
    stage()
    let remote = read(pages(["T1tle",prefix+" plus a few","words written elsewhere"]),3,2.45)
    check(remote?.text == " plus a few\nwords" && draft.finish() == nil,"an idle remote addition cannot extend a known paragraph")
    stage()
    read(pages(["T1tle",prefix+" plus a few","wordsl"]),4,3.45)
    let expired = read(pages(["T1tle",prefix+" plus a few","wordsl"]),9,8.45)
    check(expired?.text == " plus a few\nwords" && draft.finish() == nil,"idle cursor activity cannot extend the eight-second limit")
    stage()
    read(pages(["T1tle",prefix+" plus a few","words password=hidden"]),0.88,0.05)
    check(draft.finish() == nil,"a sensitive estimate cannot escape through a wrap")
}

@MainActor private func multilineSlack(_ root: URL) throws {
    step("Multiline Slack, delayed edits and paste blocks, draft boundaries and quality tiers")
    let key = FieldID(pid:97,field:AXUIElementCreateApplication(97),context:"isolated")
    let base = String(repeating:"Existing notes\n\n",count:8)
    let block = "The first repeated row\nand the next."
    let prior = "\n\nA new answer with a correction."
    let repeated = String(repeating:block,count:3)+"\n"+block
    let last = "Separate short reply"
    let start = Date()
    for offset in [0,1,3] {
        let r = Recorder(options:Options(["--record","--no-prompts"]),
                         base:root.appendingPathComponent("slack-test-\(offset)"),simulated:true)
        r.appear()
        func send(_ s:String,_ ms:Int,_ age:Int) {
            let lines = s.filter { $0 == "\n" }.count
            var value = snap(s,s.utf16.count - min(lines,offset))
            value.activityAge = Double(age)/1000
            r.observe(.field(key,"Slack",value,age < 850),now:start.addingTimeInterval(Double(ms)/1000))
        }
        send(base,0,12277)
        send(base+"\n",90,12367)
        send(base+"\n\n",235,12512)
        send(base+"\n\n",398,12675)
        send(base+"\n\nA",547,611)
        send(base+"\n\nA new",790,854)
        send(base+"\n\nA new a",891,955)
        send(base+"\n\nA new an",948,512)
        send(base+prior.dropLast(2)+"x",1150,714)
        send(base+prior.dropLast(2),1350,914)
        send(base+prior.dropLast(),1480,544)
        send(base+prior,1570,634)
        send("\n",1700,764)
        send(String(block.prefix(22)),2400,630)
        send(String(block.prefix(22)),2810,1040)
        send(String(block.prefix(23)),2820,1050)
        send(String(block.prefix(24)),2929,1159)
        send(String(block.prefix(25)),2986,1216)
        send(String(block.prefix(25)),3110,1340)
        send(String(block.prefix(26)),3198,1428)
        send(String(block.prefix(27)),3358,588)
        send(block,3480,710)
        send(block+block,3610,840)
        let triple = block+block+block
        send(block+block,4150,1380)
        send(triple,4247,1477)
        send(triple,4283,513)
        send(triple,4930,1160)
        send(triple+"\n\n",5000,1230)
        send(triple+"\n\n",5220,1450)
        send(repeated,5380,610)
        send("\n",5510,740)
        send(last,5680,510)
        send("\n",5830,660)
        r.changeFocus()
        let items = r.entries.reversed().map { $0 }
        check(items.map(\.text) == [prior,repeated,last],"Slack preserves three exact texts with caret offset \(offset). Sizes \(items.map{$0.text.count})")
        check(items.map(\.edit?.basis) == [.insertion,.draft,.draft] && items.allSatisfy { $0.edit?.end == .cleared },
              "no prefill, no splice across a clear and no false boundary")
        let file = root.appendingPathComponent("multiline-\(offset).jsonl")
        check(r.finishExport(to:file),"export revised multiline messages")
        let data = try Data(contentsOf:file)
        let rows = try data.split(separator:10).map { try JSONSerialization.jsonObject(with:Data($0)) as! [String:Any] }
        let quality = rows.compactMap { $0["quality"] as? [String:Any] }
        check(rows.compactMap { $0["text"] as? String } == [prior,repeated,last] &&
              rows.allSatisfy { $0["submissionConfirmed"] as? Bool == false } &&
              !String(decoding:data,as:UTF8.self).contains("Existing notes"),"exclude old writing and preserve every repeat without inferring a send")
        check(quality.compactMap { $0["tier"] as? String } == ["review","draft_candidate","draft_candidate"] &&
              quality.first?["flags"] as? [String] == ["partial_field"],"separate prefilled edits from whole draft candidates")
    }
    let folder = root.appendingPathComponent("slack-clear")
    let r = Recorder(options:Options(["--diagnose"]),base:folder,simulated:true)
    r.appear()
    r.selectTestSource(.slack)
    r.simulateAccess(true,screen:false)
    r.confirmSetup()
    let t = r.trace!.start
    func send(_ s:String,_ ms:Int,_ age:Int) {
        var value = snap(s)
        value.activityAge = Double(age)/1000
        r.observe(.field(key,"Slack",value,age < 850),now:t.addingTimeInterval(Double(ms)/1000))
    }
    let lead = "First reply"
    send("",0,1200); send(lead,130,510); send("",260,640)
    for (i,suffix) in ["d","xyz","e"].enumerated() {
        let ms = 500 + i*1000
        send("Another",ms,507)
        send("Another good",ms+120,627)
        send("Another good wor",ms+250,757)
        send("Another good wor"+suffix,ms+478,985)
        send("",ms+582,i == 2 ? 20 : 589)
    }
    r.stop()
    check(r.freePreview.map(\.text) == [lead,"Another good word","Another good wor","Another good wor"],
          "only a single final character with an independent preceding activity timestamp can be recovered")
    let tiers = r.freePreview.map { WritingRecord(observations:[$0]).quality }
    check(tiers.count == 4 && tiers[1].flags == [.finalAtClear] && tiers.dropFirst().allSatisfy { $0.tier == .review },
          "uncertainty at clear is retained for downstream selection")
    let report = DiagnosticReport(rows:try CaptureTest.load(base:folder,source:.slack))
    check(report.summary.contains("Draft candidates 1  ·  Review 3"),"tests and export share the same quality rules")
    try render(r,"slack-quality")
    let unknown = FieldDraft(snap(base,base.utf16.count-1),source:"Slack")
    check(unknown.measuredChange(snap(base+block)) == nil,"a stale caret cannot authorize an initial large append to a prefill")
    var known = FieldDraft(snap("\n"),source:"Slack")
    _ = known.observe(snap(block),recentActivity:true)
    check(known.measuredChange(snap(block+"AB",1)) == nil,"an arbitrary distant caret cannot confirm a delayed append")
    check(known.measuredChange(snap("unrelated replacement")) == nil,"a new field value is not an extension")
    let many = String(repeating:block+"\n",count:6)
    let starting = snap(many+"\n",many.utf16.count-5)
    let pasted = snap(many+block,many.utf16.count+block.utf16.count-6)
    check(known.appendsToPending(pasted,after:starting),"a long multiline append tolerates a caret offset supported by visible breaks")
    check(!known.appendsToPending(snap("Other"+many+block),after:starting),"every previous row must still match")
    check(!unknown.appendsToPending(pasted,after:starting),"a delayed paste cannot start a draft on pre-existing text")
}

private func exportQuality() {
    step("Separate submission evidence, complete drafts, partial observations and OCR")
    func assess(_ method:Entry.Method,_ text:String,_ edit:EditSummary?=nil) -> WritingRecord.Quality {
        let entry = Entry(id:UUID(),source:"Example",method:method,startedAt:Date(),updatedAt:Date(),fragments:[text],edit:edit)
        return WritingRecord(observations:[entry]).quality
    }
    check(assess(.codex,"Submitted").tier == .submitted && assess(.prompt,"Submitted").tier == .submitted,
          "complete local prompt records have submission evidence")
    check(assess(.prompt,"See [Pasted text #2 +32 lines]").flags == [.placeholder],"a placeholder does not stand in for a complete prompt")
    check(assess(.field,"Text",EditSummary(basis:.draft,revisions:9,end:.export)).flags == [.noClear],
          "an open draft at export cannot count as a complete message")
    check(assess(.field,"Text",EditSummary(basis:.replacement,revisions:7,end:.cleared)).flags == [.replaced],
          "replacing a prefill stays distinct from a blank start")
    check(assess(.field,"Text",EditSummary(basis:.draft,revisions:8,end:.gap)).flags == [.interrupted] &&
          assess(.field,"Legacy").flags == [.fragments],"interruptions and legacy values need review")
    let visual = assess(.docs,"A clear and perfectly written paragraph.")
    check(visual.tier == .review && visual.flags == [.visualEstimate,.uncertainAuthor],"well-formed OCR text is still an estimate")
}

private func noisyParagraphs() {
    step("Docs block confirmation, cursor jitter, missing rows and intentional duplicates")
    let t = Date()
    var draft = DocumentDraft(target)
    let original = ["Original notes","Other writing"]
    let first = "Welcome back"
    let addition = ["A useful example","Twice on purpose","Twice on purpose","One more line"]
    let before = original+[first]
    let block = before+addition
    let final = ([first]+addition).joined(separator:"\n")
    @discardableResult func send(_ lines:[String], _ time:Double, _ age:Double = 0.07, scroll:Double = 99) -> Entry? {
        draft.accept(page:pages(lines),at:t.addingTimeInterval(time),activity:age,scroll:scroll)
    }
    func stage() {
        draft = DocumentDraft(target)
        send(original,0,5)
        send(original+["well"],0.7,0.56)
        send(original+["Welco"],0.99,0.85)
        send(original+["Welcome"],1.27,0.63)
        send(before,1.58,0.51)
        check(draft.preview?.text == first && draft.signal == .recent,"a changing cursor and capitalization keep the start")
    }
    stage()
    let id = draft.preview?.id
    send(block,1.89)
    check(draft.preview?.text == first && draft.lineEvidence == .blockWaiting,"a single snapshot of a new block stays provisional")
    send(block,2.14)
    check(draft.lineEvidence == .blockConfirmed && draft.preview?.id == id && draft.preview?.text == final,
          "an anchored second reading preserves intentional repetitions")
    var revised = block
    revised[0] = "0riginal notes"
    revised[revised.count-1] += " with changes"
    send(revised,2.45)
    check(draft.preview?.text == final+" with changes","continue the bottom line without echoing the old page")
    revised[revised.count-1] = "One more"
    send(revised,2.71)
    check(draft.finish()?.text == String(final.dropLast(5)),"a confirmed tail deletion can cross several letters")
    stage()
    send(block,1.89)
    check(draft.finish()?.text == first,"a focus boundary cannot confirm a single large paste")
    stage()
    send(block,1.89)
    let scrolled = send(block,2.17,0.05,scroll:0.1)
    check(scrolled?.text == first && draft.finish() == nil,"scroll cancels an unconfirmed block")
    stage()
    send(block,1.89)
    let expired = send(block,3.07)
    check(expired?.text == first && draft.finish() == nil,"no late confirmation of a stale observation")
    stage()
    send(block,1.89)
    let changed = send(before+["Other author","New material"],2.16)
    check(changed?.text == first && draft.finish() == nil,"conflicting readings cannot be joined by timing")
    stage()
    send(block,1.89)
    send(block+["token=private"],2.12)
    check(draft.finish() == nil,"a sensitive page cancels the estimate")
    stage()
    send(block,4.4,3.33)
    check(draft.finish()?.text == first,"unrelated activity on the page does not authorize new lines")
    check(pages(before).extendedBlock(first,to:pages(["Old","Other writing",first]+addition)) == nil,
          "a new viewport invalidates an appended block")
    var shifted = pages(block).lines
    shifted[4] = Line(text:shifted[4].text,x:0.51,y:shifted[4].y)
    check(pages(before).extendedBlock(first,to:Page(lines:shifted)) == nil,"a second column is not part of the draft")
    check(pages(before).extendedBlock(first,to:pages(before+Array(repeating:"Unrelated",count:9))) == nil,
          "bound the number of new rows at once")

    draft = DocumentDraft(target)
    send(original,0,4)
    send(original+["Keep the first line"],0.3)
    send(original+["Keep the first line","another line"],0.6)
    let stageID = draft.preview?.id
    let noisy = ["0riginal notes","Other writing","Keep the first line"]
    send(noisy,0.88)
    send(noisy,1.17)
    check(draft.lineEvidence == .missingRow && draft.preview?.id == stageID,"two missing OCR rows preserve the last reliable frame")
    send(noisy+["Another line with more text"],1.45)
    check(draft.finish()?.text == "Keep the first line\nAnother line with more text","resume from the full observed paragraph after OCR loss")
    draft = DocumentDraft(target)
    send(original,0,3)
    send(original+["Some notes"],0.3)
    send(original+["Some notes","Second line"],0.6)
    send(original,0.9)
    check(draft.finish() == nil,"a clean deletion back to the initial page still removes the estimate")
}

@main struct Checks {
    @MainActor static func main() async throws {
        umask(0o077)
        let root = URL(fileURLWithPath:FileManager.default.currentDirectoryPath).appendingPathComponent("build/test-\(UUID().uuidString)")
        try Vault.makePrivate(root)
        defer { try? FileManager.default.removeItem(at:root) }
        fields(); policies()
        try logs(root)
        do { try docs() } catch { print("Vision error: \(error)"); failures += 1 }
        try workflow(root)
        try projectCycle(root)
        try fixSources(root)
        try permissions(root)
        try await permissionUpgrade(root)
        try await reinstallAccess(root)
        try await laterScreenAccess(root)
        try await testNavigation(root)
        try allSelected(root)
        try structuredReview(root)
        try composerInterruptions(root)
        try composerRetries(root)
        try activityBursts(root)
        try delayedChatSignal(root)
        try longChatDrafts(root)
        try measuredChatEdits(root)
        try interiorChatEdits(root)
        try returningChatEdits(root)
        try multilineSlack(root)
        exportQuality()
        try composerCorrections(root)
        try delayedDocs(root)
        try repeatedDocs(root)
        try await wrappedDocs(root)
        paragraphBoundaries()
        noisyParagraphs()
        lineEvidenceChecks()
        documentInterruptions()
        try await queuedImages(root)
        try diagnostics(root)
        try await freeWriting(root)
        if CommandLine.arguments.contains("--vision") {
            step("Apple Vision on generated images")
            check(checkBundle(),"generated chat and document check")
            check(checkVisionRetry(),"alternate recognition after a forced failure")
        }
        print("\(count) assertions, \(failures) failures")
        if failures > 0 { try? FileManager.default.removeItem(at:root); exit(1) }
    }
}

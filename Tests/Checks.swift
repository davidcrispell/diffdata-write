import Foundation
import AppKit
import CoreText
import SwiftUI
import Vision
import AVFoundation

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
    let accountless = URL(string:"https://docs.google.com/document/d/mock/edit")!
    let wrongTab = URL(string:"https://docs.google.com/document/d/mock/edit?tab=t.1")!
    check(r.policy.resolvePage(webURLs:[accountless],windowURL:page,focusRole:"AXTextArea",hasWebArea:true) == page,
          "same Doc through an account selector preserves the explicit tab")
    check(r.policy.resolvePage(webURLs:[wrongTab],windowURL:page,focusRole:"AXTextArea",hasWebArea:true) == nil,
          "conflicting tabs fail before sampling")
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
    let key = PermissionPlan.Step.screen.requestKey(identity:"first")
    check(key != PermissionPlan.Step.screen.requestKey(identity:"rebuilt") &&
          key != PermissionPlan.Step.accessibility.requestKey(identity:"first"),
          "prompt history is separate for two copies of one build and for each service")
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
    check(fresh.permissionQueue == [.accessibility],"a manual repair only resumes the selected missing service")
    fresh.simulateAccess(true,screen:true,test:.checking)
    fresh.advancePermissions()
    check(fresh.mayStart && !fresh.live,"grants unblock writing while Docs checks in the background")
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
    check(reopened.mayStart && !reopened.live,"reapproval lets the participant continue without waiting for OCR")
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
    let draftRoot = root.appendingPathComponent("pre-checkbox")
    let drafts = try ProjectStore(root:draftRoot)
    var four = Policy()
    four.docs = false; four.vision = false; four.manualAudio = true; four.automaticCalls = [.chrome,.safari]
    try drafts.savePending(PendingSetup(projectID:nil,policy:four,openAtLogin:false,includeEstimates:false,
        requireGrants:false,requestOnInstall:false))
    let revised = Recorder(options:upgrade,base:draftRoot,simulated:true)
    revised.simulateAccess(true,screen:false)
    revised.appear()
    await revised.settleInstallRefresh()
    check(revised.policy.allCodingAgents && !revised.policy.readEarlierChatGPT &&
          revised.policy.callApps == [.chrome,.safari] && revised.simulatedResets == [.screen] && !revised.live,
          "a pre-checkbox draft carries the two browsers forward and repairs only missing screen access")
    let fresh = Recorder(options:Options(["--show"]),base:draftRoot,simulated:true)
    fresh.appear()
    check(fresh.policy.allCodingAgents && !fresh.live && fresh.simulatedResets.isEmpty,"reopen stays in setup")
    fresh.policy.replyScope = .off
    _ = fresh.saveSetup()
    let limited = Recorder(options:upgrade,base:draftRoot,simulated:true)
    check(!limited.policy.collectReplies,"a newer prompts-only draft remains narrowed")
    var meet = Options(["--prompts-only"]).policy
    meet.tools = []; meet.manualAudio = true; meet.automaticCalls = [.chrome]
    try drafts.savePending(PendingSetup(projectID:nil,policy:meet,openAtLogin:false,includeEstimates:false,
        requireGrants:false,requestOnInstall:false))
    let audioOnly = Recorder(options:upgrade,base:draftRoot,simulated:true)
    audioOnly.appear()
    await audioOnly.settleInstallRefresh()
    check(audioOnly.simulatedResets == [.accessibility,.screen] && !audioOnly.policy.hasAgents && !audioOnly.live,
          "Chrome-only setup repairs both required decisions and never touches microphone")
    let narrow = Recorder(options:Options(["--reinstall","--no-vision"]),base:path,simulated:true)
    narrow.appear()
    await narrow.settleInstallRefresh()
    check(narrow.simulatedResets == [.accessibility],"respect deselected screen recognition")
}

@MainActor private func allSelected(_ root: URL) throws {
    step("Experimental capture labels in setup and isolated tests")
    let editors = [Policy.notesID, Policy.pagesID, Policy.textEditID]
    let experimental = Policy.supportedApps.keys.filter {
        SourceKey.app($0).experimentalCaption(offersOCR: false) == "Experimental"
    }
    check(Set(experimental) == Set(editors), "mark only the three native editors")
    check(SourceKey.docs.experimentalCaption(offersOCR: true) == "Experimental OCR" &&
          SourceKey.docs.experimentalCaption(offersOCR: false) == nil, "scope the Docs warning to OCR")
    check(Set(TestSource.allCases.filter { $0.title.contains("(experimental)") }) ==
          Set([.docs, .notes, .pages, .textEdit]), "test picker marks the same four sources")
    check(TestSource.notes.policy.apps[Policy.notesID] == "Notes" &&
          TestSource.docs.rawValue == "Google Docs", "display labels preserve source identities")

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
    check(!r.live && r.mayStart && r.entries.isEmpty,"background Docs check leaves other sources available to start")
    try render(r,"checking")
    for failed in [DocsCheck.screenFailed, .visionFailed] {
        r.simulateAccess(true,screen:true,test:failed)
        check(!r.live && r.mayStart && r.partial && r.checkLabel(.docs) == failed.label,
              "failed probe reports a partial connection without blocking other sources")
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
    for source in [TestSource.codex,.slack,.signal] {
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
    var passes = [LocalVision.Pass]()
    let engine = LocalVision.read(image) { _,level in
        passes.append(level)
        if level == .accurate { throw NSError(domain:"TextRecognition.CRImageReaderError",code:1,
                                              userInfo:[NSLocalizedDescriptionKey:"privateCanary"]) }
        return pages([before,fixed])
    }
    check(passes == [.accurate,.fastCPU] && engine.page?.lines.count == 2 &&
          engine.retriedAfter == OCRIssue(.recognition,code:1) && !(engine.retriedAfter?.label.contains("privateCanary") ?? true),
          "a failed text engine selects the on-device CPU path without retaining descriptions")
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
    for source in [TestSource.slack, .codex, .signal] {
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
    do {
        let r=Recorder(options:Options(["--show"]),base:root.appendingPathComponent("return-after-cli"),simulated:true)
        r.appear(); r.simulateAccess(true,screen:false); r.policy = .codingAgents; r.confirmSetup()
        let editor = key(147,rect,context:Policy.codexID,identifier:"editor")
        send(r,editor,"",0,0); send(r,editor,lead,200,25)
        r.changeFocus()
        check(r.entries.isEmpty, "a focused Codex draft stays in memory through an app switch")
        send(r,editor,lead,540000,9000); send(r,editor,next,540150,12)
        send(r,editor,"",540300,130)
        check(r.entries.count == 1 && r.entries.first?.text == next &&
              r.entries.first?.canHaveReply == true,"same Codex draft survives a nine-minute switch and remains reply-eligible")
        r.pause()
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

@MainActor private func delayedBatchEdits(_ root: URL) throws {
    step("Delayed activity across repeated pastes, caret jumps and long chat drafts")
    let key = FieldID(pid:43,field:AXUIElementCreateApplication(43),context:"local",composer:
        ComposerLocation(window:AXUIElementCreateApplication(44),role:"AXTextArea",identifier:nil,bounds:nil))
    let t = Date()
    func recorder(_ name: String) -> Recorder {
        let r = Recorder(options:Options(["--record","--no-prompts"]),base:root.appendingPathComponent(name),simulated:true)
        r.appear()
        return r
    }
    func send(_ r: Recorder, _ source: String, _ value: String, _ ms: Int, _ age: Int, _ position: Int? = nil) {
        var value = snap(value,position)
        value.activityAge = Double(age)/1000
        r.observe(.field(key,source,value,age < 850),now:t.addingTimeInterval(Double(ms)/1000))
    }
    let block = String(repeating:"words\n",count:53)+"again"
    check(block.utf16.count == 323,"synthetic repeated block length")
    for source in ["Slack",Policy.chatName] {
        let r = recorder("burst-" + source)
        send(r,source,"\n",0,716)
        for (n,ms,age) in [(1,138,853),(1,155,870),(2,276,992),(2,424,640),(3,457,673),
                           (4,609,824),(5,796,511),(6,928,643)] {
            let text = String(repeating:block,count:n)
            send(r,source,text,ms,age,text.utf16.count-n)
        }
        send(r,source,"\n",1090,742)
        check(r.entries.map(\.text) == [String(repeating:block,count:6)],"keep all six appends as one \(source) draft")
        check(r.entries.first?.edit?.basis == .draft,"a burst keeps its initial empty baseline")
        r.stop()

        let idle = recorder("no-renewal-" + source)
        send(idle,source,"",0,710)
        send(idle,source,block,145,855)
        send(idle,source,block+block,310,1020)
        send(idle,source,block+block,510,1220)
        send(idle,source,block+block,735,1445)
        send(idle,source,block+block,860,530)
        idle.stop()
        check(idle.entries.isEmpty,"a second paste cannot renew the activity deadline for \(source)")
    }

    let source = Policy.chatName
    let r = recorder("long-delayed")
    let header = String(repeating:"line data\n",count:13)+"hi"
    let paste = String(repeating:"second line\n",count:33)+"more words."
    check(header.utf16.count == 132 && paste.utf16.count == 407,"long draft fixture lengths")
    func read(_ text:String,_ ms:Int,_ age:Int,_ cursor:Int? = nil) {
        send(r,source,text,ms,age,cursor ?? max(0,text.utf16.count-5))
    }
    read("",35000,1150)
    read(header,35266,670)
    read(header,36021,924)
    for ms in stride(from:36150,through:37310,by:140) {
        r.observe(.unavailable(key.pid,"editor busy"),now:t.addingTimeInterval(Double(ms)/1000))
    }
    read(header,37417,820)
    read(header,37539,942)
    read(header+"\n",37664,1068)
    read(header+"\n",37700,1104)
    read(header+"\n\n",37742,1145)
    read(header+"\n\n",37837,1240)
    let first = header+"\n\n"+paste
    read(first,37958,1361)
    read(first,38117,520)
    let typed = first+String(repeating:"a",count:67)
    read(typed+"oops",51820,724)
    read(typed+"oops",51954,858)
    read(typed,52038,938)
    read(typed,52118,521)
    read(typed,52396,799)
    read(typed+paste,52536,939)
    read(typed+paste,52669,572)
    let next = typed+paste+String(repeating:"b",count:144)
    read(next,71424,828)
    read(next,71581,984)
    let third = next+" "+paste
    for (ms,age) in [(71674,1077),(71722,1125),(71861,1264),(72001,1404),(72145,549)] {
        read(third,ms,age)
    }
    let prefix = String(third.prefix(40)), suffix = String(third.dropFirst(40))+"!"
    read(third+"!",72263,667)
    read(third+"!",74100,1004)
    for (n,ms,age) in [(1,74180,1084),(2,74271,1174),(3,74376,1280),(3,74527,1431),(4,74573,1476),(5,74661,565)] {
        read(prefix+String("early".prefix(n))+suffix,ms,age,40+n)
    }
    read("",74900,804)
    let final = prefix+"early"+suffix
    check(r.entries.map(\.text) == [final],"recover three pastes, backspacing and an earlier insertion with no loss")
    let file = root.appendingPathComponent("burst.jsonl")
    check(r.finishExport(to:file),"export long draft")
    let data = try Data(contentsOf:file)
    let rows = try data.split(separator:10).map { try JSONSerialization.jsonObject(with:Data($0)) as! [String:Any] }
    check(rows.compactMap { $0["text"] as? String } == [final] &&
          rows.first?["hasGaps"] as? Bool == false,"export one continuous draft, with every intentional repeat")

    let p = recorder("marker")
    let base = String(repeating:"prefill\n",count:399)+"notes"
    send(p,source,base+"\n",2700,10604,3190)
    send(p,source,base+"a",2849,10753,3190)
    send(p,source,base+"ab",2934,10838,3191)
    send(p,source,base+"abc",3076,10979,3192)
    send(p,source,base+"abc",3114,518,3192)
    send(p,source,base+"abcd",3137,541,3193)
    send(p,source,base+"abcd"+paste,3400,805)
    p.changeFocus()
    check(p.entries.map(\.text) == ["abcd"+paste] && p.entries.first?.edit?.basis == .insertion,
          "recover a marker replacement without ever saving the 3,197 earlier characters")
    let unknown = FieldDraft(snap(base+"x"),source:source)
    check(unknown.measuredChange(snap(base+"y")) == nil,"an ordinary last character is not a placeholder")
    p.stop()
    let gap = recorder("changed-while-away")
    send(gap,source,"",0,2000)
    send(gap,source,header,160,500)
    gap.observe(.unavailable(key.pid,"busy"),now:t.addingTimeInterval(1.45))
    send(gap,source,header+"other text",1600,610)
    gap.stop()
    check(gap.entries.map(\.text) == [header],"a changed value cannot come back across a long read gap")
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

private func nativeSuggestions() {
    step("Native suggestions in the middle of notes and active corrections")
    let time = Date(), left = "🌿 Original.\n", right = "\nPre-existing paragraph."
    func read(_ text: String, _ position: Int? = nil) -> Snapshot {
        snap(left+text+right,left.utf16.count+(position ?? text.utf16.count))
    }
    for app in ["Notes","Pages"] {
        var d = FieldDraft(read(""),source:app)
        _ = d.observe(read("Walk d"),recentActivity:true,now:time)
        let id = d.entry?.id
        let hint = read("Walk down",7)
        check(d.observe(hint,recentActivity:true,now:time) == .rejected && d.fragments == ["Walk d"],
              "two suggested characters cannot enter a checkpoint")
        guard let pending = ComposerRetry(hint,after:d,reason:.value,now:time) else {
            check(false,"a suggestion above another paragraph can wait")
            continue
        }
        var retry = pending
        func after(_ next: Snapshot, _ dt: Double, _ active: Bool = true) -> ComposerRetry.Decision {
            retry.decision(next,draft:d,recent:active,now:time.addingTimeInterval(dt))
        }
        check(after(read("Walk down",8),0.06) == .wait,"a moving caret alone cannot accept a suggestion")
        check(after(read("Walk down"),0.14,false) == .wait,"reaching the end without new input stays provisional")
        check(after(read("Walk down"),0.19) == .resume,"verified input can confirm a settled word")
        retry = pending
        check(after(read("Walk down"),0.32) == .split,"a read gap discards a pending word")
        retry = pending
        check(after(snap(left+"Walk down\nDifferent paragraph.",left.utf16.count+9),0.10) == .split,
              "changing the untouched suffix invalidates the edit")
        retry = pending
        check(after(read("Walk door to a new place"),0.1) == .split,"a large unrelated jump cannot confirm a word")
        retry = pending
        var inferred = read("Walk down")
        inferred.inferredCaret = true
        check(after(inferred,0.06) == .split,"a fallback caret cannot accept a word")
        retry = pending
        check(after(read("Walk down"),0.12) == .resume,"the same visible text can settle before a suffix")
        check(d.observe(read("Walk down"),recentActivity:true,now:time) == .changed &&
              d.fragments == ["Walk down"] && d.entry?.id == id,"keep only the typed range in one entry")
        var unowned = FieldDraft(snap("its a very long pre-existing line with a word to correct."),source:app)
        _ = unowned.observe(snap(unowned.old.value+" Add"),recentActivity:true,now:time)
        let corrected = snap("it’s a very long pre-existing line with a word to correct. Add ")
        check(unowned.observe(corrected,recentActivity:true,now:time) == .rejected &&
              unowned.fragments == [" Add"],"do not claim a correction that crosses pre-existing text")
    }
}

private func localParagraphs() {
    step("Track only the verified paragraph between stable neighbors")
    let head = "Original. ", draft = "Fresh morning li"
    let old = pages(["Header one",head+draft,"Unrelated row"])
    let wrapped = pages(["Header 0ne",head+"Fresh morning","light","Unrelated row"])
    check(old.followingParagraph(draft,to:wrapped) == "Fresh morning\nlight",
          "one real wrap may push the lower paragraph down")
    check(old.followingParagraph(draft,to:pages(["Header 0ne",head+"Fresh morning","light","Replaced row"])) == nil,
          "a different neighbor cannot justify the extra row")
    check(old.followingParagraph(draft,to:pages(["Header one",head+draft,"Unrelated row","Another row"])) == draft,
          "a subsequent change elsewhere cannot extend the draft")
    check(old.followingParagraph(draft,to:pages(["Header one",head+"Fresh morning","Unrelated row"])) == "Fresh morning",
          "a deletion cannot absorb the following paragraph")
    let twice = pages([head+draft,"Other",head+draft,"End"])
    check(twice.followingParagraph(draft,to:twice) == nil,"duplicate paragraph anchors are ambiguous")
    let baseline = pages(["Heading 1","Fixed row","Body.","Later paragraph"])
    let changed = pages(["Heading I","Fixed row","Body. Six","Later paragraph"])
    check(baseline.localAppend(in:changed)?.head == "Body.","an unrelated glyph change leaves one possible append")
    check(baseline.localAppend(in:pages(["Heading I","Fixed row","Body. Six","Later paragraph too"])) == nil,
          "two growing lines cannot establish a draft")
    check(baseline.localAppend(in:pages(["Unrelated","Fixed row","Body. Six","Later paragraph"])) == nil,
          "a replaced heading cannot establish a draft")
    let start = Date()
    for action in ["static","expired","moved","scroll","growth"] {
        var d = DocumentDraft(target)
        let body = "The lights came on"
        let plain = ["Original heading",body,"Lower text"]
        let first = ["OriginaI heading",body,"near","Lower text"]
        func step(_ rows: [String], _ t: Double, _ scroll: Double = 99) -> Entry? {
            d.accept(page:pages(rows),at:start.addingTimeInterval(t),activity:0.08,scroll:scroll)
        }
        _ = step(["Original heading","Lower text"],0)
        _ = step(plain,0.28)
        let id = d.preview?.id
        _ = step(first,0.56)
        check(id != nil && d.preview?.text == body && d.lineEvidence == .wrapWaiting,
              "a new row without a visible moved word remains provisional")
        let next = action == "static" ? first : ["OriginaI heading",body,"near the lake",action == "moved" ? "Other text" : "Lower text"]
        let result = step(next,action == "expired" ? 1.8 : 0.84,action == "scroll" ? 0.05 : 99) ?? d.finish()
        check(result?.id == id && result?.text == (action == "growth" ? body+"\nnear the lake" : body),
              "a new adjacent row requires timely growth and stable neighbors (\(action))")
    }
    for action in ["idle","same","scroll","sensitive","growth"] {
        var draft = DocumentDraft(target)
        _ = draft.accept(page:baseline,at:start,activity:99,scroll:99)
        _ = draft.accept(page:changed,at:start.addingTimeInterval(0.28),activity:0.06,scroll:99)
        check(draft.preview == nil && draft.lineEvidence == .localWaiting,"a single noisy observation stays private")
        let extra = action == "sensitive" ? " password=value" : " more"
        let next = action == "same" ? changed : pages(["Heading I","Fixed row","Body. Six"+extra,"Later paragraph"])
        _ = draft.accept(page:next,at:start.addingTimeInterval(0.56),activity:action == "idle" ? 4 : 0.06,
                         scroll:action == "scroll" ? 0.04 : 99)
        let result = draft.finish()
        check(action == "growth" ? result?.text == " Six more" : result == nil,
              "only fresh, matching growth may confirm a noisy line (\(action))")
    }
}

// Fake AX nodes expose no system UI. The production walker consumes these
// directly, including the baseline and completion controls.
private final class ChatFixture: ChatHierarchy {
    let identity: AXUIElement
    var traits: ChatTraits?
    weak var parentInChat: ChatFixture?
    var chatBounds: CGRect?
    var pageURL: URL?
    var childrenInChat: [ChatFixture]? {
        didSet { childrenInChat?.forEach { $0.parentInChat = self } }
    }
    private let label: String
    private let value: String?
    private(set) var reads = 0
    private static var number: pid_t = 15000
    init(_ role: String, _ value: String? = nil, label: String = "", children: [ChatFixture]? = nil) {
        Self.number += 1
        identity = AXUIElementCreateApplication(Self.number)
        traits = ChatTraits(role:role)
        self.label = label; self.value = value; self.childrenInChat = children
        children?.forEach { $0.parentInChat = self }
    }
    func chatLabel() -> String { reads += 1; return label }
    func chatValue() -> String? { reads += 1; return value }
}

@MainActor private func replySettings(_ root: URL) throws {
    step("Write Check uses one isolated four-source session")
    do {
        var options = Options(["--show","--no-vision"])
        options.policy = .codingAgents
        let clients = root.appendingPathComponent("agent-inputs")
        let project = root.appendingPathComponent("agent-private")
        let probe = Recorder(options:options,base:clients,simulated:true,projectRoot:project)
        probe.appear()
        let p = probe.policy
        check(!probe.live && p.tools == [.codex,.claude] &&
              p.apps == [Policy.codexID:Policy.chatName,Policy.claudeID:"Claude"] &&
              p.readChatGPT && p.collectReplies && p.useEvents,
              "exactly the two CLI and two desktop sources are staged together")
        check(!p.readEarlierChatGPT && !p.docs && !p.vision && !p.needsScreen && !p.slackWeb &&
              p.manualAudio != true && p.domains.isEmpty && !probe.openAtLogin,
              "agent check excludes unrelated sources, previous chats, audio and login")
        probe.simulateAccess(true,screen:false)
        probe.confirmSetup()
        let lease = "CodexHookInbox/Active.json"
        let privateLease = project.appendingPathComponent(lease).path
        check(probe.live && probe.policy == p && FileManager.default.fileExists(atPath:privateLease) &&
              !FileManager.default.fileExists(atPath:clients.appendingPathComponent(lease).path),
              "start preserves all four and isolates the inbox from other projects")
        probe.pause()
        check(!probe.live && !FileManager.default.fileExists(atPath:privateLease), "pause ends the isolated lease")
        probe.start()
        check(probe.live && probe.policy == p, "resume keeps all four enabled without returning to setup")
        probe.pause()
    }
    step("One reply scope, preserving old choices across cancel, save and relaunch")
    do {
        let main = Recorder(options:Options(["--show"]),base:root.appendingPathComponent("agent-main"),simulated:true)
        main.appear()
        main.simulateAccess(true,screen:false)
        check(main.policy.allCodingAgents && !main.policy.readEarlierChatGPT && !main.live,
              "a fresh wizard offers four clients with replies but no history")
        main.policy.manualAudio = true
        main.selectCallApp(.safari,on:true)
        main.policy.earlierChatGPT = true
        main.selectCodingAgents(false)
        check(!main.policy.hasAgents && !main.policy.collectReplies && !main.policy.readEarlierChatGPT &&
              main.policy.callApps == [.safari] && main.policy.docs && main.policy.apps[Policy.slackID] != nil,
              "the single checkbox clears all four and history without changing Meet or writing")
        let saved = Recorder(options:Options(["--show","--reinstall"]),base:root.appendingPathComponent("agent-main"),simulated:true)
        check(!saved.policy.hasAgents && !saved.policy.collectReplies,"clearing the group survives an upgrade")
        main.policy = Options(["--prompts-only"]).policy
        main.policy.tools = []
        main.selectCodingAgents(true)
        check(main.policy == .codingAgents && !main.live && main.policy.readChatGPT && !main.policy.readEarlierChatGPT,
              "the regular app stages the same four sources without starting collection or reading history")
        check(main.accessChecklist == [.accessibility],"the agent preset only requests Accessibility")
        try render(main,"agents-only")
        main.confirmSetup()
        check(main.live && main.hasAgentReview && main.entries.isEmpty &&
              main.replySummary.contains("Codex desktop 0") && main.replySummary.contains("Claude Code 0"),
              "the main transcript screen is available before a reply finishes")
        main.receiveClaude(ClaudeFrame(status:"Streaming",route:"test",preview:"Checking the chart."))
        main.reviewing = true
        main.reviewingTranscripts = true
        try render(main,"agents-live")
        check(main.claudePreview == "Checking the chart." && main.exportRecords.isEmpty,
              "a preview is available without creating a record")
        main.pause()
        check(main.claudePreview == nil && !main.canChooseCodingAgents,"pause clears the preview and the shortcut only works in setup")
    }
    var p = Policy()
    check(p.replyScope == .off && p.replyScopes == [.off,.agents,.withChatGPT],"a neutral policy grants no reply access")
    p.agentReplies = true
    let old = try JSONDecoder().decode(Policy.self,from:JSONEncoder().encode(p))
    check(old.replyScope == .agents && !old.readChatGPT,"upgrading a local reply choice never starts visible ChatGPT capture")
    p.replyScope = .withChatGPT
    check(p.readChatGPT && p.collectReplies,"one selection opts in to both desktop and local replies")
    p.replyScope = .agents
    check(!p.readChatGPT && p.visibleChatGPT == nil && p.collectReplies,"choosing just agents clears the desktop permission")
    p.replyScope = .withChatGPT
    p.apps.removeValue(forKey:Policy.codexID)
    p.normalizeReplies()
    p.replyScope = .withChatGPT
    check(p.replyScope == .agents && p.visibleChatGPT == nil && p.replyScopes == [.off,.agents],"unavailable desktop sources cannot opt in")
    p.enableWritingSources()
    check(p.replyScope == .agents,"reselecting sources cannot silently expand a previous choice")
    p.replyScope = .off
    check(!p.collectReplies && p.visibleChatGPT == nil && p.agentReplies == nil,"replies off clears both choices")
    p.apps.removeAll(); p.tools.removeAll()
    check(p.replyScopes == [.off],"no agent means no reply options")

    let path = root.appendingPathComponent("reply-settings")
    let r = Recorder(options:Options(["--show"]),base:path,simulated:true)
    r.appear(); r.simulateAccess(true,screen:true)
    r.policy = old
    r.confirmSetup()
    check(r.live && !r.policy.readChatGPT,"previous agent opt-in is respected")
    r.configure()
    r.policy.replyScope = .withChatGPT
    r.cancelSetup()
    check(r.live && r.policy.replyScope == .agents,"cancel restores the old project scope")
    r.configure()
    r.policy.replyScope = .withChatGPT
    r.confirmSetup()
    check(r.live && r.policy.readChatGPT,"saving the broader scope activates the desktop reader")
    try render(r,"desktop-enabled")
    r.pause()
    let next = Recorder(options:Options(["--show"]),base:path,simulated:true)
    next.appear()
    check(next.policy.readChatGPT && next.policy.replyScope == .withChatGPT,"saved permission survives relaunch")
}

@MainActor private func chatLayouts() {
    step("Locate a focused desktop conversation above the composer and verify the submitted turn")
    let question = "alright lets see!"
    let lines = ["DiffData response capture test — build 28.",
                 "The silver kite floated above three red rooftops, turned twice, and landed beside a yellow bicycle. 🪁",
                 "Let’s see whether this entire response appears as one linked assistant message.",
                 "End of test."]
    let answer = lines.joined(separator:"\n\n")
    func text(_ s: String) -> ChatFixture { ChatFixture("AXStaticText",s) }
    func heading(_ s: String) -> ChatFixture { ChatFixture("AXHeading",s) }
    func button(_ s: String) -> ChatFixture { ChatFixture("AXButton",label:s) }
    func list(_ x: CGFloat, _ children: [ChatFixture]) -> ChatFixture {
        let box = ChatFixture("AXScrollArea",children:children)
        box.chatBounds = CGRect(x:x,y:60,width:620,height:470)
        return box
    }
    for native in [true,false] {
        let editor = ChatFixture("AXTextArea")
        editor.chatBounds = CGRect(x:220,y:550,width:500,height:44)
        let send = button("Send message")
        let form = ChatFixture(native ? "AXToolbar" : "AXGroup",children:[editor,send])
        let old = text("Prior message"), side = text("Another private conversation")
        let nav = ChatFixture("AXGroup",children:[list(180,[side])])
        nav.traits?.subrole = "AXLandmarkNavigation"
        let other = list(840,[side])
        let pane = list(180,[old])
        let wrap = ChatFixture("AXGroup",children:[pane])
        let page = ChatFixture(native ? "AXWindow" : "AXWebArea",children:[nav,other,form,wrap])
        if !native { page.pageURL = URL(string:"app://-/index.html#/thread/one?view=chat") }
        func scan(_ base: ChatBaseline?, stopped: Bool = false) -> DesktopReplySample {
            DesktopChatReader.inspect(editor,window:page.identity,appID:Policy.codexID,before:base,
                                      prompt:base == nil ? nil : question+" ",sawStop:stopped)
        }
        let start = scan(nil)
        guard let base = start.baseline else { check(false,"read baseline for native=\(native)"); continue }
        check(base.pane.map { CFEqual($0,pane.identity) } == true && old.reads == 0 && side.reads == 0,
              "identify a chat after the editor by geometry only, native=\(native)")
        check(base.route == (native ? nil : "one"),"use a scoped conversation route when present")
        let q = text(question)
        let body = lines.map { ChatFixture("AXParagraph",children:[text($0)]) }
        let contents = [old,heading("You said:"),q,heading("ChatGPT said:")] + body
        pane.childrenInChat = contents
        form.childrenInChat = [editor,ChatFixture("AXGroup",children:[button("Stop generating")])]
        let stream = scan(base)
        check(stream.status == .streaming && stream.stopControl && q.reads == 0,"Stop in an adjacent button group defers extraction")
        form.childrenInChat = [editor,send]
        check(scan(base).status == .noFinish,"an always-present Send button does not prove completion")
        let ready = scan(base,stopped:stream.stopControl)
        check(ready.status == .checking && ready.answer == answer,"a labeled turn can finish when Stop changes back to Send")
        pane.childrenInChat = [old,q] + body
        check(scan(base,stopped:true).answer == nil,"Stop and Send never identify an unmarked response by themselves")
        pane.childrenInChat = contents + [button("Good response")]
        check(scan(base).answer == answer && old.reads == 0 && side.reads == 0,
              "read the complete focused answer without opening prior or adjacent conversations")
        let secret = text("secret")
        secret.traits?.protected = true
        pane.childrenInChat = contents + [secret,button("Good response")]
        check(scan(base).status == .rejected && secret.reads == 0,"protected leaves block a rendered answer")
        page.childrenInChat = [form,wrap,list(185,[side])]
        check(scan(base).status == .ambiguous && side.reads == 0,"competing aligned panes are never guessed")
        page.childrenInChat = [other,form,nav]
        check(scan(base).status == .noPane && side.reads == 0,"a lost pane never falls through to an off-axis conversation")
        if native {
            check(scan(nil).status == .noPane && side.reads == 0,"no native window-wide fallback")
            continue
        }
        page.childrenInChat = [wrap,form]
        page.pageURL = URL(string:"https://chatgpt.com/c/two")
        check(scan(base).status == .changed,"a different route in the same web area invalidates the turn")
        page.pageURL = URL(string:"https://chatgpt.com.example.org/c/one")
        check(scan(nil).status == .unsafePage,"a non-chat page cannot supply a baseline")
        page.pageURL = URL(string:"https://chatgpt.com/c/one")
        editor.chatBounds = nil
        page.childrenInChat = [nav,old,form]
        let web = scan(nil).baseline
        page.childrenInChat = [nav]+contents+[button("Copy response"),form]
        check(web?.route == "one" && web?.pane == nil && scan(web).answer == answer,"ordered web fallback works without geometry")
        let many = (0..<10).map { _ in ChatFixture("AXGroup",children:(0..<10).map { _ in text("unused") }) }
        page.childrenInChat = [ChatFixture("AXGroup",children:many),form]
        check(scan(nil).status == .limit,"incomplete pane discovery fails closed")
        check(side.reads == 0,"navigation and adjacent conversation bodies stay unread")
    }
}

@MainActor private func desktopResponses(_ root: URL) throws {
    step("ChatGPT Work and Claude desktop without local transcripts, exact text and linked exports")
    let page = AXUIElementCreateApplication(812), window = AXUIElementCreateApplication(811)
    let editor = AXUIElementCreateApplication(810)
    let place = ComposerLocation(window:window,role:"AXTextArea",identifier:"composer",bounds:nil)
    let prior = ChatFixture("AXStaticText","an old reply")
    let outside = ChatFixture("AXStaticText","sidebar secret")
    let sidebar = ChatFixture("AXGroup",children:[outside])
    sidebar.traits?.subrole = "AXLandmarkNavigation"
    func text(_ s: String) -> ChatFixture { ChatFixture("AXStaticText",s) }
    func heading(_ s: String) -> ChatFixture { ChatFixture("AXHeading",s) }
    func button(_ s: String) -> ChatFixture { ChatFixture("AXButton",label:s) }
    let question = "Can you run the kite test?"
    let lines = ["DiffData agent response test begins.",
                 "The violet kite rose 17 meters above the lake, drifted west, and landed in a pine tree. 🪁",
                 "Ideally, this entire message should appear as a single agent response linked to your preceding prompt, including the paragraph breaks, punctuation, and emoji.",
                 "DiffData agent response test ends."]
    let answer = lines.joined(separator:"\n\n")
    let q = text(question)
    let blocks = lines.map { ChatFixture("AXParagraph",children:[text(String($0.prefix(8))),text(String($0.dropFirst(8)))]) }
    let transcript = [heading("You said:"),q,button("Edit message"),heading("ChatGPT said:")] + blocks + [button("Copy"),button("Good response")]
    let start = ChatScan.inspect([prior,sidebar],page:page,route:"test",before:nil,prompt:nil,deadline:Date().addingTimeInterval(2))
    check(start.baseline != nil && prior.reads == 0 && outside.reads == 0,"no existing chat or navigation text is read for a baseline")
    func capture(_ nodes: [ChatFixture], prompt: String = question, route: String = "test",
                 here: AXUIElement = page) -> DesktopReplySample {
        let main = ChatFixture("AXGroup",children:[sidebar,prior]+nodes)
        return ChatScan.inspect([main],page:here,route:route,before:start.baseline,prompt:prompt,deadline:Date().addingTimeInterval(2))
    }
    let result = capture(transcript,prompt:question+" ")
    check(result.answer == answer && result.status == .checking,"Work Mode rendered answer retains all four paragraphs, punctuation and emoji")
    let footer = text("Old footer")
    let oldPage = ChatScan.inspect([footer,prior],page:page,route:"test",before:nil,prompt:nil,deadline:Date().addingTimeInterval(2))
    let changing = ChatFixture("AXGroup",children:[footer,text("transient")])
    let above = ChatScan.inspect([changing]+Array(transcript.reversed())+[prior],page:page,route:"test",
                                 before:oldPage.baseline,prompt:question,deadline:Date().addingTimeInterval(2))
    check(above.answer == answer && footer.reads == 0,"a changed footer does not obscure a new turn above it")
    check(capture(transcript,route:"other").status == .changed &&
          capture(transcript,here:window).status == .changed,"switching conversations or pages ends the match")
    check(capture(transcript,prompt:"Can you run").status == .noPrompt,"partial prompt is insufficient")
    check(capture(transcript + [button("Stop generating")]).status == .streaming,"Stop blocks even a complete-looking reply")
    check(capture([heading("You said: "+question),heading("Claude responded: Initial")]).status == .noFinish,
          "a stable partial answer without completion controls is never enough")
    check(capture([q,button("Edit message"),text("Answer"),button("Copy")]).answer == "Answer","adjacent edit and copy controls identify a bubble layout")
    check(capture([q,text("unscoped content"),button("Copy")]).answer == nil,"a generic copy button is insufficient")
    check(capture([q,button("Copy"),text("First"),button("Good response"),text("Second"),button("Good response")]).answer == nil,
          "a second answer cannot get attached to the old prompt")
    check(capture([q,button("Edit"),button("Show reasoning"),text("tool result"),button("Good response")]).answer == nil,
          "unlabeled tool output is not an answer")
    let privateText = text("private reasoning")
    let activity = ChatFixture("AXGroup",label:"Thinking",children:[privateText])
    check(capture([heading("You said: "+question),activity,heading("ChatGPT said:"),text("Final"),button("Copy response")]).answer == "Final"
          && privateText.reads == 0,"skip reasoning containers and keep a separate labeled final answer")
    check(capture([heading("You said: "+question),text("progress"),heading("ChatGPT said:"),text("Final"),button("Good response")]).answer == "Final","only text following the answer boundary qualifies")
    check(capture([heading("You said: "+question),heading("ChatGPT said: Answer"),button("Good response"),
                   heading("You said: another question")]).answer == nil,"newer turns cannot be crossed")
    let secret = text("protected")
    secret.traits?.protected = true
    check(capture(transcript + [secret]).status == .rejected && secret.reads == 0,"protected controls are skipped before reading")
    check(capture(Array(repeating:text("long"),count:500)).status == .limit,"fail closed on incomplete tree walks")
    let claude = [heading("You said: "+question),heading("Claude responded: "+answer),button("Copy response")]
    check(capture(claude).answer == answer,"Claude inline heading retains the answer")
    let group = [ChatFixture("AXArticle",label:"User message",children:[q]),
                 ChatFixture("AXGroup",label:"Assistant message",children:blocks+[button("Copy response")])]
    check(capture(group).answer == answer,"speaker-labeled message groups")
    let nested = [ChatFixture("AXHeading",children:[text("You said:")]),q,
                  ChatFixture("AXHeading",children:[text("ChatGPT said:")]),text("Full answer"),button("Copy")]
    check(capture(nested).answer == "Full answer","accessible heading with only a static text child")
    check(capture([ChatFixture("AXArticle",children:[q]),ChatFixture("AXArticle",children:[text("Done"),button("Good response")])]).answer == "Done",
          "distinct message articles plus assistant feedback establish boundaries")
    check(capture([heading("You said:"),q,text("user continuation"),button("Good response")]).answer == nil,
          "a match at the start of a longer prompt cannot create a reply")
    check(capture([q,button("Edit"),text(question),button("Copy response")]).answer == question,
          "a true echo with separate controls is valid")
    check(capture([heading("You said: "+question),heading("ChatGPT said:"),text("First"),button("Copy"),
                   heading("ChatGPT said:"),text("Second"),button("Copy")]).answer == nil,"multiple assistant answers are ambiguous")
    let bad = ChatFixture("AXGroup",children:Array(repeating:text("ab"),count:2001))
    check(capture([q,button("Edit"),bad,text("suffix"),button("Copy")]).status == .limit,
          "an oversized section cannot silently leave a reply suffix")
    check(prior.reads == 0 && outside.reads == 0,"old text and sidebars stay outside the reply slice")

    func box(_ children: [ChatFixture]) -> ChatFixture { ChatFixture("AXGroup",children:children) }
    func paired(_ nodes: [ChatFixture], sawStop: Bool = true) -> DesktopReplySample {
        ChatScan.inspect([box([prior]+nodes)],page:page,route:"test",before:start.baseline,
                         prompt:question+" ",deadline:Date().addingTimeInterval(2),sawStop:sawStop)
    }
    let ask = box([q,box([button("Copy")])])
    let plain = box(blocks+[box([button("Copy")])])
    let marked = box(blocks+[box([button("Copy message")])])
    check(paired([ask,plain]).answer == answer,"two separate copy actions after Stop can identify an unlabeled turn")
    check(paired([ask,plain],sawStop:false).answer == nil,"two bare Copy buttons need a witnessed generation")
    check(paired([q,button("Copy"),text("unscoped"),button("Copy")]).answer == nil,"controls without separate groups cannot pair generic copies")
    check(paired([ask,button("Stop generating"),plain]).status == .streaming,"Stop still blocks two completed-looking bubbles")
    check(paired([ask,box([text("intermediate")]),button("Worked for 1m 12s"),marked]).answer == answer,
          "a bounded final message can follow a Work Mode progress section")
    check(paired([ask,button("Working"),text("unscoped text"),marked]).answer == nil,"do not merge arbitrary progress and a final answer")
    check(paired([ask,text("interleaved"),box([text("Answer"),button("Good response")])]).answer == nil,
          "do not flatten unscoped commentary into a complete answer between two message boxes")
    check(paired([box([q,button("Edit")]),plain],sawStop:false).answer == answer,
          "the independent Edit and Copy pair remains valid without Stop")
    check(paired([ask,button("Show activity"),plain]).answer == nil,"generic Copy cannot certify a piece of tool output")
    check(paired([ask,marked,marked]).answer == nil,"multiple answers cannot be joined")
    check(paired([ask,box([text("user message"),button("Edit")])]).answer == nil,"a second editable prompt is not a response")
    check(paired([ask,box([text("old"),button("Copy message")]),text("other")]).answer == nil,
          "a control preceding more text is not a completion marker")
    check(paired([text("You said:"),q,text("ChatGPT said:"),text("Answer."),button("Copy")]).answer == "Answer.",
          "standalone speaker captions need not use heading roles")
    check(paired([]).status == .noText,"distinguish a missing transcript from failure to find the submitted text")
    var recent = DesktopReplyHistory()
    for _ in 0..<20 {
        recent.record(.waiting,newTurn:true)
        for i in 0..<50 { recent.record(i%2 == 0 ? .streaming : .noFinish,newTurn:false) }
    }
    check(recent.turns.count == 4 && recent.turns.allSatisfy { $0.count == 12 && $0.first == .waiting && $0.last == .noFinish },
          "the status history stays bounded even when the reader oscillates")

    let oldBubble = ChatFixture("AXGroup",label:"You said: "+question,children:[])
    let previous = ChatScan.inspect([oldBubble],page:page,route:"test",before:nil,prompt:nil,deadline:Date().addingTimeInterval(2))
    let replay = ChatScan.inspect([button("Good response"),heading("ChatGPT said: old answer"),oldBubble],page:page,
                                  route:"test",before:previous.baseline,prompt:question,deadline:Date().addingTimeInterval(2))
    check(oldBubble.reads == 0 && replay.answer == nil,"an already visible label-only bubble is not a fresh submission")

    for app in [Policy.codexID,Policy.claudeID] {
        let name = Policy.defaults[app]!
        let path = root.appendingPathComponent("rendered-"+app)
        let r = Recorder(options:Options(["--show"]),base:path,simulated:true)
        r.appear()
        r.simulateAccess(true,screen:true)
        r.policy.apps = [app:name]
        r.policy.docs = false; r.policy.slackWeb = false; r.policy.tools = []
        r.policy.replyScope = .agents
        check(r.policy.collectReplies && !r.policy.readChatGPT,"local transcript consent alone cannot authorize visible ChatGPT chats")
        r.policy.visibleChatGPT = true
        if app == Policy.codexID { try render(r,"desktop-opt-in") }
        r.confirmSetup()
        let key = FieldID(pid:810,field:editor,context:app,composer:place)
        func field(_ value: String) { r.observe(.field(key,name,snap(value),true)) }
        func send(_ prompt: String, baseline: Bool = true) {
            field("")
            if baseline { r.acceptDesktopSample(start,key:key,expected:nil,now:Date()) }
            var typed = ""
            for character in prompt { typed.append(character); field(typed) }
            field("")
        }
        send(question+" ")
        let id = r.entries.first!.id
        let sample = app == Policy.codexID ? result : capture(claude)
        let t = Date()
        func read(_ x: DesktopReplySample,_ after: Double, for prompt: UUID) {
            r.acceptDesktopSample(x,key:key,expected:prompt,now:t.addingTimeInterval(after))
        }
        let prefix = DesktopReplySample(.checking,user:sample.user,answer:"partial",route:"test")
        read(prefix,0,for:id); read(sample,1.4,for:id); read(sample,2,for:id)
        check(!r.entries.contains(where:{ $0.method.isReply }),"\(name) streaming fragments stay provisional")
        read(sample,3,for:id); read(sample,5,for:id)
        let saved = r.entries.filter { $0.method.isReply }
        check(saved.count == 1 && saved.first?.text == answer && saved.first?.replyTo == id &&
              saved.first?.method == .visibleResponse,"\(name) keeps one stable linked answer with no transcript")
        check(r.lastDesktopNote?.contains("saved") == true,"\(name) shows the result")
        let log = path.appendingPathComponent("Projects/"+r.project!.id.uuidString+"/Last"+(app == Policy.codexID ? "ChatGPT" : "Claude")+"Reply.json")
        try check(String(decoding:Data(contentsOf:log),as:UTF8.self) == "\"saved\"","diagnostic contains only a status code")
        r.setIncluded(id,false)
        check(r.exportRecords.isEmpty,"visible answers stay out when the prompt is excluded")
        r.setIncluded(id,true)
        // A later direct session signal must upgrade the existing row,
        // retaining the participant's exclusion instead of exporting twice.
        if app == Policy.codexID, let earlier = saved.first {
            r.setIncluded(earlier.id,false)
            let sessions = path.appendingPathComponent("sessions")
            try Vault.makePrivate(sessions)
            let file = sessions.appendingPathComponent("rollout-confirm.jsonl")
            let stamp = Date().addingTimeInterval(0.1)
            try append(row(["type":"session_meta","payload":["source":"desktop","id":UUID().uuidString]]),to:file)
            try append(event(question,at:stamp),to:file)
            try append(row(["type":"event_msg","timestamp":Date.ISO8601FormatStyle(includingFractionalSeconds:true).format(stamp.addingTimeInterval(0.1)),
                            "payload":["type":"agent_message","phase":"final_answer","message":answer]]),to:file)
            r.pollHistories(drain:true)
            let confirmed = r.entries.filter { $0.method.isReply }
            check(confirmed.count == 1 && confirmed.first?.method == .response && confirmed.first?.id == earlier.id &&
                  confirmed.first?.replyTo == id && r.exportRecords.count == 1,"late desktop transcript upgrades one answer and preserves review")
            r.setIncluded(earlier.id,true)
        }
        if app == Policy.codexID {
            let original = "and it should work after this right? why wouldn't the original check be sufficient?"
            let visible = ["Yes! Both settings are enabled now, and I can see Write detected Response in progress for your latest prompt.",
                           "The original checkbox covered local agent transcripts. This particular ChatGPT conversation doesn't appear in those transcripts, so it needs the desktop reader. I agree that distinction was unnecessarily confusing.",
                           "I've consolidated both into one selector in build 29. You're still running build 28, which should already work with both options enabled.",
                           "Live capture test — the silver kite landed beside a yellow bicycle. 🪁",
                           "Let's see if this entire response appears as one saved reply. Keep this chat focused for five seconds after I finish."]
            send(original+" ")
            let testID = r.entries.first!.id
            let userBubble = box([text(original),box([button("Copy")])])
            let assistantBubble = box(visible.map { ChatFixture("AXParagraph",children:[text($0)]) }+[button("Copy")])
            func renderTest(_ nodes: [ChatFixture], _ stopped: Bool) -> DesktopReplySample {
                ChatScan.inspect([box([prior,userBubble]+nodes)],page:page,route:"test",before:start.baseline,
                                 prompt:original+" ",deadline:Date().addingTimeInterval(2),sawStop:stopped)
            }
            let generating = renderTest([button("Stop generating")],false)
            read(generating,6,for:testID)
            let final = renderTest([assistantBubble],generating.stopControl)
            read(final,7,for:testID); read(final,9,for:testID)
            let matches = r.reviewRecords.filter { $0.first.replyTo == testID }
            check(matches.count == 1 && matches.first?.first.text == visible.joined(separator:"\n\n"),
                  "the five-paragraph kite reply appears exactly once in review for a simulated unlabeled layout")
            r.remove(testID)
        }
        send(question,baseline:false)
        check(r.lastDesktopNote?.contains(app == Policy.codexID ? "new turn" : "baseline") == true,
              "only Work can start a watch without a transcript")
        send(question)
        let next = r.entries.first!.id
        read(sample,6,for:next)
        r.pause(); r.start(); field("")
        read(sample,8,for:next); read(sample,10,for:next)
        check(r.entries.filter { $0.method.isReply }.count == 1,"pause invalidates delayed reads for \(name)")
        send(question)
        let focusID = r.entries.first!.id
        read(sample,11,for:focusID)
        r.changeFocus()
        read(sample,13,for:focusID)
        field("")
        read(sample,14,for:focusID)
        check(!r.entries.contains { $0.replyTo == focusID },"focus return must reestablish a stable answer")
        read(sample,16,for:focusID)
        check(r.entries.filter { $0.replyTo == focusID }.count == 1,"return to the same conversation can finish a match")
        r.remove(focusID)
        send(question)
        let gapID = r.entries.first!.id
        read(DesktopReplySample(.streaming,route:"test"),20,for:gapID)
        read(sample,21,for:gapID)
        r.observe(.unavailable(key.pid,"briefly absent"),now:t.addingTimeInterval(24))
        check(r.lastDesktopNote?.contains("regain focus") == true,"an empty composer gap suspends a pending turn")
        read(sample,25,for:gapID)
        field("")
        read(sample,26,for:gapID)
        check(!r.entries.contains { $0.replyTo == gapID },"a missing composer invalidates the provisional answer")
        read(sample,28,for:gapID)
        check(r.entries.filter { $0.replyTo == gapID }.count == 1,"a reverified editor can recover after a temporary accessibility gap")
        r.remove(gapID)
        if app == Policy.codexID {
            send("New review-only question")
            let target = r.entries.first!
            let recovered = "A demonstration with two paragraphs.\n\nA blue boat. ⛵"
            check(r.attachReviewReply(" ",to:target) != nil,"blank review answer refused")
            check(r.attachReviewReply("token=example",to:target) != nil,"sensitive review answer refused")
            r.setIncluded(target.id,false)
            check(r.attachReviewReply(recovered,to:target) != nil,"excluded prompt unavailable")
            r.setIncluded(target.id,true)
            r.reviewing = true
            try render(r,"missing-chat-reply")
            check(r.attachReviewReply(recovered,to:target) == nil,"manual reply saved")
            try render(r,"reviewed-chat-reply")
            r.reviewing = false
            let linked = r.reviewRecords.filter { $0.first.replyTo == target.id }
            check(linked.count == 1 && linked.first?.first.text == recovered &&
                  linked.first?.first.userAttached == true,"manual reply keeps exact text and provenance")
            let manual = try JSONSerialization.jsonObject(with:JSONEncoder().encode(linked[0])) as! [String:Any]
            check(manual["method"] as? String == "user_attached_reply" && manual["role"] as? String == "assistant" &&
                  manual["replyTo"] as? String == target.id.uuidString && manual["text"] as? String == recovered,
                  "manual entries are never counted as automatic in exported data")
            check(r.attachReviewReply(recovered,to:target) != nil,"manual duplicate refused")
            r.remove(target.id)
            check(!r.entries.contains { $0.replyTo == target.id },"deleting a prompt deletes its manual reply")
        }
        send(question)
        let missID = r.entries.first!.id
        read(DesktopReplySample(.streaming,route:"test"),29,for:missID)
        read(DesktopReplySample(.noFinish,route:"test"),30,for:missID)
        send(question)
        let trail = log.deletingLastPathComponent().appendingPathComponent("Recent"+(app == Policy.codexID ? "ChatGPT" : "Claude")+"Replies.json")
        let recentTurns = DesktopReplyHistory.read(trail).turns
        check(recentTurns.suffix(2) == [[.waiting,.streaming,.noFinish],[.waiting]],"a new prompt preserves the prior failure")
        let payload = String(decoding:try Data(contentsOf:trail),as:UTF8.self)
        check(!payload.contains(question) && !payload.contains(missID.uuidString) && !payload.contains(answer),
              "outcomes contain only codes, no content or identifiers")
        r.configure()
        r.policy.agentReplies = nil
        r.confirmSetup()
        check(!r.policy.readChatGPT && r.policy.visibleChatGPT == nil,"opt-out clears desktop reply consent")
        send(question)
        let offID = r.entries.first!.id
        read(sample,17,for:offID); read(sample,19,for:offID)
        check(!r.entries.contains { $0.replyTo == offID },"a desktop sample is ignored after opt-out")
        let destination = root.appendingPathComponent("answer-"+app+".jsonl")
        check(r.finishExport(to:destination),"visible chat export")
        let rows = try Data(contentsOf:destination).split(separator:10).map { try JSONSerialization.jsonObject(with:Data($0)) as! [String:Any] }
        let reply = rows.first { $0["role"] as? String == "assistant" }
        check(reply?["replyTo"] as? String == id.uuidString && reply?["text"] as? String == answer &&
              rows.contains(where:{ $0["id"] as? String == id.uuidString && $0["role"] as? String == "user" }),
              "\(name) visible answer and prompt survive JSONL export")
        print("   \(name) desktop visible fixture • \(saved.first?.text == answer ? answer.count : 0)/\(answer.count) exact characters")
    }
}

private func cliProgressChecks() throws {
    step("Public CLI narration stays with its final answer")
    let now = Date(), session = UUID()
    let stamp = Date.ISO8601FormatStyle(includingFractionalSeconds:true).format(now)
    var policy = Policy()
    policy.agentReplies = true
    var turn = AgentTurn()
    func read(_ object:[String:Any], _ source:CodexChannel? = nil) throws -> Entry? {
        var event = object
        event["timestamp"] = stamp
        return turn.consume(try row(event),tool:source == nil ? .claude : .codex,channel:source,
                            policy:policy,since:now.addingTimeInterval(-1),now:now)?.entry
    }
    func part(_ id:String, _ type:String, _ value:String, _ stop:String? = "tool_use") throws -> Entry? {
        var message:[String:Any] = ["role":"assistant","id":id,"content":[["type":type,"text":value]]]
        message["stop_reason"] = stop
        return try read(["type":"assistant","sessionId":session.uuidString,"message":message])
    }
    let q = try read(["type":"user","entrypoint":"cli","origin":["kind":"human"],"sessionId":session.uuidString,
                      "message":["role":"user","content":"What changed?"]])
    _ = try part("one","thinking","hidden")
    _ = try part("one","text","Checking the folder.")
    _ = try part("one","text","Checking the folder.")
    _ = try part("one","tool_use","private arguments")
    _ = try read(["type":"user","message":["role":"user","content":[["type":"tool_result","text":"private output"]]]])
    _ = try part("two","text","token=private")
    _ = try part("three","text","Found",nil)
    _ = try part("three","text","Found both files.",nil)
    let a = try part("four","text","Ready.\n\n🪁","end_turn")
    check(q != nil && a?.replyTo == q?.id && a?.text == "Ready.\n\n🪁" &&
          a?.progressMessages == ["Checking the folder.","Found both files."],"Claude split tool rows and message IDs")
    check(a?.fullResponse() == "Checking the folder.\n\nFound both files.\n\nReady.\n\n🪁" && q?.fullResponse() == nil,
          "the combined Claude Code reply excludes drafts, tools, sensitive blocks and repeated stream prefixes")
    for channel in [CodexChannel.terminal,.desktop] {
        turn = AgentTurn()
        func event(_ payload:[String:Any], _ kind:String = "event_msg") throws -> Entry? {
            try read(["type":kind,"payload":payload],channel)
        }
        _ = try event(["type":"user_message","message":"What changed?"])
        _ = try event(["type":"agent_message","message":"unfinished"])
        _ = try event(["type":"agent_message","message":"Checking.","phase":"commentary"])
        _ = try event(["type":"message","role":"assistant","phase":"commentary",
                       "content":[["type":"output_text","text":"Checking."]]],"response_item")
        _ = try event(["type":"agent_message","message":"arguments","phase":"commentary","recipient":"tool"])
        _ = try event(["type":"message","role":"assistant","phase":"commentary",
                       "content":[["type":"output_text","text":"Verified."]]],"response_item")
        let reply = try event(["type":"task_complete","last_agent_message":"Done."])
        check(reply?.text == "Done." && reply?.progressMessages == ["Checking.","Verified."],"legacy visible commentary only")
        for marker in [["hidden":true] as [String:Any],["recipient":"tool"],["phase":"commentary"]] {
            _ = try event(["type":"user_message","message":"New question"])
            var end = marker
            end["type"] = "task_complete"
            end["last_agent_message"] = "Private or unfinished"
            let denied = try event(end)
            let duplicate = try event(["type":"task_complete","last_agent_message":"Stale"])
            check(denied == nil && duplicate == nil,"a non-public completion cannot become the verified reply")
        }
        var typed = CodexItemTurn()
        typed.start(["turn_id":"t"],channel:channel,eligible:true)
        func item(_ type:String, _ phase:String, _ body:String) {
            let part:[String:Any] = ["type":type,"id":UUID().uuidString,"phase":phase,
                                     "content":[["type":type == "UserMessage" ? "text":"Text","text":body]]]
            _ = typed.item(["thread_id":session.uuidString,"turn_id":"t","item":part],channel:channel,thread:session,date:now)
        }
        item("UserMessage","","First")
        item("AgentMessage","commentary","Obsolete.")
        item("UserMessage","","Second")
        item("AgentMessage","commentary","Checking.")
        item("Reasoning","commentary","hidden")
        item("AgentMessage","partial_answer","partial")
        item("AgentMessage","commentary","Checking.")
        item("AgentMessage","final_answer","Done.")
        let done = typed.complete(["turn_id":"t","last_agent_message":"Done."],date:now)
        check(done?.entry.text == "Done." && done?.entry.progressMessages == ["Checking."],"typed progress resets on steering")
    }
}


@MainActor private func agentReplies(_ root: URL) throws {
    step("Opt-in agent replies, source boundaries, pause, deduplication and JSONL links")
    let base = root.appendingPathComponent("replies")
    let codex = base.appendingPathComponent("sessions/2026/12/29")
    let claude = base.appendingPathComponent("projects/-demo")
    try Vault.makePrivate(codex)
    try Vault.makePrivate(claude)
    let a = UUID(), b = UUID(), c = UUID(), d = UUID()
    let one = codex.appendingPathComponent("rollout-a.jsonl")
    let two = codex.appendingPathComponent("rollout-b.jsonl")
    let app = codex.appendingPathComponent("rollout-app.jsonl")
    let cc = claude.appendingPathComponent(c.uuidString+".jsonl")
    let ccApp = claude.appendingPathComponent(d.uuidString+".jsonl")
    let history = base.appendingPathComponent(".codex.jsonl")
    let claudeHistory = base.appendingPathComponent(".claude.jsonl")
    var now = Date().addingTimeInterval(0.25)
    var stamp: String { Date.ISO8601FormatStyle(includingFractionalSeconds:true).format(now.addingTimeInterval(0.1)) }
    func header(_ id: UUID, _ source: String = "cli") throws -> Data {
        try row(["type":"session_meta","payload":["source":source,"id":id.uuidString,"cwd":"/private/path"]])
    }
    func codexRow(_ payload: [String:Any], _ type: String = "event_msg") throws -> Data {
        try row(["timestamp":stamp,"type":type,"payload":payload])
    }
    func answer(_ text: String) throws -> Data {
        try codexRow(["type":"agent_message","phase":"final_answer","message":text])
    }
    func message(_ session: UUID, _ role: String, _ content: Any, reason: String? = nil,
                 origin: String? = "cli", side: Bool = false) throws -> Data {
        var body: [String:Any] = ["role":role,"content":content]
        body["stop_reason"] = reason
        var line: [String:Any] = ["timestamp":stamp,"type":role,"sessionId":session.uuidString,
                                  "isSidechain":side,"message":body,"uuid":UUID().uuidString]
        line["entrypoint"] = origin
        return try row(line)
    }
    func codeText(_ s: String) -> [[String:String]] { [["type":"text","text":s]] }
    // Exercise the same-millisecond case using one shared serialized clock.
    let since = now.addingTimeInterval(-1)
    var cli = Policy()
    cli.agentReplies = true; cli.apps.removeAll()
    var desktopOnly = Policy()
    desktopOnly.agentReplies = true; desktopOnly.tools.removeAll()
    var turn = AgentTurn()
    func parse(_ data: Data, _ policy: Policy, _ channel: CodexChannel? = nil) -> StreamMessage? {
        turn.consume(data,tool:channel == nil ? .claude : .codex,channel:channel,policy:policy,since:since,now:now)
    }
    let same = try codexRow(["type":"user_message","message":"Same tick"])
    try check(parse(same,cli,.terminal) != nil && parse(answer("same tick answer"),cli,.terminal)?.entry.text == "same tick answer",
              "same timestamp events use file order")
    check(parse(same,cli,.desktop) == nil && parse(same,desktopOnly,.terminal) == nil,"Codex source boundaries")
    try check(parse(message(c,"user","wrong app",origin:"desktop"),cli) == nil &&
              parse(message(c,"user","wrong cli"),desktopOnly) == nil,"Claude source boundaries")
    try check(parse(message(c,"user","allowed"),cli) != nil &&
              parse(message(d,"assistant",codeText("other session"),reason:"end_turn"),cli) == nil,
              "a different thread cannot supply a reply")
    turn = AgentTurn()
    _ = try parse(message(c,"user","another question"),cli)
    try check(parse(row(["type":"assistant","timestamp":stamp,"isSynthetic":true,"sessionId":c.uuidString,
                         "message":["role":"assistant","content":codeText("client notice"),"stop_reason":"end_turn"]]),cli) == nil,
              "synthetic Claude messages cannot be presented as model answers")
    turn = AgentTurn()
    _ = try parse(codexRow(["type":"task_started","turn_id":"t1"]),cli,.terminal)
    _ = parse(same,cli,.terminal)
    try check(parse(codexRow(["type":"task_complete","turn_id":"t2","last_agent_message":"wrong turn"]),cli,.terminal) == nil,
              "mismatched Codex turn boundaries drop the pair")
    try check(parse(event("old",at:since.addingTimeInterval(-10)),cli,.terminal) == nil &&
              parse(answer("too old"),cli,.terminal) == nil,"newly discovered historical files cannot introduce pre-consent pairs")
    _ = parse(same,cli,.terminal)
    _ = try parse(codexRow(["type":"agent_message","message":"older client"]),cli,.terminal)
    try check(parse(codexRow(["type":"task_complete"]),cli,.terminal)?.entry.text == "older client",
              "a legacy message waits for completion")

    _ = parse(same,cli,.terminal)
    _ = try parse(codexRow(["type":"agent_message","message":"working on this"]),cli,.terminal)
    _ = try parse(codexRow(["type":"function_call","arguments":"excluded"],"response_item"),cli,.terminal)
    try check(parse(codexRow(["type":"task_complete"]),cli,.terminal) == nil,
              "Codex CLI cannot export a progress message left over from before tool work")
    _ = parse(same,cli,.terminal)
    _ = try parse(codexRow(["type":"agent_message","phase":"commentary","message":"checking"]),cli,.terminal)
    try check(parse(codexRow(["type":"turn_complete","last_agent_message":"Ready"]),cli,.terminal)?.entry.text == "Ready",
              "Codex CLI picks the explicit last answer")
    func ccPart(_ id: String, _ content: Any, _ stop: String? = nil) throws -> Data {
        var msg: [String:Any] = ["id":id,"role":"assistant","content":content]
        msg["stop_reason"] = stop
        return try row(["type":"assistant","sessionId":c.uuidString,"timestamp":stamp,"message":msg])
    }
    turn = AgentTurn()
    _ = try parse(message(c,"user","Please explain."),cli)
    _ = try parse(ccPart("m1",codeText("First")),cli)
    _ = try parse(ccPart("m1",codeText("Second")),cli)
    try check(parse(ccPart("m1",[],"end_turn"),cli)?.entry.text == "First\nSecond",
              "Claude Code joins blocks for one ID with an empty stop record")
    _ = try parse(message(c,"user","Try again."),cli)
    _ = try parse(ccPart("m2",codeText("Start")),cli)
    try check(parse(ccPart("m2","Start here.","end_turn"),cli)?.entry.text == "Start here.",
              "Claude Code cumulative update does not duplicate a prefix")
    _ = try parse(message(c,"user","One more."),cli)
    _ = try parse(ccPart("m3",codeText("discard unfinished")),cli)
    _ = try parse(ccPart("m4",codeText("Last")),cli)
    try check(parse(row(["type":"system","sessionId":c.uuidString,"subtype":"turn_duration",
                         "timestamp":stamp,"isMeta":true]),cli)?.entry.text == "Last",
              "an explicit Claude Code turn end can complete only the latest message")
    _ = try parse(message(c,"user","Interrupted."),cli)
    _ = try parse(ccPart("m5",codeText("incomplete"),"max_tokens"),cli)
    try check(parse(ccPart("m5","residue","end_turn"),cli) == nil,"incomplete turns cannot create an answer")

    let page = AXUIElementCreateApplication(105), oldUser = AXUIElementCreateApplication(106)
    let newUser = AXUIElementCreateApplication(107)
    let cleared = Entry(id:UUID(),source:"Claude",method:.field,startedAt:now,updatedAt:now,
                        fragments:["Blue sky?"],edit:EditSummary(basis:.draft,revisions:9,end:.cleared))
    let bubble = ComposerLocation(window:page,role:"AXTextArea",identifier:"chat",bounds:nil)
    let key = FieldID(pid:99,field:AXUIElementCreateApplication(99),context:Policy.claudeID,composer:bubble)
    let baseChat = ChatBaseline(page:page,route:nil,tail:[oldUser])
    func screen(_ user: AXUIElement, _ reply: String, _ prompt: String = "Blue sky?", complete: Bool = true,
                other: Bool = false) -> DesktopReplySample {
        if other { return DesktopReplySample(.changed) }
        if !complete { return DesktopReplySample(.streaming) }
        if prompt != cleared.text { return DesktopReplySample(.noPrompt) }
        return DesktopReplySample(.checking,user:user,answer:reply)
    }
    var watch = DesktopReplyWatch(key:key,before:baseChat,prompt:cleared,at:now)!
    let rebuilt = FieldID(pid:99,field:AXUIElementCreateApplication(110),context:Policy.claudeID,composer:bubble)
    check(!watch.resume(in:rebuilt),"an unknown conversation cannot rebind to another field")
    let located = ChatBaseline(page:page,route:"thread",tail:[oldUser])
    var pending = DesktopReplyWatch(key:key,before:located,prompt:cleared,at:now)!
    let stop = ChatScan.inspect([ChatFixture("AXButton",label:"Stop generating")],page:page,route:"thread",
                                before:located,prompt:cleared.text,deadline:Date().addingTimeInterval(1))
    check(pending.observe(stop,at:now) == nil && pending.sawStop && pending.status == .streaming,
          "a stop control within the transcript carries its route")
    let first = DesktopReplySample(.checking,user:newUser,answer:"Sunlight.",route:"thread")
    let redraw = DesktopReplySample(.checking,user:rebuilt.field,answer:"Sunlight.",route:"thread")
    check(pending.observe(first,at:now) == nil && pending.resume(in:rebuilt) && pending.key == rebuilt,
          "a rebuilt editor can resume only under a known route in the same window")
    check(pending.observe(first,at:now.addingTimeInterval(2)) == nil &&
          pending.observe(redraw,at:now.addingTimeInterval(4)) == nil &&
          pending.observe(redraw,at:now.addingTimeInterval(6))?.text == "Sunlight.",
          "replacing an editor or bubble restarts the answer stability check")
    var mismatch = DesktopReplyWatch(key:key,before:located,prompt:cleared,at:now)!
    let other = DesktopReplySample(.checking,user:newUser,answer:"Sunlight.",route:"different")
    check(mismatch.resume(in:rebuilt) && mismatch.observe(other,at:now) == nil && mismatch.status == .changed,
          "replacing the editor must never move the match into a new conversation")
    let invalid = [screen(oldUser,"Old answer"),screen(newUser,"Other","Different"),screen(newUser,"Busy",complete:false),
                   screen(newUser,"Unrelated",other:true),screen(newUser,"Cut…"),screen(newUser,"token=private")]
    for (i,sample) in invalid.enumerated() {
        var watch = DesktopReplyWatch(key:key,before:baseChat,prompt:cleared,at:now)!
        check(watch.observe(sample,at:now) == nil && watch.observe(sample,at:now.addingTimeInterval(2)) == nil,
              "skip unsafe visible match \(i)")
    }
    let full = screen(newUser,"Sunlight scatters.")
    check(watch.observe(screen(newUser,"Sunlight"),at:now) == nil &&
          watch.observe(full,at:now.addingTimeInterval(2)) == nil,"a changing visible answer cannot be saved")
    let visible = watch.observe(full,at:now.addingTimeInterval(4))
    check(visible?.replyTo == cleared.id && visible?.method == .visibleResponse &&
          watch.observe(full,at:now.addingTimeInterval(6)) == nil,"one stable answer for the newly submitted draft")
    if let visible {
        let grouped = WritingRecord.group([visible,cleared])
        check(grouped.first?.quality.flags == [.visibleReply] && grouped.first?.quality.tier == .review,
              "visible text is distinguishable from session evidence")
        check(WritingRecord.group([visible]).isEmpty && WritingRecord.group([visible,cleared],excluding:[cleared.id]).isEmpty,
              "orphaned answers never reach export")
        check(WritingRecord.group([visible,cleared],excluding:[visible.id]).map(\.id) == [cleared.id],
              "a participant can omit just the answer")
    }
    check(!watch.active(at:now.addingTimeInterval(601)),"visible matches expire")

    try append(header(a),to:one)
    try append(event("before consent",at:now),to:one)
    try append(header(b),to:two)
    try append(header(UUID(),"desktop"),to:app)
    try append(message(c,"user","old question"),to:cc)
    try append(Data(),to:history)
    try append(Data(),to:claudeHistory)
    let r = Recorder(options:Options(["--show"]),base:base,simulated:true)
    r.appear()
    r.simulateAccess(true,screen:true)
    check(r.policy.allCodingAgents && !r.policy.readEarlierChatGPT && !Options(["--prompts-only"]).policy.collectReplies &&
          !TestSource.claude.policy.collectReplies,"only interactive setup offers all four clients by default")
    r.policy.replyScope = .off
    r.confirmSetup()
    now = Date().addingTimeInterval(0.05)
    try append(event("just a prompt",at:now),to:app)
    try append(answer("off response"),to:app)
    try append(message(c,"assistant",codeText("off response"),reason:"end_turn"),to:cc)
    r.pollHistories(drain:true)
    check(r.entries.map(\.text) == ["just a prompt"],"without opt-in only the existing prompt paths run")
    r.configure()
    r.policy.agentReplies = true
    r.cancelSetup()
    check(r.live && !r.policy.collectReplies,"cancelling setup restores the previous policy")
    r.configure()
    r.policy.agentReplies = true
    try render(r,"agent-setup")
    r.confirmSetup()
    // Rendering the setup window can take longer than the initial clock
    // offset. Post-consent events must be dated after the recorder starts.
    now = Date().addingTimeInterval(0.05)
    check(r.live && r.project?.policy.collectReplies == true,"the choice belongs to this project")
    try append(answer("old answer"),to:one)
    try append(message(c,"assistant",codeText("old answer"),reason:"end_turn"),to:cc)
    try append(codexRow(["type":"task_complete","last_agent_message":"from before"]),to:app)
    r.pollHistories(drain:true)
    check(r.entries.count == 1,"replies to pre-consent prompts are ignored")

    // Reverse the response order across two sessions with identical prompts.
    let question = "Count the kites."
    for id in [a,b] {
        try append(row(["ts":Int(now.timeIntervalSince1970),"text":question,"session_id":id.uuidString]),to:history)
    }
    r.pollHistories(drain:true)
    let ids = Array(r.entries.filter { $0.text == question }.map(\.id).reversed())
    check(ids.count == 2,"intentional equal prompts are preserved")
    try append(event(question,at:now),to:one)
    try append(event(question,at:now),to:two)
    try append(codexRow(["type":"agent_message","phase":"commentary","message":"Checking the two kites."]),to:two)
    try append(codexRow(["type":"reasoning","text":"private reasoning"],"response_item"),to:two)
    try append(codexRow(["type":"function_call_output","output":"private output"],"response_item"),to:two)
    let split = try answer("Two kites.")
    try append(split.prefix(14),to:two)
    r.pollHistories(drain:true)
    check(r.entries.count == 3,"history and session prompts deduplicate, partial lines stay pending")
    try append(split.dropFirst(14),to:two)
    try append(codexRow(["type":"task_complete","last_agent_message":"Two kites."]),to:two)
    r.pollHistories(drain:true)
    try append(codexRow(["type":"message","role":"assistant","phase":"final_answer",
                         "content":[["type":"output_text","text":"One kite."],["type":"reasoning","text":"private"]]],"response_item"),to:one)
    r.pollHistories(drain:true)
    check(ids.count == 2 && r.entries.first(where:{$0.text == "One kite."})?.replyTo == ids[0] &&
          r.entries.first(where:{$0.text == "Two kites."})?.replyTo == ids[1],"each reply points to its own terminal's prompt")
    check(r.entries.filter { $0.method.isReply }.count == 2,"duplicate delivery formats do not duplicate replies")
    check(r.entries.first { $0.text == "Two kites." }?.progressMessages == ["Checking the two kites."] &&
          r.entries.first { $0.text == "One kite." }?.progressMessages == nil,
          "only the correct terminal keeps public progress")
    let separate = r.transcripts.filter { $0.turns.contains { ids.contains($0.id) } }
    check(separate.count == 2 && separate.allSatisfy { $0.replyCount == 1 },
          "two CLI sessions with identical prompts stay in separate conversations")
    let desktop = "Summarize this."
    let codexKey = FieldID(pid:99,field:key.field,context:Policy.codexID,composer:bubble)
    for value in ["",desktop,""] { r.observe(.field(codexKey,Policy.chatName,snap(value),true)) }
    let draft = r.entries.first { $0.text == desktop }!.id
    try append(event(desktop,at:now),to:app)
    try append(codexRow(["type":"task_complete","last_agent_message":"Desktop summary."]),to:app)
    r.pollHistories(drain:true)
    check(r.entries.filter { $0.text == desktop }.count == 1 &&
          r.entries.first(where:{ $0.text == "Desktop summary." })?.replyTo == draft,"draft promotion preserves the desktop response link")

    try append(row(["timestamp":now.timeIntervalSince1970*1000,"display":"Explain it.","sessionId":c.uuidString]),to:claudeHistory)
    try append(message(c,"user","Explain it.",origin:nil),to:cc)
    try append(message(c,"assistant",[["type":"tool_use","text":"private"]],reason:"tool_use"),to:cc)
    try append(message(c,"user",[["type":"tool_result","content":"private"]]),to:cc)
    try append(message(c,"assistant",codeText("private subagent"),reason:"end_turn",side:true),to:cc)
    try append(message(c,"assistant",[["type":"thinking","thinking":"private reasoning"],
                       ["type":"text","text":"Answer 🪁"],["type":"text","text":"Second paragraph"]],reason:"end_turn"),to:cc)
    try append(message(d,"user","Desktop code",origin:"claude-desktop"),to:ccApp)
    try append(message(d,"assistant",codeText("Desktop code answer"),reason:"end_turn",origin:"claude-desktop"),to:ccApp)
    let sub = claude.appendingPathComponent(c.uuidString+"/subagents")
    try Vault.makePrivate(sub)
    let subfile = sub.appendingPathComponent(UUID().uuidString+".jsonl")
    try append(message(c,"user","private subagent"),to:subfile)
    try append(message(c,"assistant",codeText("private answer"),reason:"end_turn"),to:subfile)
    r.pollHistories(drain:true)
    let ccPrompt = r.entries.first { $0.text == "Explain it." }
    check(ccPrompt != nil && r.entries.filter { $0.text == "Explain it." }.count == 1 &&
          r.entries.first(where:{ $0.text == "Answer 🪁\nSecond paragraph" })?.replyTo == ccPrompt?.id,
          "Claude Code history and final answer linked through tool calls")
    check(r.entries.first(where:{$0.text == "Desktop code answer"})?.source == "Claude","local Desktop Code transcript")
    try append(message(c,"user","Late history",origin:nil),to:cc)
    try append(message(c,"assistant",codeText("Early answer"),reason:"end_turn"),to:cc)
    r.pollHistories(drain:true)
    check(!r.entries.contains { $0.text == "Late history" || $0.text == "Early answer" },
          "an unclassified transcript is held until confirmed")
    try append(row(["timestamp":now.timeIntervalSince1970*1000,"display":"Late history","sessionId":c.uuidString]),to:claudeHistory)
    r.pollHistories(drain:true)
    let late = r.entries.first { $0.text == "Late history" }
    check(late != nil && r.entries.first(where:{ $0.text == "Early answer" })?.replyTo == late?.id,
          "a later matching history record releases the linked answer")
    if let id = r.entries.first(where:{ $0.text == "Early answer" })?.id { r.setIncluded(id,false) }
    check(r.included.contains { $0.text == "Late history" } && !r.included.contains { $0.text == "Early answer" },
          "answer-only exclusion keeps the prompt")
    try append(event("No answer",at:now),to:one)
    try append(codexRow(["type":"turn_aborted"]),to:one)
    try append(answer("private aborted"),to:one)
    try append(event("Another question",at:now),to:two)
    try append(event("<system>private",at:now),to:two)
    try append(answer("private system response"),to:two)
    try append(event("Keep safe",at:now),to:app)
    try append(answer("token=private"),to:app)
    r.pollHistories(drain:true)
    check(!r.entries.contains(where:{$0.text.contains("private")}),"no reasoning, secrets, sidechains, aborts or synthetic context")
    try append(event("Waiting",at:now),to:one)
    r.pause()
    try append(answer("paused"),to:one)
    r.start()
    try append(answer("orphan after resume"),to:one)
    r.pollHistories(drain:true)
    check(!r.entries.contains { $0.text == "paused" || $0.text == "orphan after resume" },"pause erases turn links")
    if ids.count == 2 {
        r.setIncluded(ids[0],false)
        check(!r.included.contains { $0.text == "One kite." } && !r.exportRecords.contains { $0.preview == "One kite." },
              "excluding the prompt also excludes its answer")
        r.setIncluded(ids[0],true)
        check(r.included.contains { $0.text == "One kite." },"restoring the prompt restores an eligible reply")
        r.remove(ids[1])
        check(!r.entries.contains { $0.text == "Two kites." },"deleting a prompt also deletes its linked reply")
    }
    r.pause()
    let another = Recorder(options:Options(["--show"]),base:base,simulated:true)
    another.appear()
    another.reviewing = true
    try render(another,"agent-review")
    another.reviewing = false
    check(another.policy.collectReplies && !another.live && another.entries.contains { $0.replyTo == draft },
          "relaunch preserves the choice and stored links, not in-flight matches")
    another.configure(); another.policy.agentReplies = nil
    another.simulateAccess(true,screen:true); another.confirmSetup()
    now = Date().addingTimeInterval(0.05)
    try append(event("off again"),to:app)
    try append(answer("after opt out"),to:app)
    another.pollHistories(drain:true)
    check(another.entries.contains { $0.text == "off again" } && !another.entries.contains { $0.text == "after opt out" },"opt-out returns to prompts only")
    let destination = base.appendingPathComponent("..").appendingPathComponent("pairs.jsonl").standardizedFileURL
    check(another.finishExport(to:destination),"paired export")
    let raw = try Data(contentsOf:destination)
    let exported = try raw.split(separator:10).map { try JSONSerialization.jsonObject(with:Data($0)) as! [String:Any] }
    let replies = exported.filter { $0["role"] as? String == "assistant" }
    check(replies.count == 4 && replies.allSatisfy { answer in
        answer["kind"] as? String == "agent_response" && answer["submissionConfirmed"] as? Bool == false &&
            exported.contains { p in p["id"] as? String == answer["replyTo"] as? String && p["role"] as? String == "user" }
    },"every exported assistant row has an explicit non-human role and resolvable prompt link")
    let encoded = String(decoding:raw,as:UTF8.self)
    check(![a,b,c,d].contains { encoded.contains($0.uuidString) } && !encoded.contains("private") &&
          !encoded.contains("sessionId"),"provider metadata and filtered content never enter JSONL")
    another.configure()
    check(another.policy.allCodingAgents && !another.policy.readEarlierChatGPT && !another.live,"stage the new project without history or capture")
}

@MainActor private func portableSetups(_ root: URL) throws {
    step("Focus and Write setup files, scopes, local choices, cancellation and seven-day expiry")
    let fm = FileManager.default
    let focusURL = URL(fileURLWithPath:"Examples/Research-Focus.json")
    let writeURL = URL(fileURLWithPath:"Examples/Research-Write.json")
    let focus = try SetupFile.read(focusURL)
    let write = try SetupFile.read(writeURL)
    check(focus.focus && focus.name == "Research notes" &&
          focus.offered.apps == [Policy.signalID:"Signal"] && focus.offered.docs && focus.offered.tools.isEmpty &&
          focus.offered.manualAudio == nil && !focus.offered.collectReplies && !focus.offered.slackWeb,
          "original two-source Focus file never inherits Write defaults")
    check(!write.focus && write.offered.readChatGPT && write.offered.manualAudio == true &&
          write.offered.tools == Set(Tool.allCases) && !write.offered.readEarlierChatGPT,"Write example opens with only offered features")
    try check(SetupFile.parse(SetupFile.data(name:focus.name,policy:focus.offered,focus:true)) == focus,"re-sharing Focus preserves terms")
    for source in [focus,write] {
        var broad = source.offered
        broad.domains = ["extra.example.com"]
        check(!source.allows(broad),"cannot expand a setup's source list")
    }
    let base = root.appendingPathComponent("file-import")
    let store = try ProjectStore(root:base)
    var existing = Project(policy:Policy())
    existing.mode = .paused
    existing.openAtLogin = true
    existing.includeEstimates = false
    try store.write(existing)
    let vault = try store.vault(for:existing)
    let timestamp = Date(timeIntervalSince1970:1700000000)
    let regular = Entry(id:UUID(),source:"Notes",method:.field,startedAt:timestamp,updatedAt:timestamp,fragments:["previously saved writing"])
    try vault.put(regular)
    let r = Recorder(options:Options(["--show","--reinstall","--config",focusURL.path]),base:base,simulated:true)
    r.appear()
    check(r.setupFile == focus && r.configuring && !r.live && !r.refreshingAccess && r.policy == focus.offered &&
          r.simulatedResets.isEmpty && r.simulatedPrompts.isEmpty && r.audio == nil,"CLI file stages choices before permissions, repair or capture")
    try check(store.load() == existing && r.openAtLogin && !r.includeEstimates && !r.login.activeInTests,
              "import cannot change login, export preferences or existing project")
    try render(r,"focus-import")
    r.selectCodingAgents(true)
    check(!r.canChooseCodingAgents && r.policy == focus.offered && !r.policy.collectReplies,
          "a restricted setup cannot be broadened by the coding preset")
    r.simulateAccess(true,screen:true,test:.checking)
    r.confirmSetup()
    check(!r.live && !r.mayStart,"access is not participant agreement")
    r.policy.docs = false
    r.sourceSelectionChanged()
    let draft = store.pending(for:existing)
    check(draft?.policy.docs == false && draft?.setupFile == focus,"uncheck a source and retain its availability")
    let bad = root.appendingPathComponent("bad.json")
    let good = try String(contentsOf:focusURL,encoding:.utf8)
    for change in [
        good.replacingOccurrences(of:"\"signal\"",with:"\"meetings\""),
        good.replacingOccurrences(of:"\"signal\"",with:"\"docs\""),
        good.replacingOccurrences(of:"\"signal\"",with:"\"slack\""),
        good.replacingOccurrences(of:"\"days\": 7",with:"\"days\": 30"),
        good.replacingOccurrences(of:"\"days\": 7",with:"\"days\": 7, \"targets\": {\"docs\":[\"id\"]}"),
        good.replacingOccurrences(of:"\"days\": 7",with:"\"days\": 7, \"openAtLogin\": true"),
        good.replacingOccurrences(of:"Evaluation only",with:"Commercial"),
        good.replacingOccurrences(of:"\"days\": 7",with:"\"days\": 7, \"autoRecord\": true"),
        good.replacingOccurrences(of:"\"signal\"",with:"\"audio\""),String(repeating:" ",count:65536),"{bad"
    ] {
        try Data(change.utf8).write(to:bad)
        check(!r.importSetup(bad) && r.setupFile == focus && r.policy == draft?.policy && store.pending(for:existing) == draft,
              "invalid, wider, linked or unsupported Focus import leaves draft intact")
    }
    let link = root.appendingPathComponent("link.json")
    try fm.createSymbolicLink(at:link,withDestinationURL:focusURL)
    check(!r.importSetup(link),"setup symlinks refused")
    r.cancelSetup()
    try check(r.setupFile == nil && r.policy == existing.policy && r.entries == [regular] &&
              store.pending(for:existing) == nil && store.load() == existing,"cancel restores exact project and saved data")
    r.configure()
    check(r.importSetup(writeURL),"Write setup can be loaded while configuring")
    r.policy.earlierChatGPT = true
    r.policy.vision = false
    r.policy.domains = ["editor.example.org"]
    r.policy.apps["org.example.Custom"] = "Private label"
    check(!r.mayStart,"unlisted apps are not eligible")
    r.clearSetup()
    let out = root.appendingPathComponent("shared.json")
    try r.writeSetup(name:"Research",to:out)
    let sharing = try String(contentsOf:out,encoding:.utf8)
    for text in ["earlierChatGPT","openAtLogin","includeEstimates","Private label",existing.id.uuidString,regular.text,"sessionEvents","excluded","audioPreparation","permission"] {
        check(!sharing.contains(text),"no private project data or machine-specific settings in shared file")
    }
    let copy = try SetupFile.read(out)
    check(copy.name == "Research" && !copy.offered.vision && copy.offered.apps["org.example.Custom"] == "org.example.Custom" &&
          copy.offered.domains == r.policy.domains && copy.offered.readChatGPT && !copy.offered.readEarlierChatGPT,
          "round-trip custom identifiers, domains, disabled OCR and reply scope")
    do { try r.writeSetup(name:"Invalid",to:base.appendingPathComponent("Current.json")); check(false,"no setup exports inside project") }
    catch { try check(store.load() == existing,"manifest untouched") }
    for badName in ["site:*.example.org","site:accounts.example.org","site:app.slack.com","app:com.apple.Terminal",
                    "app:com.apple.Safari","app:../../x","something_unknown"] {
        let data = Data(sharing.replacingOccurrences(of:"site:editor.example.org",with:badName).utf8)
        check((try? SetupFile.parse(data)) == nil,"unsupported custom sources cannot enter through a file")
    }
    check(Options(["--config",out.path,"--record"]).error != nil &&
          Options(["--config",out.path,"--prompts-only"]).error != nil && Options(["--config"]).error != nil,
          "config cannot be combined with an automatic start flag")
    // Start with the state left by a login session that exited unexpectedly.
    // Quit & Reopen must not re-enable the old, broader set of sources.
    let interruptedBase = root.appendingPathComponent("interrupted-login-import")
    let interruptedStore = try ProjectStore(root:interruptedBase)
    var interrupted = existing
    interrupted.mode = .live
    try interruptedStore.write(interrupted)
    let staged = Recorder(options:Options(["--config",focusURL.path]),base:interruptedBase,simulated:true)
    staged.appear()
    staged.guidePermissions()
    try check(interruptedStore.load() == existing && staged.simulatedPrompts == [.accessibility],
              "save the interrupted session as paused before a permission restart")
    let restored = Recorder(options:Options(),base:interruptedBase,simulated:true)
    restored.appear()
    check(restored.configuring && !restored.live && restored.setupFile == focus && !restored.approvedSetup &&
          restored.policy == focus.offered && restored.permissionQueue == [.accessibility,.screen],
          "Quit & Reopen restores the imported scope and guide without recording the previous project's sources")
    r.cancelSetup()
    r.configure()
    check(r.importSetup(focusURL),"Focus import works again after cancellation")
    r.policy.apps.removeAll()
    r.sourceSelectionChanged()
    let resumed = Recorder(options:Options(),base:base,simulated:true)
    resumed.appear()
    check(resumed.configuring && resumed.setupFile == focus && resumed.policy.docs && resumed.policy.apps.isEmpty &&
          !resumed.live && !resumed.approvedSetup,"unconfirmed import survives a relaunch without consent")
    resumed.simulateAccess(true,screen:true,test:.checking)
    resumed.approvedSetup = true
    resumed.confirmSetup()
    check(resumed.live && resumed.project?.id == existing.id && resumed.project?.setupFile == focus,
          "approved choices take effect and preserve the project")
    check(!resumed.importSetup(writeURL) && resumed.setupFile == focus,"live setup import refused")
    let time = Date()
    resumed.observe(.document(target))
    resumed.accept(pages(["Earlier text"]),at:time,activity:5,scroll:99)
    resumed.accept(pages(["Earlier text sample edit"]),at:time.addingTimeInterval(0.7),activity:0.09,scroll:99)
    resumed.pause()
    check(resumed.entries.count == 2 && resumed.included == [regular],"new Focus excerpts start excluded without changing old selections")
    let reopened = Recorder(options:Options(),base:base,simulated:true)
    check(reopened.entries.count == 2 && reopened.setupFile == focus && !reopened.live,"Focus choices and exclusions persist")
    check(reopened.expireFocus(now:time.addingTimeInterval(6*86400)) && reopened.entries.count == 2,"no early deletion")
    try check(reopened.expireFocus(now:time.addingTimeInterval(8*86400)) && reopened.entries == [regular] &&
              vault.all() == [regular] && reopened.excluded.isEmpty,"expiry removes only Focus rows in memory and on disk")
}

@MainActor private func guidedAccess(_ root: URL) throws {
    step("One permission guide for writing, Meet, playback and mic, with no real TCC changes")
    let base = root.appendingPathComponent("guide")
    let url = URL(fileURLWithPath:"Examples/Research-Write.json")
    let r = Recorder(options:Options(["--config",url.path]),base:base,simulated:true)
    r.appear()
    check(r.pendingAccess == [.accessibility,.screen,.microphone] && r.missingAccess == [.accessibility,.screen],
          "Docs and Meet share both permissions, Whisper skips Speech")
    r.simulateAudioAccess(SetupAccess(whisper:false))
    check(r.pendingAccess == [.accessibility,.screen,.microphone,.speech],"speech permission for Apple Speech builds")
    r.guidePermissions()
    r.advancePermissions()
    check(r.simulatedPrompts == [.accessibility] && !r.live && r.audio == nil,"no repeated request while waiting for Accessibility")
    r.simulateAccess(true,screen:false)
    r.advancePermissions()
    check(r.simulatedPrompts == [.accessibility,.screen],"one screen prompt after AX")
    try render(r,"write-guide")
    let next = Recorder(options:Options(),base:base,simulated:true)
    next.simulateAudioAccess(SetupAccess(whisper:false))
    next.simulateAccess(true,screen:true)
    next.appear()
    next.advancePermissions()
    check(next.simulatedPrompts == [.microphone] && !next.live && !next.approvedSetup && next.audio == nil,
          "Quit and Reopen continues with the remaining grant, without starting")
    next.simulateAudioAccess(SetupAccess(microphone:.denied,whisper:false))
    next.advancePermissions()
    check(next.simulatedPrompts == [.microphone,.speech],"denial never restarts a prompt")
    next.simulateAudioAccess(SetupAccess(microphone:.denied,speech:.available,whisper:false))
    next.advancePermissions()
    next.approvedSetup = true
    check(next.permissionQueue.isEmpty && next.mayStart && next.pendingAccess == [.microphone],"unavailable mic does not block writing")
    next.confirmSetup()
    next.guidePermissions()
    check(next.live && next.audio == nil && next.simulatedPrompts.count == 2,"guide never records or requests outside setup")
    next.pause()
    let solo = Recorder(options:Options(),base:root.appendingPathComponent("audio-only-guide"),simulated:true)
    solo.appear()
    var only = Options(["--prompts-only"]).policy
    only.tools = []
    only.manualAudio = true
    solo.policy = only
    solo.prepareAudio(.voice)
    check(solo.accessChecklist == [.microphone] && solo.missingAccess.isEmpty,"mic alone never requests screen or AX")
    try render(solo,"voice-guide")
    solo.prepareAudio(.safari)
    check(solo.accessChecklist == [.screen] && solo.missingAccess == [.screen],"manual playback can repair screen without AX or mic")
    solo.prepareAudio(.meet)
    solo.guidePermissions()
    solo.stopPermissionGuide()
    solo.advancePermissions()
    check(solo.simulatedPrompts == [.accessibility] && solo.permissionQueue.isEmpty && solo.audio == nil,"guide can be stopped")
    solo.policy = Options(["--prompts-only"]).policy
    solo.sourceSelectionChanged()
    solo.guidePermissions()
    check(solo.accessChecklist.isEmpty && solo.simulatedPrompts.count == 1,"CLI skips all prompts")
}

@MainActor private func signalRecording(_ root: URL) throws {
    step("Signal composer identification, two conversations, corrections, review and JSONL")
    let window = CGRect(x:-1000,y:90,width:1000,height:710)
    let box = CGRect(x:-940,y:672,width:874,height:96)
    typealias Node = SignalComposer.Node
    let input = Node(role:"AXTextArea",classes:["ql-editor"])
    let area = Node(role:"AXWebArea")
    let path = [input,Node(role:"AXGroup"),Node(role:"AXGroup",classes:["module-composition-input"]),
                Node(role:"AXGroup",subrole:"AXCustomSection"),area]
    check(SignalComposer.accepts(path,field:box,web:window) &&
          SignalComposer.accepts([input,area],field:box,web:window),"Signal composer and flattened Quill markup")
    check(!SignalComposer.accepts([Node(role:"AXTextArea"),area],field:box,web:window) &&
          !SignalComposer.accepts(path,field:box.offsetBy(dx:0,dy:-400),web:window) &&
          !SignalComposer.accepts(Array(path.dropLast()),field:box,web:window),"reject generic, top-of-window and unverified editors")
    for unsafe in [Node(role:"AXGroup",subrole:"AXSearchField"),Node(role:"AXDialog"),
                   Node(role:"AXGroup",classes:["module-composition-input__input--view-once-active"]),
                   Node(role:"AXGroup",classes:["ConversationView__timeline"]),
                   Node(role:"AXGroup",classes:["EditProfile"]),Node(role:"AXSecureTextField")] {
        var copy = path
        copy.insert(unsafe,at:1)
        check(!SignalComposer.accepts(copy,field:box,web:window),"skip non-message, history and view-once controls")
    }
    check(SignalComposer.normalized("Type a message",count:0) == "" &&
          SignalComposer.normalized("",count:4) == nil &&
          SignalComposer.normalized("Hi!",count:4) == "Hi!" &&
          SignalComposer.normalized("short",count:10) == nil,"placeholder and inconsistent frames")
    let policy = TestSource.signal.policy
    check(policy.apps == [Policy.signalID:"Signal"] && policy.needsAccess && !policy.needsScreen &&
          !policy.hasAgents && policy.tools.isEmpty && !policy.docs && !policy.slackWeb &&
          Policy().apps[Policy.signalID] == nil,"Signal is separately selectable and uses only Accessibility")
    let data = try SetupFile.data(name:"Signal sample",policy:policy)
    let file = root.appendingPathComponent("signal-only.json")
    try data.write(to:file)
    let base = root.appendingPathComponent("signal-writing")
    let r = Recorder(options:Options(["--config",file.path]),base:base,simulated:true)
    r.appear()
    check(r.accessChecklist == [.accessibility] && !r.mayStart,"Signal setup requires only effective AX and confirmation")
    r.simulateAccess(true,screen:false)
    r.approvedSetup = true
    r.confirmSetup()
    check(r.live && !r.canTranscribe && r.policy.apps == policy.apps,"Signal-only session has no audio or agent readers")
    let location = ComposerLocation(window:AXUIElementCreateApplication(730),role:"AXTextArea",identifier:"input",bounds:box)
    let a = FieldID(pid:730,field:AXUIElementCreateApplication(731),context:Policy.signalID,
                    composer:location,signalContainer:AXUIElementCreateApplication(732))
    var b = a
    b.signalContainer = AXUIElementCreateApplication(733)
    let c = FieldID(pid:a.pid,field:AXUIElementCreateApplication(734),context:a.context,
                    composer:location,signalContainer:a.signalContainer)
    check(a != b && !a.sameComposer(as:b) && !a.matchesReturningEditor(b,allowRedraw:true) && !a.sameComposer(as:c),
          "reusing a position or a field in a different conversation cannot join drafts")
    var clock = Date()
    func update(_ key: FieldID, _ text: String, active: Bool = true) {
        clock.addTimeInterval(0.12)
        r.observe(.field(key,"Signal",snap(text),active),now:clock)
    }
    update(a,"\n",active:false)
    update(a,"Blue kitse\n")
    update(a,"Blue kites\n")
    update(a,"Blue kites 🚀\nLine two\n")
    update(a,"\n")
    update(a,"Another message\n")
    update(b,"Another message from before\n",active:false)
    update(b,"Another message from before + new words\n")
    r.pause()
    update(b,"Must not appear")
    check(Set(r.entries.map(\.text)) == Set(["Blue kites 🚀\nLine two","Another message"," + new words"]) &&
          r.entries.count == 3,"Unicode, corrections, multiline draft, clear, second draft, switch, prefill and pause")
    check(r.reviewRecords.allSatisfy { $0.source == "Signal" && $0.turnId == nil && $0.kind != .prompt } &&
          r.reviewRecords.filter { $0.kind == .draft }.count == 2,"drafts are not labeled as confirmed sends or assistant interactions")
    let out = root.appendingPathComponent("signal-output.jsonl")
    check(r.finishExport(to:out),"Signal observations export normally")
    let text = try String(contentsOf:out,encoding:.utf8)
    check(!text.contains("from before") && !text.contains("Must not") && !text.contains("\"role\"") &&
          !text.contains("conversationId") && !text.contains(Policy.signalID) &&
          text.split(separator:"\n").count == 3,"no other text, app metadata or invented roles in JSONL")
}

@MainActor private func signalDelayedActivity(_ root: URL) throws {
    step("Signal typing across a delayed first key and a delayed space")
    let base = root.appendingPathComponent("signal-delayed")
    let options = Options(["--record","--no-vision","--app",Policy.signalID])
    var r = Recorder(options:options,base:base,simulated:true)
    r.appear()
    let key = FieldID(pid:730,field:AXUIElementCreateApplication(731),context:Policy.signalID,
                      composer:ComposerLocation(window:AXUIElementCreateApplication(732),role:"AXTextArea",
                                                identifier:nil,bounds:nil),signalContainer:AXUIElementCreateApplication(733))
    let origin = Date()
    func read(_ value: String, _ ms: Int, _ age: Int, editor: FieldID? = nil, beganEmpty: Bool = false) {
        var sample = snap(value)
        sample.activityAge = Double(age)/1000
        sample.signalStartedEmpty = beganEmpty
        r.observe(.field(editor ?? key,"Signal",sample,age < 850),now:origin.addingTimeInterval(Double(ms)/1000))
    }
    // Simulate a clock update between edits, while AX still exposes the
    // previous value. Neither the first letter nor the space is prefill.
    let prefix = "a" + String(String(repeating:" sample sentence",count:5).prefix(77))
    let suffix = "blue kites land in a green field today"
    let phrase = prefix + " " + suffix
    read("",0,4500)
    read("a",100,4600)
    read("a",245,15)
    for n in 2...prefix.count { read(String(prefix.prefix(n)),300+(n-2)*140,25) }
    let boundary = 300+(prefix.count-2)*140
    read(prefix+" ",boundary+95,930)
    read(prefix+" ",boundary+240,15)
    for n in 1...suffix.count { read(prefix+" "+String(suffix.prefix(n)),boundary+330+(n-1)*125,30) }
    read("",boundary+5500,40)
    check(r.entries.count == 1 && r.entries.first?.text == phrase && r.entries.first?.edit?.basis == .draft &&
          r.entries.first?.edit?.interruption == nil,"Signal keeps the leading character and internal space in one draft")
    let out = root.appendingPathComponent("signal-delayed.jsonl")
    check(r.finishExport(to:out),"delayed Signal draft exports")
    let lines = try String(contentsOf:out,encoding:.utf8).split(separator:"\n")
    check(lines.count == 1 && lines.first?.contains(phrase) == true,"one uninterrupted Signal draft in JSONL")

    r = Recorder(options:options,base:root.appendingPathComponent("signal-edges"),simulated:true)
    r.appear()
    let blank = ["ql-editor","ql-blank"]
    check(SignalComposer.blankEditor(blank,count:0) && !SignalComposer.blankEditor(blank,count:nil)
          && !SignalComposer.blankEditor(blank,count:1) && !SignalComposer.blankEditor(["ql-editor"],count:0)
          && !SignalComposer.blankEditor(["ql-blank"],count:0),"both Quill markers and a zero count required")
    read("a",0,50,beganEmpty:true)
    read("alpha",100,40)
    read("",200,30)
    check(r.entries.map(\.text) == ["alpha"],"first key during the verified blank editor read is captured")
    r.changeFocus()
    read("a",500,40)
    read("alpha",620,40)
    read("",710,10)
    check(r.entries.first?.text == "lpha" && r.entries.first?.edit?.basis == .insertion,
          "a single prefilled letter remains outside a new insertion even with recent activity")
    r.changeFocus()
    read("b",900,4500,beganEmpty:true)
    read("b",1045,20)
    read("blue",1150,95)
    read("",1250,50)
    check(r.entries.first?.text == "blue","a first key during verification can also await the activity clock")
    let n = r.entries.count
    func pending(_ ms: Int) {
        read("",ms,2000)
        read("z",ms+90,2090)
        read("z",ms+240,20)
    }
    pending(1500)
    read("z",1800,50)
    read("",1850,40)
    pending(2100)
    r.pause()
    r.start()
    pending(2600)
    var other = key
    other.signalContainer = AXUIElementCreateApplication(735)
    read("zoom",2900,50,editor:other)
    r.changeFocus()
    check(r.entries.count == n,"repeats, clearing, pausing and a different conversation cannot validate a pending key")
    pending(3200)
    for ms in [3600,3800,4000] { read("z",ms,40) }
    read("zoom",4080,25)
    read("",4150,15)
    check(r.entries.count == n + 1 && r.entries.first?.text == "oom","expired character cannot be reclaimed")
    pending(4300)
    read("t",4600,20)
    r.stop()
    check(!r.entries.contains { $0.text.contains("z") },"a different letter cannot validate the tentative one")
}

@main struct Checks {
    @MainActor static func main() async throws {
        umask(0o077)
        if CommandLine.arguments.dropFirst().first == "--reply-layout" {
            guard CommandLine.arguments.count == 3 else { print("Usage: ./test.sh --reply-layout ChatGPTReplyLayout.json"); exit(2) }
            let url = URL(fileURLWithPath:CommandLine.arguments[2])
            let info = try url.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink == false, (info.fileSize ?? .max) <= 32768,
                  let facts = try? JSONDecoder().decode([String].self,from:Data(contentsOf:url)),
                  let sample = ChatScan.replayLayout(facts) else {
                print("No complete build 37 matcher trace in this layout."); exit(2)
            }
            print("Replayed structural match · \(sample.status.rawValue) · whole prompt \(sample.wholeUserBubble) · answer \(sample.answer != nil)")
            return
        }
        let root = URL(fileURLWithPath:FileManager.default.currentDirectoryPath).appendingPathComponent("build/test-\(UUID().uuidString)")
        try Vault.makePrivate(root)
        defer { try? FileManager.default.removeItem(at:root) }
        fields(); policies()
        try portableSetups(root)
        try guidedAccess(root)
        try signalRecording(root)
        try signalDelayedActivity(root)
        try await speechChecks(root)
        try await automaticCallChecks(root)
        try await localWhisperCheck(root)
        nativeSuggestions()
        localParagraphs()
        try logs(root)
        try cliProgressChecks()
        try agentReplies(root)
        try typedDesktopTurns(root)
        try typedCLITurns(root)
        try codexHookReplies(root)
        try workConversation(root)
        openCLIStyleList()
        try completedWorkReply(root)
        try liveChatUpdates(root)
        try finalAgentPrompts(root)
        try unmatchedDesktopPrompts(root)
        try backgroundWorkReplies(root)
        try earlierChatHistory(root)
        try numberedClaudeReplies(root)
        try replySettings(root)
        chatLayouts()
        exerciseReplySurface()
        try adjacentChatReplies(root)
        try desktopResponses(root)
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
        try sharedSessions(root)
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
        try delayedBatchEdits(root)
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

// All nodes and messages in this file are generated. The common tests run
// against both the standalone macOS smoke test and DiffData Write itself.
private final class ReplyFixture: DDVisibleNode {
    static var sequence: pid_t = 54000
    let identity: AXUIElement
    var traits: ChatTraits?
    var chatBounds: CGRect?
    var pageURL: URL?
    weak var parentInChat: ReplyFixture?
    var historyItems: [ReplyFixture]?
    var childrenInChat: [ReplyFixture]? = [] {
        didSet { childrenInChat?.forEach { $0.parentInChat = self } }
    }
    var visibleItems: [ReplyFixture]? {
        didSet { visibleItems?.forEach { $0.parentInChat = self } }
    }
    var label = ""
    var raw: String?
    var ranged: String?
    var reads = 0
    func chatLabel() -> String { reads += 1; return label }
    func chatValue() -> String? { reads += 1; return raw }
    func rangedText() -> String? { reads += 1; return ranged }
    init(_ role: String, _ frame: CGRect? = nil, _ text: String? = nil) {
        Self.sequence += 1
        identity = AXUIElementCreateApplication(Self.sequence)
        traits = ChatTraits(role:role)
        chatBounds = frame
        raw = text
    }
}

private func exerciseReplySurface() {
    let frame = CGRect(x:50,y:40,width:1200,height:740)
    let page = ReplyFixture("AXWebArea",frame)
    let pane = ReplyFixture("AXTable",CGRect(x:350,y:145,width:700,height:480))
    let input = ReplyFixture("AXTextArea",CGRect(x:400,y:660,width:600,height:60))
    let old = ReplyFixture("AXStaticText",nil,"Earlier reply")
    let side = ReplyFixture("AXGroup",CGRect(x:50,y:50,width:260,height:625))
    side.traits?.subrole = "AXLandmarkNavigation"
    let hidden = ReplyFixture("AXStaticText",nil,"Sidebar content")
    side.visibleItems = [hidden]
    page.visibleItems = [side,pane,input]
    pane.visibleItems = [old]
    let deadline = Date().addingTimeInterval(3)
    typealias Slice = DDVisibleSlice<ReplyFixture>
    func find(_ hit: (CGPoint) -> ReplyFixture?) -> Slice? {
        DDReplyLocator.find(editor:input,page:page.identity,frame:frame,deadline:deadline,hit:hit)
    }
    precondition(find({ _ in hidden }) == nil, "No sidebar")
    precondition(find({ _ in input }) == nil, "No composer")
    precondition(find({ _ in nil }) == nil, "No guess without hit testing")
    let other = ReplyFixture("AXWebArea",frame)
    let separate = ReplyFixture("AXScrollArea",pane.chatBounds)
    other.visibleItems = [separate]
    precondition(find({ _ in separate }) == nil, "No neighboring page")
    separate.parentInChat = page
    precondition(find({ p in p.y < 500 ? pane : separate }) == nil, "No ambiguous pane")
    precondition(find({ p in p.y > 560 ? pane : nil }) == nil, "One point is insufficient")
    pane.traits?.protected = true
    precondition(find({ _ in old }) == nil && old.reads == 0, "No protected pane")
    pane.traits?.protected = false
    precondition(DDReplyLocator.find(editor:input,page:page.identity,frame:frame,deadline:.distantPast,hit:{ _ in pane }) == nil)
    let first = find { p in
        precondition(p.y < 660 && p.x > 400 && p.x < 1000)
        return old
    }!
    precondition(pane.childrenInChat?.isEmpty == true && first.childrenInChat?.count == 1)
    precondition(first.traits?.role == "AXList" && old.reads == 0)
    #if !DD_STANDALONE
    let before = ChatScan.inspect([first],page:page.identity,route:"one",before:nil,prompt:nil,deadline:deadline).baseline!
    precondition(old.reads == 0, "The pre-send baseline cannot read old content")
    #endif
    let q = ReplyFixture("AXStaticText",nil,"Describe the toy boat")
    let qh = ReplyFixture("AXHeading",nil,"You said:")
    let ah = ReplyFixture("AXHeading",nil,"ChatGPT said:")
    let answer = "A small boat — green, blue and gold. ⛵"
    let out = ReplyFixture("AXStaticText")
    out.ranged = answer
    let done = ReplyFixture("AXButton")
    done.label = "Good response"
    let qrow = ReplyFixture("AXRow")
    qrow.visibleItems = [qh,q]
    let arow = ReplyFixture("AXRow")
    arow.visibleItems = [ah,out,done]
    pane.visibleItems = [old,qrow,arow]
    let region = find { _ in out }!
    let rows = region.childrenInChat!
    precondition(rows.count == 3 && rows[1].traits?.role == "AXListItem")
    precondition(rows[1].childrenInChat![1].chatValue() == "Describe the toy boat")
    precondition(rows[2].childrenInChat![1].chatValue() == answer)
    precondition(rows[2].childrenInChat![2].chatLabel() == "Good response")
    precondition(hidden.reads == 0 && side.reads == 0 && old.reads == 0)
    #if !DD_STANDALONE
    let full = ChatScan.inspect([region],page:page.identity,route:"one",before:before,
                                prompt:"Describe the toy boat",deadline:deadline)
    precondition(full.status == .checking && full.answer == answer && old.reads == 0)
    let wrong = ChatScan.inspect([region],page:page.identity,route:"two",before:before,
                                 prompt:"Describe the toy boat",deadline:deadline)
    precondition(wrong.status == .changed && wrong.answer == nil)
    let blocked = ReplyFixture("AXStaticText",nil,"hidden")
    blocked.traits?.protected = true
    arow.visibleItems = [ah,blocked,done]
    let rejected = ChatScan.inspect([region],page:page.identity,route:"one",before:before,
                                    prompt:"Describe the toy boat",deadline:deadline)
    precondition(rejected.answer == nil && blocked.reads == 0)
    #endif
    print("Visible-only rows, ranged reply text, page isolation and focus geometry passed")
}

@MainActor private func adjacentChatReplies(_ root: URL) throws {
    step("Delayed message pane, no point hits, late first letter, real save and linked export")
    let path = root.appendingPathComponent("late-chat")
    let r = Recorder(options:Options(["--show"]),base:path,simulated:true)
    r.appear()
    r.simulateAccess(true,screen:true)
    r.policy.apps = [Policy.codexID:Policy.chatName]
    r.policy.docs = false; r.policy.slackWeb = false; r.policy.tools = []
    r.policy.replyScope = .withChatGPT
    r.confirmSetup()
    let frame = CGRect(x:40,y:20,width:1300,height:800)
    let window = AXUIElementCreateApplication(701)
    let page = ReplyFixture("AXWebArea",frame)
    page.pageURL = URL(string:"https://chatgpt.com/c/sample")
    let editor = ReplyFixture("AXTextArea",CGRect(x:380,y:630,width:640,height:43))
    let place = ComposerLocation(window:window,role:"AXTextArea",identifier:"composer",bounds:editor.chatBounds)
    let key = FieldID(pid:701,field:editor.identity,context:Policy.codexID,composer:place)
    let form = ReplyFixture("AXGroup")
    form.childrenInChat = [editor]
    let footer = ReplyFixture("AXStaticText",nil,"Unrelated footer")
    let pane = ReplyFixture("AXGroup",CGRect(x:270,y:45,width:860,height:680))
    let old = ReplyFixture("AXStaticText",nil,"Old content")
    pane.visibleItems = [old]
    let side = ReplyFixture("AXGroup",pane.chatBounds)
    side.traits?.subrole = "AXLandmarkNavigation"
    let privateRow = ReplyFixture("AXStaticText",nil,"Elsewhere")
    side.visibleItems = [privateRow]
    let question = "Green boats at noon?"
    let answer = "Three boats crossed the bay. ⛵"
    let q = ReplyFixture("AXStaticText",nil,question)
    let qh = ReplyFixture("AXHeading",nil,"You said:")
    let ah = ReplyFixture("AXHeading",nil,"ChatGPT said:")
    let done = ReplyFixture("AXButton")
    done.label = "Copy response"
    let a = ReplyFixture("AXStaticText",nil,answer)
    let now = Date()
    func feed(_ value: String) {
        var s = snap(value)
        s.activityAge = 0.05
        r.observe(.field(key,Policy.chatName,s,true))
    }
    func scan(_ base: ChatBaseline? = nil, routeOK: Bool = true) -> DesktopReplySample {
        let prompt = base == nil ? nil : question
        let first = DesktopChatReader.inspect(editor,window:window,appID:Policy.codexID,before:base,prompt:prompt)
        if base != nil { check(first.status == .noText,"ordinary ordered scan reproduces missing text") }
        return DDReplyRecovery.inspect(first,editor:editor,frame:frame,before:base,prompt:prompt,sawStop:false,
                                       routeOK:{ routeOK },hit:{ _ in nil })
    }
    // The first read missed the empty state and already contained one
    // letter. The transcript branch has not been added to the page yet.
    page.childrenInChat = [side,footer,form]
    feed("G")
    let missed = scan()
    check(missed.baseline?.surfaceIssue == .noAlignedPane && missed.baseline?.rendered == nil,
          "no evidence when the transcript has not mounted")
    r.acceptDesktopSample(missed,key:key,expected:nil,now:now)
    var draft = FieldDraft(snap("G"),source:Policy.chatName)
    feed("Gr")
    _ = draft.observe(snap("Gr"),recentActivity:true)
    check(r.needsDesktopBaseline(key,draft:draft),"retry the pre-send check while the user is typing")
    page.childrenInChat = [side,footer,form,pane]
    let ready = scan()
    guard let base = ready.baseline, let rendered = base.rendered else {
        check(false,"structural pre-send baseline found"); return
    }
    check(rendered.origin == .adjacent && CFEqual(rendered.pane,pane.identity) && old.reads == 0,
          "a sibling after the editor supplies an identity-only baseline with no point hits")
    r.acceptDesktopSample(ready,key:key,expected:nil,now:now)
    check(!r.needsDesktopBaseline(key,draft:draft),"a complete surface ends retries")
    var s = "Gr"
    for c in question.dropFirst(2) { s.append(c); feed(s) }
    feed("")
    guard let id = r.latestDesktopPrompt else { check(false,"checking a candidate in memory"); return }
    check(r.entries.isEmpty && r.exportRecords.isEmpty &&
          r.lastDesktopNote?.contains("partial draft") == true,"the leading letter remains provisional")
    pane.visibleItems = [old,qh,q,ah,a,done]
    let complete = scan(base)
    check(complete.answer == answer && complete.wholeUserBubble && complete.status == .checking,
          "reply recovered from the single focused column")
    let measured = editor.chatBounds
    editor.chatBounds = nil
    form.chatBounds = frame
    check(scan(base).status == .noColumn,"an unmeasured editor never authorizes the window")
    form.chatBounds = CGRect(x:355,y:615,width:690,height:120)
    check(scan(base).answer == answer,"the small verified input form can locate the same pane after a clear")
    editor.chatBounds = measured
    func read(_ sample: DesktopReplySample, _ time: Double) {
        r.acceptDesktopSample(sample,key:key,expected:id,now:now.addingTimeInterval(time))
    }
    pane.visibleItems = [old,qh,q,ReplyFixture("AXStaticText",nil,"And another question"),ah,a,done]
    let longer = scan(base)
    check(!longer.wholeUserBubble,"matching just the start of a longer user message is not proof")
    read(longer,1); read(longer,3)
    check(r.entries.isEmpty,"no prefix adoption on longer user text")
    read(complete,5)
    check(r.entries.isEmpty,"one sample cannot persist an insertion")
    read(complete,7); read(complete,9)
    check(r.entries.count == 2 && r.entries.first?.replyTo == id && r.entries.first?.text == answer &&
          r.entries.last?.text == question && r.entries.last?.edit?.visibleInitial == true,
          "one exact linked pair after two stable readings")
    check(r.reviewRecords.last?.quality.flags.contains(.visibleInitial) == true,
          "a letter verified on screen remains reviewable")
    check(r.reviewRecords.first?.first.userAttached == nil,"no manual attachment")
    let other = ReplyFixture("AXGroup",pane.chatBounds)
    other.visibleItems = [privateRow]
    page.childrenInChat = [side,footer,form,pane,other]
    check(scan(base).status == .ambiguous && privateRow.reads == 0,"two aligned branches fail closed")
    page.childrenInChat = [side,footer,form,other]
    check(scan(base).status == .changed && privateRow.reads == 0,"a different branch cannot replace the old one")
    check(scan(base,routeOK:false).status == .changed && privateRow.reads == 0,"a changed route cancels recovery")
    check(scan(missed.baseline).status == .noAlignedPane,"a post-send pane cannot supply an earlier baseline")
    check(footer.reads == 0 && side.reads == 0 && old.reads == 0,"no old messages, side panels or footer text")
    r.setIncluded(id,false)
    check(r.exportRecords.isEmpty,"excluding the corrected draft also excludes the response")
    r.setIncluded(id,true)
    let export = root.appendingPathComponent("verified-letter.jsonl")
    check(r.finishExport(to:export),"export recovered pair")
    let rows = try Data(contentsOf:export).split(separator:10).map {
        try JSONSerialization.jsonObject(with:Data($0)) as! [String:Any]
    }
    check(rows.count == 2 && rows[0]["text"] as? String == question && rows[0]["role"] as? String == "user" &&
          rows[0]["submissionConfirmed"] as? Bool == false && rows[1]["replyTo"] as? String == id.uuidString &&
          rows[1]["method"] as? String == "visible_agent_reply" && rows[1]["text"] as? String == answer,
          "one marked on-screen prompt and an automatically linked reply on disk")
    for prefix in ["Old ", "A", "x"] {
        var seed = snap(prefix)
        seed.activityAge = prefix == "A" ? 4 : 0.06
        seed.inferredCaret = prefix == "x"
        var prefill = FieldDraft(seed,source:Policy.chatName)
        for suffix in ["b","bo","boa","boat"] { _ = prefill.observe(snap(prefix+suffix),recentActivity:true) }
        if var saved = prefill.entry {
            saved.edit?.end = .cleared
            check(prefill.candidateForVisibleMatch(saved) == nil,"no prefill, stale activity or inferred caret")
        } else { check(false,"prefill insertion fixture") }
    }
}

// The bundled terminal sends vscode/codex-tui metadata and a "user"
// trigger. The history prompt and the typed rollout can arrive either way.
@MainActor private func typedCLITurns(_ root: URL) throws {
    step("Codex CLI typed local turns, history reconciliation and ordered progress export")
    let base = root.appendingPathComponent("cli-typed")
    let sessions = base.appendingPathComponent("sessions")
    try Vault.makePrivate(sessions)
    let history = base.appendingPathComponent(".codex.jsonl")
    let file = sessions.appendingPathComponent("rollout-terminal.jsonl")
    let thread = UUID().uuidString, other = UUID().uuidString
    let r = Recorder(options:Options(["--show"]),base:base,simulated:true)
    r.appear(); r.simulateAccess(true,screen:false)
    r.policy.apps = [:]; r.policy.tools = [.codex]; r.policy.docs = false
    r.policy.slackWeb = false; r.policy.agentReplies = true; r.confirmSetup()
    let now = Date().addingTimeInterval(0.05)
    var index = 0
    func write(_ payload: [String:Any], type: String = "event_msg") throws {
        let stamp = Date.ISO8601FormatStyle(includingFractionalSeconds:true).format(now.addingTimeInterval(Double(index)*0.001))
        try append(row(["type":type,"ordinal":index,"timestamp":stamp,"payload":payload]),to:file)
        index += 1
    }
    func submitted(_ text: String) throws {
        try append(row(["ts":Int(now.timeIntervalSince1970),"text":text,"session_id":thread]),to:history)
        r.pollHistories(drain:true)
    }
    func begin(_ id:String, _ text:String, trigger:String = "user") throws {
        try write(["type":"task_started","turn_id":id,"turn_attribution":["turn_trigger":trigger]])
        try write(["type":"message","role":"user","content":[["type":"input_text","text":"Private context"]]],type:"response_item")
        try write(["type":"item_completed","turn_id":id,"thread_id":thread,
                   "item":["id":"u-"+id,"type":"UserMessage","content":[["type":"text","text":text]]]])
    }
    func agent(_ id:String,_ text:String, phase:String = "final_answer",from source:String? = nil) throws {
        try write(["type":"item_completed","turn_id":id,"thread_id":source ?? thread,
                   "item":["id":"a-"+id,"type":"AgentMessage","phase":phase,"content":[["type":"Text","text":text]]]])
    }
    func complete(_ id:String,_ answer:String) throws {
        try write(["type":"task_complete","turn_id":id,"last_agent_message":answer])
        r.pollHistories(drain:true)
    }
    let q = "Check the green kite. ", a = "Hello 👋 from the `kite` folder."
    try submitted(q)
    guard let parent = r.entries.first, parent.method == .prompt else { check(false,"CLI history captured first"); return }
    try write(["source":"vscode","originator":"codex-tui","thread_source":"user","id":thread,"session_id":thread],type:"session_meta")
    try begin("first",q)
    try agent("first","Progress",phase:"commentary")
    try agent("first",a)
    try write(["type":"message","role":"assistant","phase":"final_answer","content":[["type":"output_text","text":a]]],type:"response_item")
    r.pollHistories(drain:true)
    check(r.entries == [parent],"new CLI and history collapse before completion with desktop collection off")
    check(r.pendingChatPreview(parent.id) == "Progress","show a typed CLI update before final completion")
    check(r.transcripts.first?.turns.first?.id == parent.id && r.transcripts.first?.replyCount == 0,
          "the first pending progress update is reachable from Agent transcripts")
    try complete("first",a); try complete("first",a)
    check(r.pendingChatPreview(parent.id) == nil,"completion clears transient CLI updates")
    check(r.entries.count == 2 && r.entries.first?.replyTo == parent.id && r.entries.first?.text == a &&
          r.entries.allSatisfy { $0.source == Tool.codex.rawValue },"typed CLI reply preserves actual history ID, source and text")
    try begin("next","Another prompt"); try agent("next","Second reply"); try complete("next","Second reply")
    let next = r.entries.first(where:{ $0.text == "Another prompt" })
    try submitted("Another prompt")
    check(r.entries.count == 4 && next?.method == .codex && r.entries.first?.replyTo == next?.id,
          "late history does not duplicate a typed CLI-only turn")
    check(r.transcripts.count == 1 && r.transcripts.first?.replyCount == 2 &&
          r.transcripts.first?.label.hasPrefix("Codex CLI · ") == true &&
          r.entries.compactMap(\.conversationId).count == 4 && Set(r.entries.compactMap(\.conversationId)).count == 1,
          "the same CLI thread has a single local conversation in both arrival orders")
    r.reviewing = true; r.reviewingTranscripts = true
    try render(r,"cli-transcript")
    r.reviewing = false; r.reviewingTranscripts = false
    try begin("blocked","Discarded",trigger:"automation"); try agent("blocked","Wrong"); try complete("blocked","Wrong")
    try begin("other","Mismatched thread"); try agent("other","Wrong",from:other); try complete("other","Wrong")
    try begin("partial","Interrupted"); try agent("partial","Wrong"); try write(["type":"turn_aborted"]); try complete("partial","Wrong")
    try begin("canceled","Stopped"); r.pollHistories(drain:true)
    r.pause(); r.start()
    try agent("canceled","Wrong"); try complete("canceled","Wrong")
    check(r.entries.filter { $0.method.isReply }.count == 2 && !r.entries.contains(where:{ $0.text == "Discarded" }),
          "no cross-thread, automation, interruption or pause leaks")
    let auto = try row(["type":"session_meta","payload":["source":"vscode","originator":"codex-tui","thread_source":"automation"]])
    check(CodexChannel.classify(auto) == .ignored,"an automated TUI is not a human turn")
    var desktopOnly = r.policy
    desktopOnly.tools = []; desktopOnly.apps = [Policy.codexID:Policy.chatName]
    var disabled = HistoryTail(.codex,at:file,now:now.addingTimeInterval(-1),session:true,newFile:true)
    check(disabled.messages(policy:desktopOnly,now:now.addingTimeInterval(2),drain:true).isEmpty,
          "desktop opt-in alone cannot read a terminal transcript")
    var off = r.policy; off.agentReplies = false
    var promptsOnly = HistoryTail(.codex,at:file,now:now.addingTimeInterval(-1),session:true,newFile:true)
    check(promptsOnly.messages(policy:off,now:now.addingTimeInterval(2),drain:true).isEmpty,
          "without replies the CLI keeps the existing history path")
    let out = root.appendingPathComponent("cli-check.jsonl")
    check(r.finishExport(to:out),"export typed CLI replies")
    let data = String(decoding:try Data(contentsOf:out),as:UTF8.self)
    check(!data.contains(thread) && !data.contains("Private context") && !data.contains("Wrong") &&
          data.contains("Progress") && data.contains("agent_session_reply"),"export keeps public updates and excludes provider IDs and context")
    let exported = try Data(contentsOf:out).split(separator:10).map { try JSONSerialization.jsonObject(with:Data($0)) as! [String:Any] }
    let timeline = exported.first { $0["text"] as? String == a }?["assistantMessages"] as? [[String:String]]
    check(timeline == [["phase":"progress","text":"Progress"],["phase":"final","text":a]],
          "typed CLI JSONL keeps the final answer separate from ordered progress")
    check(exported.first { $0["text"] as? String == a }?["fullText"] as? String == "Progress\n\n" + a &&
          exported.allSatisfy { $0["role"] as? String == "assistant" || $0["fullText"] == nil },
          "only agent responses include the single combined transcript")
}

@MainActor private func typedDesktopTurns(_ root: URL) throws {
    step("Desktop completed items, steering, oversized outputs and source boundaries")
    let path = root.appendingPathComponent("desktop-typed")
    let sessions = path.appendingPathComponent("sessions")
    try Vault.makePrivate(sessions)
    let file = sessions.appendingPathComponent("rollout-typed.jsonl")
    let thread = UUID().uuidString
    let r = Recorder(options:Options(["--show"]),base:path,simulated:true)
    r.appear(); r.simulateAccess(true,screen:false)
    r.policy.tools = []; r.policy.apps = [Policy.codexID:Policy.chatName]
    r.policy.slackWeb = false; r.policy.docs = false; r.policy.agentReplies = true
    r.confirmSetup()
    let stamp = Date.ISO8601FormatStyle(includingFractionalSeconds:true).format(Date().addingTimeInterval(0.01))
    func write(_ payload: [String:Any], type: String = "event_msg", to other: URL? = nil) throws {
        try append(row(["type":type,"timestamp":stamp,"payload":payload]),to:other ?? file)
    }
    func start(_ trigger: String = "composer") throws {
        try write(["type":"task_started","turn_id":"one","turn_attribution":["turn_trigger":trigger]])
    }
    func item(_ id: String, _ text: String, _ role: String = "UserMessage",
              phase: String? = nil, turn: String = "one", from source: String? = nil) throws {
        var value: [String:Any] = ["id":id,"type":role,"content":[["type":role == "UserMessage" ? "text" : "Text","text":text]]]
        value["phase"] = phase
        try write(["type":"item_completed","thread_id":source ?? thread,"turn_id":turn,"item":value])
    }
    func complete(_ text: String) throws {
        try write(["type":"task_complete","turn_id":"one","last_agent_message":text])
        r.pollHistories(drain:true)
    }
    func answer(_ text: String) throws { try item("a",text,"AgentMessage",phase:"final_answer") }
    try write(["source":"vscode","originator":"Codex Desktop","thread_source":"user","id":thread],type:"session_meta")
    try start()
    try write(["type":"message","role":"user","content":[["type":"input_text","text":"Injected"]]],type:"response_item")
    try item("u1","Question")
    try item("u1","Question")
    try item("progress","Reading…","AgentMessage",phase:"commentary")
    try item("hidden","hidden","Reasoning")
    try answer("First result")
    r.pollHistories(drain:true)
    check(r.entries.map(\.text) == ["Question"],"no model input, repeated event, commentary or early answer")
    try item("u2","Question")
    try append(Data(("{\"timestamp\":\""+stamp+"\",\"ordinal\":23,\"type\":\"response_item\",\"payload\":{\"type\":\"custom_tool_call_output\",\"output\":\""+String(repeating:"x",count:1_280_000)+"\"}}\n").utf8),to:file)
    try item("partial","Partial","AgentMessage",phase:"partial_answer")
    try answer("Obsolete")
    try answer("Final 🪁\n\nBody.")
    try write(["type":"message","role":"assistant","phase":"final_answer","content":[["type":"output_text","text":"Final 🪁\n\nBody."]]],type:"response_item")
    r.pollHistories(drain:true)
    let latest = r.entries.first!.id
    check(r.entries.count == 2 && r.entries.allSatisfy { $0.text == "Question" },"distinct steering items remain distinct")
    try complete("Final 🪁\n\nBody.")
    try complete("Final 🪁\n\nBody.")
    check(r.entries.count == 3 && r.entries.first?.replyTo == latest && r.entries.first?.text == "Final 🪁\n\nBody.",
          "one final answer after tool traffic, linked to the last steering prompt")
    for trigger in ["remote_ios","automation","subagent"] {
        try start(trigger); try item("u","Disallowed"); try answer("Wrong"); try complete("Wrong")
        check(r.entries.count == 3,"ignore \(trigger)")
    }
    try start(); try item("u","Wrong thread",from:UUID().uuidString); try answer("Wrong"); try complete("Wrong")
    try start(); try item("u","Wrong turn",turn:"not-one"); try answer("Wrong"); try complete("Wrong")
    check(r.entries.count == 3,"mismatched thread and turn fail closed")
    try start(); try item("u","Okay"); try item("u2","password=synthetic"); try answer("Wrong"); try complete("Wrong")
    try start(); try item("u","Interrupted"); try answer("Wrong"); try write(["type":"turn_aborted"]); try complete("Wrong")
    try start(); try item("u","Before pause"); r.pollHistories(drain:true)
    r.pause(); r.start(); try answer("Wrong"); try complete("Wrong")
    check(r.entries.filter { $0.method.isReply }.count == 1,"no reply across a filtered prompt, interruption or pause")
    let auto = try row(["type":"session_meta","payload":["source":"vscode","thread_source":"automation"]])
    check(CodexChannel.classify(auto) == .ignored,"a scheduled desktop task is not an interactive session")
    let out = root.appendingPathComponent("typed.jsonl")
    check(r.finishExport(to:out),"export typed messages")
    let json = String(decoding:try Data(contentsOf:out),as:UTF8.self)
    check(!json.contains(thread) && !json.contains("Wrong") && !json.contains("Obsolete") && json.contains("agent_session_reply"),
          "provider identifiers, tools and superseded results absent")
}

@MainActor private func workConversation(_ root: URL) throws {
    step("Work starts with a blank chat and verifies the new prompt before accepting a reply")
    let frame = CGRect(x:10,y:20,width:1170,height:780)
    let window = AXUIElementCreateApplication(8898)
    let page = ReplyFixture("AXWebArea",frame)
    page.pageURL = URL(string:"app://-/index.html#/c/first")
    let editor = ReplyFixture("AXTextArea",CGRect(x:340,y:670,width:620,height:60))
    let key = FieldID(pid:8191,field:editor.identity,context:Policy.codexID,
                      composer:ComposerLocation(window:window,role:"AXTextArea",identifier:"message",bounds:editor.chatBounds))
    let form = ReplyFixture("AXGroup",CGRect(x:320,y:650,width:670,height:100))
    let control = ReplyFixture("AXButton")
    control.label = "Stop generating"
    form.childrenInChat = [editor,control]
    page.childrenInChat = [form]
    let outside = ReplyFixture("AXGroup",CGRect(x:10,y:40,width:250,height:600))
    outside.traits?.subrole = "AXLandmarkNavigation"
    let privateRow = ReplyFixture("AXStaticText",nil,"Another chat")
    outside.visibleItems = [privateRow]
    let prompt = "What is the test?"
    let ask = ReplyFixture("AXArticle",CGRect(x:320,y:210,width:670,height:100))
    let q = ReplyFixture("AXStaticText",nil,prompt)
    let edit = ReplyFixture("AXButton")
    edit.label = "Edit message"
    ask.visibleItems = [ReplyFixture("AXHeading",nil,"You said:"),q,edit]
    func response(_ body: String) -> ReplyFixture {
        let box = ReplyFixture("AXArticle",CGRect(x:320,y:340,width:670,height:200))
        let copy = ReplyFixture("AXButton")
        copy.label = "Copy response"
        box.visibleItems = [ReplyFixture("AXHeading",nil,"ChatGPT said:"),ReplyFixture("AXStaticText",nil,body),copy]
        return box
    }
    let r = Recorder(options:Options(["--show"]),base:root.appendingPathComponent("new-work"),simulated:true)
    r.appear(); r.simulateAccess(true,screen:false)
    r.policy.tools = []; r.policy.apps = [Policy.codexID:Policy.chatName]
    r.policy.docs = false; r.policy.slackWeb = false; r.policy.replyScope = .withChatGPT; r.confirmSetup()
    let now = Date()
    let base = ChatBaseline(page:window,route:nil,tail:[],windowOnly:true,workColumn:true)
    func read(_ seconds: Double, _ id: UUID) -> DesktopReplySample {
        let sample = WorkConversation.read(editor,window:window,frame:frame,before:base,prompt:prompt,sawStop:seconds>1)
        r.acceptDesktopSample(sample,key:key,expected:id,now:now.addingTimeInterval(seconds))
        return sample
    }
    func send() -> UUID {
        for s in ["",prompt,""] { r.observe(.field(key,Policy.chatName,snap(s),true)) }
        return r.entries.first!.id
    }
    let stale = send()
    control.label = "Send"
    page.childrenInChat = [form,outside,ask,response("Previous response")]
    _ = read(1,stale); _ = read(3,stale)
    check(!r.entries.contains { $0.method.isReply },"an old complete pair cannot confirm a window-only send")
    let id = send()
    check(r.pendingChatStatus(stale) == nil && r.entries.contains { $0.id == stale },
          "a repeated send in the same window cannot feed a fresh answer to an old unmatched draft")
    control.label = "Stop generating"
    page.childrenInChat = [outside,form,ask]
    let pending = read(4,id)
    check(pending.status == .streaming && pending.wholeUserBubble && pending.answer == nil,
          "a verified prompt and live generation establish freshness")
    control.label = "Send"
    page.childrenInChat = [outside,form,ask,response("New response 🪁")]
    check(read(6,id).answer == "New response 🪁","read independent message articles below the new question")
    page.childrenInChat = [outside,form,ask,response("New response 🪁")]
    _ = read(8,id)
    check(r.entries.first?.replyTo == id && r.entries.first?.text == "New response 🪁" &&
          r.entries.filter { $0.method.isReply }.count == 1,"a rebuilt answer is saved once on stable evidence")
    check(privateRow.reads == 0 && outside.reads == 0,"never read the neighboring chat")
    let initial = WorkConversation.read(editor,window:window,frame:frame,before:nil,prompt:nil,sawStop:false)
    check(initial.baseline?.workColumn == true && initial.baseline?.tail.isEmpty == false,"pre-send sample stores new column identities")
    page.pageURL = URL(string:"app://-/index.html#/c/second")
    check(WorkConversation.read(editor,window:window,frame:frame,before:initial.baseline,prompt:prompt,sawStop:true).status == .changed,
          "a different conversation cannot supply a response")
    page.pageURL = URL(string:"https://chatgpt.com.example.org/c/first")
    check(WorkConversation.read(editor,window:window,frame:frame,before:base,prompt:prompt,sawStop:true).status == .unsafePage,
          "untrusted web content cannot supply a response")
    r.pause()
}

// Native list of whole-message AXDescription values, zero-size layout
// nodes and a small footer sibling on the composer path.
private func openCLIStyleList() {
    step("Native transcript list with description text and no usable message frames")
    let frame = CGRect(x:0,y:0,width:900,height:700)
    let window = AXUIElementCreateApplication(9650)
    let page = ReplyFixture("AXWebArea",frame)
    page.pageURL = URL(string:"app://-/index.html#/c/list-demo")
    let editor = ReplyFixture("AXTextArea",CGRect(x:300,y:640,width:500,height:30))
    let control = ReplyFixture("AXButton")
    control.label = "Stop generating"
    let small = ReplyFixture("AXGroup",CGRect(x:400,y:600,width:20,height:20))
    let form = ReplyFixture("AXGroup",CGRect(x:270,y:625,width:560,height:65))
    form.childrenInChat = [small,editor,control]
    let navigation = ReplyFixture("AXList",CGRect(x:0,y:20,width:200,height:600))
    navigation.traits?.subrole = "AXLandmarkNavigation"
    let privateRow = ReplyFixture("AXStaticText",nil,"Unrelated text")
    navigation.childrenInChat = [privateRow]
    let list = ReplyFixture("AXList",.zero)
    let wrapper = ReplyFixture("AXGroup",.zero)
    wrapper.visibleItems = [list]
    page.childrenInChat = [navigation,wrapper,form]
    let baseline = WorkConversation.read(editor,window:window,frame:frame,before:nil,prompt:nil,sawStop:false)
    guard let before = baseline.baseline else { check(false,"native pre-send baseline"); return }
    let q = ReplyFixture("AXStaticText",.zero)
    q.label = "Please supply a unique test phrase."
    let a = ReplyFixture("AXStaticText",.zero)
    a.label = "Native list reply 🪁\n\nSecond paragraph."
    list.childrenInChat = [q,a]
    let pending = WorkConversation.read(editor,window:window,frame:frame,before:before,prompt:q.label,sawStop:false)
    check(pending.status == .streaming && pending.wholeUserBubble && pending.answer == nil,"read the exact prompt but not the streaming answer")
    control.label = "Send message"
    let finished = WorkConversation.read(editor,window:window,frame:frame,before:before,prompt:q.label,sawStop:true)
    check(finished.status == .checking && finished.wholeUserBubble && finished.answer == a.label,"whole final response from native description")
    let unwitnessed = WorkConversation.read(editor,window:window,frame:frame,before:before,prompt:q.label,sawStop:false)
    check(unwitnessed.answer == nil,"unlabeled text needs observed generation")
    let extra = ReplyFixture("AXStaticText",.zero,"Potential extra content")
    list.childrenInChat = [q,a,extra]
    check(WorkConversation.read(editor,window:window,frame:frame,before:before,prompt:q.label,sawStop:true).answer == nil,"do not truncate a multiple-entry message")
    check(privateRow.reads == 0,"do not read sidebar content while discovering lists")
}

// Same column proportions as Work Mode with the Question panel open.
// Use invented text. In this layout the only speaker clue is a Copy action.
@MainActor private func completedWorkReply(_ root: URL) throws {
    step("Work Mode question card, scrolling, progress, tool summary and final response in Review")
    let r = Recorder(options:Options(["--show"]),base:root.appendingPathComponent("work-card"),simulated:true)
    r.appear(); r.simulateAccess(true,screen:false)
    r.policy.apps = [Policy.codexID:Policy.chatName]; r.policy.tools = []
    r.policy.docs = false; r.policy.slackWeb = false; r.policy.replyScope = .withChatGPT; r.confirmSetup()
    let frame = CGRect(x:818,y:48,width:1230,height:1255)
    let window = AXUIElementCreateApplication(9908)
    let page = ReplyFixture("AXWebArea",frame)
    page.pageURL = URL(string:"app://-/index.html#/c/demo")
    let editor = ReplyFixture("AXTextArea",CGRect(x:1326,y:1232,width:420,height:30))
    let key = FieldID(pid:9100,field:editor.identity,context:Policy.codexID,
        composer:ComposerLocation(window:window,role:"AXTextArea",identifier:"main",bounds:editor.chatBounds))
    func button(_ label: String) -> ReplyFixture {
        let node = ReplyFixture("AXButton")
        node.label = label
        return node
    }
    let send = button("Stop working (Esc)")
    let form = ReplyFixture("AXGroup",CGRect(x:1269,y:1216,width:756,height:63))
    form.childrenInChat = [editor,send]
    let sidebar = ReplyFixture("AXGroup",CGRect(x:818,y:48,width:427,height:1255))
    let panel = ReplyFixture("AXScrollArea",CGRect(x:1246,y:104,width:802,height:1100))
    let card = ReplyFixture("AXGroup",CGRect(x:1269,y:927,width:756,height:278))
    card.childrenInChat = [ReplyFixture("AXStaticText",nil,"Question"),ReplyFixture("AXTextArea"),button("Skip"),button("Send")]
    let prompt = "Tell me about the blue kite."
    let ask = ReplyFixture("AXGroup",CGRect(x:1496,y:367,width:529,height:135))
    let question = ReplyFixture("AXStaticText",CGRect(x:1519,y:385,width:460,height:30),prompt)
    let userCopy = button("Copy")
    userCopy.chatBounds = CGRect(x:1988,y:476,width:24,height:24)
    ask.childrenInChat = [question,userCopy]
    let progress = ReplyFixture("AXStaticText",nil,"Looking for a kite.")
    let work = ReplyFixture("AXStaticText",nil,"Ran command")
    let agent = ReplyFixture("AXGroup")
    agent.childrenInChat = [progress,work]
    panel.visibleItems = []
    panel.childrenInChat = [ask,agent]
    page.childrenInChat = [sidebar,panel,card,form]
    for s in ["",prompt,""] { r.observe(.field(key,Policy.chatName,snap(s),true)) }
    let id = r.entries.first!.id, now = Date()
    let base = ChatBaseline(page:window,route:nil,tail:[],windowOnly:true,workColumn:true)
    func read(_ t: Double) -> DesktopReplySample {
        let sample = WorkConversation.read(editor,window:window,frame:frame,before:base,prompt:prompt,sawStop:t>1)
        r.acceptPendingReply(sample,key:key,expected:id,now:now.addingTimeInterval(t))
        return sample
    }
    r.observe(.idle("Focus on the question"))
    let waiting = read(1)
    check(waiting.status == .streaming && waiting.wholeUserBubble && waiting.answer == nil,
          "a user copy action on the right and the main stop control identify the pending prompt")
    page.childrenInChat = [sidebar,panel,form]
    let paragraphs = ["The kite is blue.", "It landed beside the lake."]
    agent.childrenInChat = [progress,work] + paragraphs.map { ReplyFixture("AXStaticText",nil,$0) } + [button("Copy")]
    _ = read(3); _ = read(5)
    check(r.entries.count == 1 && r.pendingChatStatus(id) != nil,"no partial output or card during generation")
    send.label = "Send message"
    question.chatBounds?.origin.y = -158
    ask.chatBounds?.origin.y = -171
    userCopy.chatBounds?.origin.y = -72
    let sample = read(6)
    check(sample.answer == paragraphs.joined(separator:"\n\n") && r.entries.count == 1,
          "work summary separates the final text even after the prompt scrolls up")
    _ = read(8); _ = read(10)
    let results = r.reviewRecords.filter { $0.first.replyTo == id }
    check(results.count == 1 && results.first?.preview == paragraphs.joined(separator:"\n\n") &&
          r.pendingChatStatus(id) == nil && !r.allowsReviewReply(r.entries.last!),"only one complete reply appears automatically")
    check(sidebar.reads == 0,"the sidebar is not a source of message content")
    r.reviewing = true
    try render(r,"completed-work")
    r.pause()
}

@MainActor private func liveChatUpdates(_ root: URL) throws {
    step("Live ChatGPT updates, complete insertions, action rows and content-free matcher replay")
    let path = root.appendingPathComponent("live-chat")
    let r = Recorder(options:Options(["--show"]),base:path,simulated:true)
    r.appear(); r.simulateAccess(true,screen:false)
    r.policy.apps = [Policy.codexID:Policy.chatName]; r.policy.tools = []
    r.policy.docs = false; r.policy.slackWeb = false; r.policy.replyScope = .withChatGPT; r.confirmSetup()
    let window = AXUIElementCreateApplication(9820)
    let frame = CGRect(x:0,y:0,width:1000,height:780)
    let page = ReplyFixture("AXWebArea",frame)
    page.pageURL = URL(string:"app://-/index.html#/c/synthetic-test")
    let editor = ReplyFixture("AXTextArea",CGRect(x:300,y:680,width:600,height:52))
    let key = FieldID(pid:9819,field:editor.identity,context:Policy.codexID,
        composer:ComposerLocation(window:window,role:"AXTextArea",identifier:"main",bounds:editor.chatBounds))
    func button(_ label:String) -> ReplyFixture { let b = ReplyFixture("AXButton"); b.label = label; return b }
    func text(_ s:String) -> ReplyFixture { ReplyFixture("AXStaticText",nil,s) }
    let send = button("Stop working")
    let pane = ReplyFixture("AXGroup",CGRect(x:290,y:60,width:640,height:580))
    page.childrenInChat = [pane,editor,send]
    let prompt = "test!"
    let heading = ReplyFixture("AXHeading",nil,"You said:")
    let q = text(prompt)
    let assistant = ReplyFixture("AXHeading",nil,"ChatGPT said:")
    let prefix = [heading,q,button("Copy message"),assistant]
    let base = ChatBaseline(page:window,route:nil,tail:[],windowOnly:true,workColumn:true)
    do {
        let longPrompt = String(repeating:"blue kite ",count:35) + "over water"
        func frameFor(_ s:String, count:Int? = nil, caret:Int? = nil, age:Double = 0.07) -> Snapshot? {
            var range = CFRange(location:caret ?? s.utf16.count,length:0)
            let raw = AXValueCreate(.cfRange,&range)!
            return FieldReader.codexFrame([count ?? s.utf16.count,NSAttributedString(string:s),raw],age:age)
        }
        var growing = FieldDraft(frameFor("")!,source:Policy.chatName)
        for n in stride(from:12,through:longPrompt.count,by:12) {
            let frame = frameFor(String(longPrompt.prefix(n)))!
            _ = growing.observe(frame,recentActivity:frame.activityAge! < Snapshot.recentActivityWindow)
        }
        check(growing.entry?.text == longPrompt && growing.entry?.edit?.basis.wholeComposer == true,
              "a 360-character composer remains one whole draft")
        check(frameFor("kite 🪁")?.selection.location == 7 && frameFor("abc",count:2) == nil &&
              frameFor("abc",caret:5) == nil && FieldReader.codexFrame([3,"abc",NSNull()],age:0.02) == nil,
              "batched reads validate UTF-16 count, range type and bounds")
        let stale = frameFor(longPrompt+"x",age:3)!
        check(growing.observe(stale,recentActivity:stale.activityAge! < Snapshot.recentActivityWindow) == .rejected,
              "a consistent frame alone does not authorize an edit")
        let update = "Checking the forecast."
        func progress(_ actions:[ReplyFixture], _ tail:[ReplyFixture], target:String = longPrompt) -> DesktopReplySample {
            pane.childrenInChat = [heading,text(longPrompt)] + actions + tail
            return WorkConversation.read(editor,window:window,frame:frame,before:base,prompt:target,sawStop:false)
        }
        for actions in [[button("Copy message"), button("Edit")], [button("Edit prompt"), button("Copy")]] {
            let live = progress(actions,[text(update),text("Read files"),text("Tool output")])
            check(live.status == .streaming && live.wholeUserBubble && live.preview == update && live.answer == nil,
                  "both prompt actions precede live text and the tool row terminates it")
            let blocked = progress(actions,[text("Read files"),text("Tool output")])
            check(blocked.preview == nil && blocked.answer == nil,"never preview the contents of a tool row")
            let shorter = progress(actions,[text(update)],target:String(longPrompt.dropLast()))
            check(shorter.preview == nil && shorter.user == nil,"a prompt prefix cannot start a preview")
        }
        pane.childrenInChat = []
    }
    // The composer initially has a placeholder character. Only the
    // inserted span is owned until a complete prompt is corroborated.
    func feed(_ s:String) { r.observe(.field(key,Policy.chatName,snap(s,0),true)) }
    feed("\u{fffc}")
    for n in 1...prompt.count {
        let s = String(prompt.prefix(n))
        r.observe(.field(key,Policy.chatName,snap(s+"\u{fffc}",n),true))
    }
    feed("")
    guard let id = r.latestDesktopPrompt else { check(false,"checking a five-character insertion"); return }
    let now = Date()
    check(r.entries.isEmpty && r.pendingChatStatus(id) != nil,
          "a complete insertion begins a provisional watch entirely in memory")
    @discardableResult func read(_ t:Double) -> DesktopReplySample {
        let sample = WorkConversation.read(editor,window:window,frame:frame,before:base,prompt:prompt,sawStop:t>1)
        r.acceptPendingReply(sample,key:key,expected:id,now:now.addingTimeInterval(t))
        return sample
    }
    pane.childrenInChat = prefix + [text("I "),text("checked "),text("the file"),text("."),text("Read files")]
    let pending = read(1)
    check(pending.status == .streaming && pending.answer == nil && r.pendingChatPreview(id) == "I checked the file.",
          "preview preserves inline words and drops the desktop activity label")
    check(r.entries.isEmpty && r.exportRecords.isEmpty,
          "live text does not enter the project or export")
    send.label = "Send message"
    let early = read(2)
    read(5)
    check(early.answer == nil && r.entries.isEmpty,"a temporary send button and stable progress are insufficient")
    send.label = "Stop working"
    pane.childrenInChat = prefix + [text("I found")]
    read(5.1)
    pane.childrenInChat = prefix + [text("I found the guide."),text("Read files")]
    read(5.2)
    r.changeFocus()
    r.acceptPendingReply(DesktopReplySample(.changed),key:key,expected:id,now:now.addingTimeInterval(5.3))
    let updates = ["I checked the file.","I found the guide."]
    check(r.pendingChatPreview(id) == updates.joined(separator:"\n\n"),
          "a vanished message survives focus loss and a growing preview only appears once")
    send.label = "Send message"
    let answer = "I opened the guide, then closed it.\n\nThe kite is green."
    pane.childrenInChat = prefix + [text("I checked the file."),text("Read files"),ReplyFixture("AXHeading",nil,"ChatGPT said:"),
        text("I "),text("opened "),text("the guide"),text(", then closed it."),text("The kite is green."),button("Copy")]
    let complete = read(6)
    check(complete.answer == answer && r.pendingChatPreview(id) == (updates+[answer]).joined(separator:"\n\n") && r.entries.isEmpty,
          "the final section follows both updates, even when one has vanished from the pane")
    let layout = complete.layout ?? []
    let encoded = String(decoding:try JSONEncoder().encode(layout),as:UTF8.self)
    check(!encoded.contains(prompt) && !encoded.contains("guide") && !encoded.contains("synthetic-test") &&
          !encoded.contains("Read files") && !encoded.contains("kite"),"the replay contains no text, titles or routes")
    check(ChatScan.replayLayout(layout)?.status == .checking &&
          ChatScan.replayLayout(pending.layout ?? [])?.status == .streaming &&
          ChatScan.replayLayout(["shape1=not-a-shape"]) == nil,"matcher replay keeps role order and ignores invalid formats")
    read(8); read(11)
    check(r.entries.filter { $0.replyTo == id }.map(\.text) == [answer] && r.pendingChatPreview(id) == nil &&
          r.entries.last?.edit?.visibleWhole == true && r.entries.last?.text == prompt &&
          r.exportRecords.filter { $0.first.method.isReply }.count == 1,"one verified, exportable answer keeps the original prompt")
    if let reply = r.exportRecords.first(where:{ $0.first.replyTo == id }) {
        let saved = try JSONDecoder().decode(Entry.self,from:JSONEncoder().encode(reply.first))
        let row = try JSONSerialization.jsonObject(with:JSONEncoder().encode(reply)) as! [String:Any]
        let messages = row["assistantMessages"] as? [[String:String]]
        check(saved.valid && saved.progressMessages == updates && row["text"] as? String == answer &&
              messages?.compactMap{$0["phase"]} == ["progress","progress","final"] &&
              messages?.compactMap{$0["text"]} == updates+[answer],
              "saved and exported updates keep their order, without partial text or activity labels")
        let full = (updates+[answer]).joined(separator:"\n\n")
        check(row["fullText"] as? String == full && saved.fullResponse(excluding:[id]) == nil &&
              saved.fullResponse(excluding:[saved.id]) == nil, "a combined reply obeys both exclusion choices")
        r.reviewing = true
        try render(r,"reply-updates")
        r.policy.earlierChatGPT = true
        let earlier = ["I saw the kite."] + updates
        let rowWithUpdates = ChatHistoryTurn(prompt:prompt,answer:answer,updates:earlier)
        let pairs = RecordedChat.pairs(r.entries,excluding:r.excluded)
        if let batch = ChatHistoryBatch.opened([rowWithUpdates],pairs:pairs) {
            let count = r.acceptHistory(batch)
            let recovered = r.entries.first{$0.replyTo == id}?.recoveredUpdates
            check(count == 1 && r.entries.count == 2 && recovered?.messages == earlier &&
                  r.exportRecords.first{$0.first.replyTo == id}?.first.allUpdates == updates,
                  "recovery fills a missing update in place and leaves only the original observations selected")
            if let recovered {
                var copied: String?
                func receive(_ text: String) -> Bool { copied = text; return true }
                check(r.copyFullReply(saved.id,write:receive) && copied == full,
                      "copy keeps selected updates and excludes unchecked history")
                let file = path.appendingPathComponent("reply-before-inclusion.jsonl")
                let vault = try Vault(base:path.appendingPathComponent("test-records"))
                for item in r.entries { try vault.put(item) }
                let restored = try WritingRecord.group(vault.all(),excluding:r.excluded)
                try vault.export(records:restored,to:file)
                let savedText = try String(contentsOf:file,encoding:.utf8)
                check(!savedText.contains(earlier[0]) && savedText.contains(updates[0]) && savedText.contains(updates[1]),
                      "after a vault reload the original live updates export without unchecked recovered text")
                r.setIncluded(recovered.id,true)
                check(r.acceptHistory(batch) == 0 && r.exportRecords.first{$0.first.replyTo == id}?.first.allUpdates == earlier,
                      "selecting recovered updates survives a repeated scan without duplication")
                check(r.copyFullReply(saved.id,write:receive) && copied == (earlier+[answer]).joined(separator:"\n\n"),
                      "copy puts selected historical and live updates before the final answer once")
                r.setIncluded(saved.id,false)
                copied = nil
                check(!r.copyFullReply(saved.id,write:receive) && copied == nil,"an excluded reply leaves the clipboard untouched")
                r.setIncluded(saved.id,true)
                check(!r.copyFullReply(saved.id,write:{ _ in false }),"clipboard errors reach the copy control")
                r.setIncluded(recovered.id,false)
                try render(r,"reply-recovered")
            }
        } else { check(false,"the live pair matches the fuller chat") }
    } else { check(false,"complete turn with progress is exportable") }
    let multi = "Line one. \nLine two."
    pane.childrenInChat = [heading,text("Line one."),text("Line two."),button("Copy message"),assistant,text("Done"),button("Copy")]
    let second = WorkConversation.read(editor,window:window,frame:frame,before:base,prompt:multi,sawStop:true)
    check(second.wholeUserBubble && second.answer == "Done","rendered and composer paragraph spacing may differ")
    let mismatch = WorkConversation.read(editor,window:window,frame:frame,before:base,prompt:"Line one.",sawStop:true)
    check(!mismatch.wholeUserBubble && mismatch.answer == nil,"a new paragraph cannot be dropped to match a prefix")
    pane.childrenInChat = prefix + [text(updates[0]),text("Read files"),ReplyFixture("AXHeading",nil,"ChatGPT said:"),
                                   text(updates[1]),ReplyFixture("AXHeading",nil,"ChatGPT said:"),text(answer),button("Copy response")]
    let remount = WorkConversation.read(editor,window:window,frame:frame,before:base,prompt:prompt,sawStop:true)
    check(remount.visibleMessages == updates+[answer] && remount.answer == answer,
          "multiple labelled updates after the last tool are preserved on a single returning read")
    let start = "Could you check the wind at the lighthouse"
    let full = start + " before launching our kite?"
    func edited(_ value:String, _ t:Double) {
        r.observe(.field(key,Policy.chatName,snap(value),true),now:now.addingTimeInterval(t))
    }
    edited("",12); edited(start,12.1)
    r.observe(.unavailable(key.pid,"editor busy"),now:now.addingTimeInterval(15))
    edited(start,16); edited(full,16.2); edited("",16.4)
    check(r.entries.count == 3 && r.entries.first?.text == full && r.pendingChatStatus(r.entries[0].id) != nil,
          "a confirmed draft returning unchanged after a read interruption can start one reply watch")
    r.pause()
}

@MainActor private func finalAgentPrompts(_ root: URL) throws {
    step("One whole desktop prompt at clear even after a delayed inline correction")
    for (bundle,source) in [(Policy.codexID,Policy.chatName),(Policy.claudeID,"Claude")] {
        let path = root.appendingPathComponent("final-prompts-" + bundle)
        let r = Recorder(options:Options(["--show"]),base:path,simulated:true)
        r.appear(); r.simulateAccess(true,screen:false); r.policy = .codingAgents; r.confirmSetup()
        let vault = try ProjectStore(root:path).vault(for:r.project!)
        let key = FieldID(pid:9681,field:AXUIElementCreateApplication(9682),context:bundle,
            composer:ComposerLocation(window:AXUIElementCreateApplication(9683),role:"AXTextArea",identifier:"editor",bounds:nil))
        var now = Date()
        func read(_ s:String, _ pos:Int? = nil, age:Double = 0.08, delay:Double = 0.13) {
            now.addTimeInterval(delay)
            var value = snap(s,pos)
            value.activityAge = age
            r.observe(.field(key,source,value,age < Snapshot.recentActivityWindow),now:now)
        }
        let prefix = "Please check the kite. 🪁\n\nWhich color did"
        let suffix = " we see over the river?"
        let original = prefix + suffix
        let corrected = prefix + " they say" + suffix
        let final = corrected + " Check the second photo."
        read(""); read(original)
        r.simulateFieldCheckpoint()
        try check(r.entries.isEmpty && r.reviewRecords.isEmpty && r.transcripts.isEmpty && vault.all().isEmpty,
                  "\(source) idle checkpoint cannot persist a half-written message")
        // The value changes after the click but the activity clock still
        // describes the pause. The next poll has only the new tail.
        read(corrected,prefix.utf16.count+9,age:2.8,delay:3)
        read(final); r.simulateFieldCheckpoint()
        try check(r.entries.isEmpty && vault.all().isEmpty,"\(source) no insertion or stale draft before clear")
        read("")
        try check(r.entries.count == 1 && r.entries.first?.text == final &&
                  r.reviewRecords.first?.kind == .draft && r.entries.first?.canHaveReply == true &&
                  r.transcripts.first?.draftCount == 1 && vault.all().map(\.text) == [final],
                  "\(source) exactly one complete edited prompt survives a clear and vault reload")
        guard let promptID = r.entries.first?.id else { continue }
        read("This draft is still being edited."); r.changeFocus()
        read("Existing prefill"); read("Existing prefill with a short edit"); read("")
        read("This will be interrupted."); r.observe(.unavailable(key.pid,"Busy"),now:now.addingTimeInterval(4))
        read("",delay:5); read("Another draft before pausing."); r.pause()
        try check(r.entries.map(\.id) == [promptID] && vault.all().map(\.text) == [final],
                  "\(source) focus, prefill, interrupted reads and pause never publish fragments")
        r.start()
        read(""); read("Please correct the spelling.")
        read("Please correct my spelling.",17)
        read("")
        check(r.entries.count == 2 && r.entries.first?.text == "Please correct my spelling.",
              "\(source) a second inline replacement forms a separate whole draft")
        read("A private unfinished note")
        let out = root.appendingPathComponent("final-prompts-" + bundle + ".jsonl")
        guard r.finishExport(to:out) else { check(false,"\(source) export with unfinished input"); continue }
        let rows = try Data(contentsOf:out).split(separator:10).map {
            try JSONSerialization.jsonObject(with:Data($0)) as! [String:Any]
        }
        check(rows.compactMap{$0["text"] as? String} == [final,"Please correct my spelling."] &&
              rows.allSatisfy{ $0["kind"] as? String == "chat_draft" && $0["submissionConfirmed"] as? Bool == false },
              "\(source) no inserts, prior versions, pending note or fabricated submissions in export")
    }
}

@MainActor private func unmatchedDesktopPrompts(_ root: URL) throws {
    step("Desktop drafts stay visible after a lost preview without confirming a submission")
    let path = root.appendingPathComponent("unmatched-desktop")
    let r = Recorder(options:Options(["--show"]),base:path,simulated:true)
    r.appear(); r.simulateAccess(true,screen:false)
    r.policy.apps = [Policy.codexID:Policy.chatName, Policy.claudeID:"Claude"]
    r.policy.tools = []; r.policy.docs = false; r.policy.slackWeb = false
    r.policy.replyScope = .withChatGPT; r.confirmSetup()
    let window = AXUIElementCreateApplication(9672)
    let key = FieldID(pid:9671,field:AXUIElementCreateApplication(9673),context:Policy.codexID,
        composer:ComposerLocation(window:window,role:"AXTextArea",identifier:"editor",bounds:nil))
    let prompt = "One word was missing from the opening line. \nCan you check the other tab?"
    for s in ["",prompt,""] { r.observe(.field(key,Policy.chatName,snap(s),true)) }
    let original = r.entries.first!, id = original.id, now = Date()
    check(r.pendingChatPreview(id) == nil && r.pendingChatStatus(id) != nil &&
          r.transcripts.first?.turns.map(\.id) == [id] && r.transcripts.first?.draftCount == 1,
          "a cleared desktop prompt appears immediately without waiting for preview text")
    for (offset,status) in [DesktopReplyStatus.streaming,.disconnected,.streaming,.left].enumerated() {
        r.acceptPendingReply(DesktopReplySample(status),key:key,expected:id,now:now.addingTimeInterval(Double(offset+1)))
    }
    check(r.transcripts.first?.id == .unlinked && r.transcripts.first?.replyCount == 0 &&
          r.transcripts.first?.turns.first?.records.first?.preview == prompt && r.entries == [original],
          "losing the chat after generation keeps the whole prompt in Other recorded exchanges")
    r.acceptPendingReply(DesktopReplySample(.noPrompt),key:key,expected:id,now:now.addingTimeInterval(3601))
    check(r.pendingChatStatus(id) == nil && r.transcripts.first?.draftCount == 1,
          "watch expiry does not hide an unmatched draft")
    let export = try JSONSerialization.jsonObject(with:JSONEncoder().encode(r.exportRecords.first!)) as! [String:Any]
    check(export["submissionConfirmed"] as? Bool == false && export["kind"] as? String == "chat_draft" &&
          export["turnId"] == nil && export["replyTo"] == nil,
          "review never promotes a clear to a submitted prompt or exports a fabricated link")
    r.reviewing = true; r.reviewingTranscripts = true
    try render(r,"unmatched-draft")
    r.pause()
    let restored = Recorder(options:Options(["--show"]),base:path,simulated:true)
    check(!restored.live && restored.transcripts.first?.turns.map(\.id) == [id] &&
          restored.transcripts.first?.counts == "0 prompts · 0 replies · 1 draft",
          "a project reopens with its unpaired draft and no active watcher")
    func observation(_ source:String,_ basis:EditSummary.Basis,_ end:EditSummary.End,
                     _ issue:EditSummary.Interruption? = nil) -> Entry {
        Entry(id:UUID(),source:source,method:.field,startedAt:now,updatedAt:now,fragments:["A different draft."],
              edit:EditSummary(basis:basis,revisions:3,end:end,interruption:issue))
    }
    let claude = observation("Claude",.draft,.cleared)
    let drafts = [observation(Policy.chatName,.draft,.editing), observation(Policy.chatName,.draft,.focus),
                  observation(Policy.chatName,.insertion,.cleared), observation(Policy.chatName,.draft,.change,.activity),
                  observation(Policy.chatName,.draft,.cleared,.selection), observation("Slack",.draft,.cleared)]
    let review = WritingRecord.transcripts(WritingRecord.group(drafts + [claude,original]))
    check(review.count == 1 && review.first?.turns.map(\.id) == [id,claude.id] && review.first?.draftCount == 2,
          "only whole cleared agent drafts qualify, never partial insertions, interruptions or unrelated text")
    let answer = Entry(id:UUID(),source:original.source,method:.visibleResponse,startedAt:now,updatedAt:now,
                       fragments:["I checked the second tab."],replyTo:id)
    let paired = WritingRecord.transcripts(WritingRecord.group([answer,original]))
    check(paired.count == 1 && paired.first?.counts == "1 prompt · 1 reply" &&
          paired.first?.turns.first?.records.map(\.id) == [id,answer.id],
          "a later answer completes the original row exactly once")
}

@MainActor private func backgroundWorkReplies(_ root: URL) throws {
    step("Independent pending Work replies survive focus and route changes")
    let r = Recorder(options:Options(["--show"]),base:root.appendingPathComponent("background-work"),simulated:true)
    r.appear(); r.simulateAccess(true,screen:false)
    r.policy.apps = [Policy.codexID:Policy.chatName]; r.policy.tools = []
    r.policy.docs = false; r.policy.slackWeb = false; r.policy.replyScope = .withChatGPT; r.confirmSetup()
    let window = AXUIElementCreateApplication(9618), other = AXUIElementCreateApplication(9619)
    let k1 = FieldID(pid:9600,field:AXUIElementCreateApplication(9616),context:Policy.codexID,
        composer:ComposerLocation(window:window,role:"AXTextArea",identifier:"editor",bounds:nil))
    let k2 = FieldID(pid:9600,field:AXUIElementCreateApplication(9617),context:Policy.codexID,
        composer:ComposerLocation(window:other,role:"AXTextArea",identifier:"editor",bounds:nil))
    let a = "Tell me the color of the violet kite.", b = "Tell me about the lighthouse outside."
    let now = Date()
    func send(_ key:FieldID,_ prompt:String) -> UUID {
        for value in ["",prompt,""] { r.observe(.field(key,Policy.chatName,snap(value),true)) }
        return r.entries.first!.id
    }
    func state(_ kind:DesktopReplyStatus, _ route:String, _ user:AXUIElement? = nil,_ answer:String? = nil) -> DesktopReplySample {
        var sample = DesktopReplySample(kind,user:user,answer:answer,route:route)
        sample.stopControl = kind == .streaming
        sample.wholeUserBubble = user != nil
        return sample
    }
    let id1 = send(k1,a)
    r.acceptPendingReply(state(.streaming,"first"),key:k1,expected:id1,now:now.addingTimeInterval(0.5))
    r.changeFocus()
    let id2 = send(k2,b)
    let q2 = AXUIElementCreateApplication(9621)
    r.acceptPendingReply(state(.streaming,"second",q2),key:k2,expected:id2,now:now.addingTimeInterval(1))
    r.changeFocus()
    r.acceptPendingReply(state(.changed,"other"),key:k1,expected:id1,now:now.addingTimeInterval(2))
    check(r.pendingChatStatus(id1) != nil && r.pendingChatStatus(id2) != nil,
          "new conversation and focus changes retain both outstanding turns")
    let q1 = AXUIElementCreateApplication(9620)
    for t in [2.1,3.4] {
        r.acceptPendingReply(state(.checking,"second",q2,"A tall white lighthouse."),key:k2,expected:id2,now:now.addingTimeInterval(t))
    }
    for t in [3.5,5.0] {
        r.acceptPendingReply(state(.checking,"first",q1,"Violet fabric."),key:k1,expected:id1,now:now.addingTimeInterval(t))
    }
    check(r.entries.filter{$0.method.isReply}.count == 2 &&
          r.entries.contains{$0.replyTo == id1 && $0.text == "Violet fabric."} &&
          r.entries.contains{$0.replyTo == id2 && $0.text == "A tall white lighthouse."},
          "both final replies save while no writing field has focus")
    check(r.reviewGroups.map(\.id) == [id1,id2] &&
          r.reviewGroups[0].records.map(\.preview) == [a,"Violet fabric."] &&
          r.reviewGroups[1].records.map(\.preview) == [b,"A tall white lighthouse."],
          "the newest answer brings its own prompt to the top when replies arrive out of order")
    let testVault = try Vault(base:root.appendingPathComponent("pairs"))
    for entry in r.entries { try testVault.put(entry) }
    let restored = try WritingRecord.group(testVault.all())
    check(WritingRecord.reviewGroups(restored).map(\.id) == [id1,id2],"reopening a project restores pairs from existing reply links")
    let file = root.appendingPathComponent("paired.jsonl")
    try testVault.export(records:restored,to:file)
    let rows = try Data(contentsOf:file).split(separator:10).map {
        try JSONSerialization.jsonObject(with:$0) as! [String:Any]
    }
    check(rows.compactMap{$0["turnId"] as? String} == [id1,id2,id2,id1].map(\.uuidString) &&
          rows.compactMap{$0["role"] as? String} == ["user","user","assistant","assistant"] &&
          rows.compactMap{$0["replyTo"] as? String} == [id2.uuidString,id1.uuidString],
          "chronological JSONL has a shared local turnId on both sides and preserves replyTo")
    r.setIncluded(id1,false)
    check(r.exportRecords.count == 2 && r.exportRecords.allSatisfy { $0.turnId == id2 },
          "excluding a prompt hides the entire turn from export")
    r.setIncluded(id1,true)
    let answerID = r.entries.first{$0.replyTo == id1}!.id
    r.setIncluded(answerID,false)
    check(r.exportRecords.count == 3 && r.exportRecords.first{$0.id == id1}?.turnId == nil,
          "a reply excluded separately leaves no link on the exported prompt")
    r.setIncluded(answerID,true)
    let third = send(k1,a)
    r.acceptPendingReply(state(.streaming,"first"),key:k1,expected:third,now:now.addingTimeInterval(6))
    r.changeFocus()
    for t in [7.0,9.0] {
        r.acceptPendingReply(state(.checking,"first",q1,"Violet fabric."),key:k1,expected:third,now:now.addingTimeInterval(t))
    }
    check(!r.entries.contains{$0.replyTo == third},"a repeated prompt cannot reuse an earlier complete bubble")
    r.pause()
    check(r.pendingChatStatus(third) == nil,"pause invalidates the background reader")
    let frame = CGRect(x:0,y:0,width:800,height:650)
    let page = ReplyFixture("AXWebArea",frame)
    page.pageURL = URL(string:"app://-/index.html#/c/flat")
    let editor = ReplyFixture("AXTextArea",CGRect(x:270,y:590,width:470,height:34))
    let q = ReplyFixture("AXGroup")
    let qc = ReplyFixture("AXButton"); qc.label = "Copy"
    q.childrenInChat = [ReplyFixture("AXStaticText",nil,a),qc]
    let reply = ReplyFixture("AXGroup")
    let done = ReplyFixture("AXButton"); done.label = "Copy response"
    reply.childrenInChat = [ReplyFixture("AXStaticText",nil,"A violet kite."),done]
    let form = ReplyFixture("AXGroup",CGRect(x:260,y:580,width:500,height:60))
    form.childrenInChat = [editor]
    let sidebar = ReplyFixture("AXGroup",CGRect(x:0,y:0,width:200,height:650))
    sidebar.childrenInChat = [ReplyFixture("AXStaticText",nil,"An unrelated conversation")]
    page.childrenInChat = [sidebar,q,reply,form]
    let baseline = ChatBaseline(page:window,route:"flat",tail:[],windowOnly:true,workColumn:true)
    let result = WorkConversation.read(editor,window:window,frame:frame,before:baseline,prompt:a,sawStop:true)
    check(result.answer == "A violet kite." && result.wholeUserBubble,
          "frameless message siblings on the editor path can produce a complete reply")
    check(result.layout?.contains(where:{$0.contains(a) || $0.contains("A violet kite.")}) == false &&
          sidebar.reads == 0,"layout diagnostics contain structural facts only")

    // A single message panel can outlive the composer. Drive the real
    // scanner with the old input detached, then a complete page redraw.
    let host = ReplyFixture("AXWindow",frame)
    host.childrenInChat = [page]
    let panel = ReplyFixture("AXGroup",CGRect(x:250,y:70,width:520,height:460))
    let stop = ReplyFixture("AXButton"); stop.label = "Stop working"
    form.childrenInChat = [editor,stop]
    panel.childrenInChat = [q]
    page.childrenInChat = [sidebar,panel,form]
    let prior = ChatBaseline(page:host.identity,route:"flat",tail:[],windowOnly:true,workColumn:true)
    let pending = WorkConversation.read(editor,window:host.identity,frame:frame,before:prior,prompt:a,sawStop:false)
    check(pending.status == .streaming && pending.transcript != nil,"only an actual sent bubble pins a transcript")
    let location = ComposerLocation(window:host.identity,role:"AXTextArea",identifier:"editor",bounds:editor.chatBounds)
    let original = FieldID(pid:9600,field:editor.identity,context:Policy.codexID,composer:location)
    var watch = DesktopReplyWatch(key:original,before:prior,prompt:r.entries.first{$0.id == id1}!,at:now)!
    watch.distinctPrompt = true
    _ = watch.observe(pending,at:now)
    watch.suspend()
    page.childrenInChat = [sidebar,panel]
    panel.childrenInChat = [q,reply]
    func retained() -> DesktopReplySample? {
        WorkConversation.retained(page:page,region:panel,before:watch.readBaseline,prompt:a,sawStop:true)
    }
    check(retained()?.answer == "A violet kite.","the verified message panel can finish after the input disappears")
    done.label = "Copy"
    check(retained()?.answer == nil,"a generic Copy without a composer cannot end the pending turn")
    do {
        // The first answer is still mounted, but the latest speaker now
        // belongs to a second turn. Neither its text nor its buttons apply.
        let user = ReplyFixture("AXHeading",nil,"You said:")
        let assistant = ReplyFixture("AXHeading",nil,"ChatGPT said:")
        let question = q.childrenInChat!.first!
        let response = ReplyFixture("AXStaticText",nil,"A violet kite.")
        let first = [user,question,assistant,response,done]
        let next = [ReplyFixture("AXHeading",nil,"You said:"),ReplyFixture("AXStaticText",nil,b),
                    ReplyFixture("AXHeading",nil,"ChatGPT said:"),ReplyFixture("AXStaticText",nil,"A lighthouse."),stop]
        panel.childrenInChat = first + next
        var late = watch
        guard let sample = retained() else { check(false,"the previous verified turn is still mounted"); return }
        check(sample.answer == "A violet kite." && sample.visibleMessages == ["A violet kite."] &&
              !sample.stopControl && late.observe(sample,at:now.addingTimeInterval(580)) == nil,
              "a new labelled turn bounds the pending answer without supplying its Stop button")
        check(late.observe(sample,at:now.addingTimeInterval(582))?.replyTo == id1,
              "two stable samples still complete a long-running answer after a follow-up")
        panel.childrenInChat = [user,question,assistant,response] + next + [done]
        check(retained()?.answer == nil,"a later user's completion buttons cannot finish an earlier update")
        panel.childrenInChat = [user,ReplyFixture("AXStaticText",nil,a),assistant,response,done] + next
        check(retained() == nil,"a lookalike previous prompt with a new node is ineligible")
        panel.childrenInChat = first + next
        question.raw = a + " Another question."
        check(retained()?.answer == nil,"a recycled node with a longer prompt cannot satisfy a pending check")
        question.raw = a
        check(WorkConversation.retained(page:page,region:panel,before:watch.readBaseline,prompt:a,sawStop:false)?.answer == nil,
              "without observed generation the check cannot step back from a later user turn")
        check(WorkConversation.read(editor,window:host.identity,frame:frame,before:prior,prompt:a,sawStop:true).answer == nil,
              "the ordinary reader cannot search a previous turn without an original panel")
        panel.childrenInChat = [user,question] + next + [done]
        check(retained()?.answer == nil,"the following response cannot be borrowed for an unanswered prompt")
        panel.childrenInChat = first + next + next
        check(retained()?.answer == nil,"live retry does not search through multiple later turns")
        panel.childrenInChat = [q,reply]
    }
    done.label = "Copy response"
    let otherQ = ReplyFixture("AXGroup")
    otherQ.childrenInChat = [ReplyFixture("AXStaticText",nil,a),qc]
    panel.childrenInChat = [otherQ,reply]
    check(retained() == nil,"a replacement bubble with identical text cannot reuse the background transcript")
    panel.childrenInChat = [q,reply]
    page.pageURL = URL(string:"app://-/index.html#/c/another")
    check(retained() == nil,"a changed page cannot supply a background answer")
    let fresh = ReplyFixture("AXTextArea",editor.chatBounds)
    form.childrenInChat = [fresh]
    var wrapped = form
    for _ in 0..<21 {
        let group = ReplyFixture("AXGroup")
        group.traits?.collapsed = true
        group.childrenInChat = [wrapped]
        wrapped = group
    }
    page.childrenInChat = [sidebar,panel,wrapped]
    func recover() -> ReplyFixture? {
        WorkConversation.returningEditor(window:host,location:location,route:"flat",identifier:{ _ in "editor" })
    }
    check(recover() == nil,"do not rebind to the same input on a different route")
    page.pageURL = URL(string:"app://-/index.html#/c/flat")
    fresh.traits?.protected = true
    check(recover() == nil,"protected inputs are ineligible on return")
    fresh.traits?.protected = false
    let another = ReplyFixture("AXTextArea",editor.chatBounds)
    form.childrenInChat = [fresh,another]
    check(recover() == nil,"ambiguous replacement editors fail closed")
    func findOnOpen() -> ReplyFixture? {
        WorkConversation.returningEditor(window:host,location:nil,route:nil,identifier:{ _ in nil })
    }
    check(findOnOpen() == nil,"an open-chat scan also rejects competing composers")
    form.childrenInChat = [fresh]
    panel.childrenInChat = [otherQ,reply]
    check(recover() === fresh && fresh.reads == 0 && sidebar.reads == 0,
          "the new editor is found without keyboard focus or reading any field or sidebar text")
    check(findOnOpen() === fresh && fresh.reads == 0 && sidebar.reads == 0,
          "a chat opened from the sidebar needs no earlier input location, click or new message")
    var caught = WorkConversation.read(fresh,window:host.identity,frame:frame,before:watch.readBaseline,prompt:a,sawStop:true)
    caught.resumedEditor = FieldID(pid:9600,field:fresh.identity,context:Policy.codexID,composer:location)
    check(watch.observe(caught,at:now.addingTimeInterval(12)) == nil && watch.status == .checking &&
          CFEqual(watch.key.field,fresh.identity),"a rebuilt chat must pass the exact prompt and wait for stability")
    check(watch.observe(caught,at:now.addingTimeInterval(14))?.replyTo == id1,
          "catch-up attaches to the original local prompt after both editor and user node change")
}

// Drive the same documented payloads through the real recorder and vault.

// Claude desktop 20.10192.1. The heading summarizes the answer, the loose
// text announces progress, and each toolbar contains its own timestamp.
@MainActor private func numberedClaudeReplies(_ root: URL) throws {
    step("Numbered Claude chats, background completion, matching and review")
    typealias Node = ChatFixture
    func text(_ value:String) -> Node { Node("AXStaticText",value) }
    func group(_ children:[Node],_ name:String = "") -> Node { Node("AXGroup",label:name,children:children) }
    func button(_ name:String) -> Node { Node("AXButton",label:name) }
    func bar(_ controls:[Node]) -> Node { Node("AXToolbar",label:"Message actions",children:controls) }
    let question = "What is in the box?"
    let answer = "There’s a tiny silver key. 🗝️\n\nTry the blue door."
    let activity = text("Checking how to interpret this question.")
    let sidebar = text("An unrelated chat")
    let editor = Node("AXTextArea",label:"Write your prompt to Claude")
    let composer = group([group([editor]),button("Use voice mode")])
    let pane = group([composer])
    let main = group([Node("AXToolbar",label:"Page tools"),pane],"Primary pane")
    let page = Node("AXWebArea",children:[group([group([group([sidebar],"Sidebar"),main])])])
    page.pageURL = URL(string:"https://claude.ai/new")
    let window = Node("AXWindow",children:[page])
    let place = ComposerLocation(window:window.identity,role:"AXTextArea",identifier:"composer",bounds:nil)
    let key = FieldID(pid:333,field:editor.identity,context:Policy.claudeID,composer:place)
    func read(_ start: ChatBaseline? = nil, _ prompt: String = "What is in the box? ") -> DesktopReplySample {
        DesktopChatReader.inspect(editor,window:window.identity,appID:Policy.claudeID,
                                  before:start,prompt:start == nil ? nil : prompt)
    }
    func user(_ ordinal:Int,_ total:Int) -> Node {
        group([Node("AXHeading",children:[text("You said: " + question)]),
               group([text(question),bar([text("2:20 AM"),button("Retry"),button("Edit"),button("Copy")])])],
              "Message \(ordinal) of \(total)")
    }
    func response(_ total:Int, complete:Bool = true) -> Node {
        let summary = Node("AXHeading",label:"Claude responded: There's a tiny silver key.")
        let content = group([text("There’s a tiny "),text("silver key. 🗝️"),text("Try the blue door.")])
        let tools = bar([button("Copy"),button("Read aloud"),button("Good response"),button("Bad response"),button("Retry"),text("2:37 AM")])
        return group([group([summary,activity,content] + (complete ? [tools] : []))],"Message \(total) of \(total)")
    }
    let project = root.appendingPathComponent("numbered-Claude")
    let r = Recorder(options:Options(["--show"]),base:project,simulated:true)
    r.appear(); r.simulateAccess(true,screen:false)
    r.policy.apps = [Policy.claudeID:"Claude"]; r.policy.tools = []
    r.policy.docs = false; r.policy.slackWeb = false; r.policy.agentReplies = true
    r.confirmSetup()
    func send(_ initial:DesktopReplySample) -> UUID {
        func field(_ s:String) { r.observe(.field(key,"Claude",snap(s),true)) }
        field("")
        r.acceptDesktopSample(initial,key:key,expected:nil,now:Date())
        var s = ""
        for ch in question + " " { s.append(ch); field(s) }
        field("")
        return r.entries.first!.id
    }
    let start = read()
    guard let base = start.baseline, base.claudeCount == 0 else { check(false,"Claude /new baseline"); return }
    let id = send(start)
    let rows = group([user(1,1)])
    let messages = group([text("Use the arrow keys to move between messages."),rows],"Chat messages")
    pane.childrenInChat = [messages,composer]
    page.pageURL = URL(string:"https://claude.ai/chat/one")
    let echo = read(base)
    check(echo.status == .noAnswer && echo.wholeUserBubble,"read the new user message before the assistant arrives")
    let remounted = Node("AXTextArea",label:"Write your prompt to Claude")
    composer.childrenInChat = [group([remounted])]
    var fromPage = ClaudeConversation<Node>()
    let detached = fromPage.read(page:page,before:base,prompt:question)
    check(ClaudeConversation<Node>.page(of:editor) == nil && detached?.user === echo.user,
          "the original chat stays readable after the composer is destroyed")
    composer.childrenInChat = [group([editor])]
    let promptRow = user(1,2)
    rows.childrenInChat = [promptRow,response(2,complete:false)]
    check(read(base).status == .noFinish,"a summary or progress line never completes the answer")
    rows.childrenInChat = [promptRow,response(2)]
    composer.childrenInChat = [group([editor]),button("Stop generating")]
    check(read(base).status == .streaming,"stop control blocks an otherwise complete answer")
    composer.childrenInChat = [group([editor]),button("Use voice mode")]
    let finished = read(base)
    check(finished.answer == answer && finished.wholeUserBubble && activity.reads == 0 && sidebar.reads == 0,
          "read only the full body, skipping headings, timestamps, status and sidebar")
    check(read(base,"What is in").answer == nil,"a prompt prefix cannot claim the answer")
    let otherPage = Node("AXWebArea",children:[main])
    otherPage.pageURL = page.pageURL
    var foreign = ClaudeConversation<Node>()
    check(foreign.read(page:otherPage,before:base,prompt:question)?.status == .changed,
          "the first reply cannot be sourced from another page")
    page.childrenInChat = [main]
    let now = Date()
    r.acceptPendingReply(echo,key:key,expected:id,now:now)
    r.changeFocus()
    for delay in [1.0,2.5,4.0] {
        r.acceptPendingReply(finished,key:key,expected:id,now:now.addingTimeInterval(delay))
    }
    check(r.reviewRecords.count == 2 && r.reviewRecords.first?.first.replyTo == id &&
          r.reviewRecords.first?.first.text == answer && r.reviewRecords.first?.source == "Claude",
          "Claude alone can finish once in the background and appear in review")
    let existing = read()
    guard let prior = existing.baseline, prior.claudeCount == 2 else { check(false,"Claude numbered baseline"); return }
    rows.childrenInChat = [user(1,2),response(2)]
    check(read(prior).answer == nil,"remounting a previous identical turn cannot produce a new response")
    let next = send(existing)
    rows.childrenInChat = [user(3,4),response(4)]
    page.pageURL = URL(string:"https://claude.ai/chat/two")
    check(read(prior).status == .changed,"a different conversation cannot supply the answer")
    page.pageURL = URL(string:"https://claude.ai/chat/one")
    let again = read(prior)
    check(again.answer == answer,"a genuine repeated prompt works with virtualized earlier turns")
    r.pause(); r.start()
    for t in [6.0,8.0] { r.acceptPendingReply(again,key:key,expected:next,now:now.addingTimeInterval(t)) }
    check(!r.entries.contains { $0.replyTo == next },"pause cancels pending Claude reads")
    let output = root.appendingPathComponent("claude-rendered.jsonl")
    check(r.finishExport(to:output),"export the Claude desktop reply")
    let exported = try Data(contentsOf:output).split(separator:10).map { try JSONSerialization.jsonObject(with:$0) as! [String:Any] }
    let saved = exported.filter { $0["role"] as? String == "assistant" }
    check(saved.count == 1 && saved.first?["text"] as? String == answer && saved.first?["replyTo"] as? String == id.uuidString,
          "a single linked assistant message in the real JSONL export")

    // A fresh conversation may expose only row 1 while reporting a total of
    // two. The second row must not then be mistaken for pre-existing history.
    let checkRoot = root.appendingPathComponent("numbered-claude-live")
    let capture = Recorder(options:Options(["--show"]),base:checkRoot,simulated:true)
    capture.appear()
    capture.simulateAccess(true,screen:false)
    capture.policy = TestSource.claude.policy
    capture.policy.agentReplies = true
    capture.confirmSetup()
    var cursor = ClaudeCursor()
    cursor.openedNewChat(in:window.identity)
    let sent = group([group([]),Node("AXHeading",children:[text("You said: " + question)]),
                      group([text(question),button("Show message actions")])],"Message 1 of 2")
    rows.childrenInChat = [sent,group([])]
    func observe() throws -> ClaudeFrame {
        try cursor.read(page:page,window:window.identity,route:"one",importRoute:nil)
    }
    do {
        var steps = ClaudeUpdates()
        let first = "I checked the wind.", second = "Now measuring the waves."
        let full = first + "\n\n" + second + "\n\n" + answer
        for sample in ["I checked",first,first,first+"\n\n"+second,first+"\n\n"+second] { steps.observe(sample) }
        let result = steps.completed(ClaudeExchange(index:1,prompt:question,answer:full))
        check(result.progress == [first,second] && result.answer == answer && result.fullText == full,
              "Claude checkpoints become separate ordered progress without repeating the final answer")
        var collapsed = ClaudeUpdates()
        for sample in ["token=private","token=private",first,first] { collapsed.observe(sample) }
        let restored = collapsed.completed(ClaudeExchange(index:1,prompt:question,answer:answer))
        check(restored.progress == [first] && restored.answer == answer,"visible progress retained after collapse without suspect content")
        var chunk = ClaudeUpdates()
        chunk.observe("There’s"); chunk.observe("There’s")
        check(chunk.completed(ClaudeExchange(index:1,prompt:question,answer:answer)).progress == nil,
              "stable partial text in the same paragraph never becomes another step")
    }
    let pending = try observe()
    check(pending.exchanges.isEmpty,"do not save Claude's unfinished numbered turn")
    let checkpoint = "I’ll check the sea chart."
    composer.childrenInChat = [group([editor]),button("Stop generating")]
    rows.childrenInChat = [sent,group([group([Node("AXHeading","",label:"Claude responded: " + checkpoint),
        button("Activity"),text("A hidden control label"),group([text(checkpoint)])])],"Message 2 of 2")]
    let early = try observe()
    capture.receiveClaude(early)
    let later = try observe()
    check(early.preview == checkpoint && later.preview == checkpoint && capture.entries.isEmpty &&
          capture.claudePreview == checkpoint, "streaming Claude text is available before completion but kept out of stored entries")
    let nextPreview = "The coast was dark."
    rows.childrenInChat = [sent,group([group([Node("AXHeading","",label:"Claude responded: " + nextPreview),
        group([text(nextPreview)])])],"Message 2 of 2")]
    let replaced = try observe()
    check(replaced.preview == checkpoint + "\n\n" + nextPreview && capture.entries.isEmpty,
          "Claude keeps the previous public update visible while its replacement streams")
    composer.childrenInChat = [group([editor]),button("Use voice mode")]
    let end = "The last sentence is different each time. 🧭"
    let body = "The coast was dark. Two ships passed."
    rows.childrenInChat = [sent,group([group([Node("AXHeading","",label:"Claude responded: The coast was dark."),
                   text(body),group([text(end)]),bar([button("Copy"),button("Read aloud")])])],"Message 2 of 2"),group([])]
    let initialPass = try observe()
    let stablePass = try observe()
    check(initialPass.exchanges.isEmpty && stablePass.exchanges.count == 1,"require a completed stable Claude pair")
    capture.receiveClaude(stablePass)
    capture.receiveClaude(stablePass)
    capture.pause()
    check(capture.entries.first?.progressMessages == [checkpoint] && capture.claudePreview == nil,
          "the public Claude checkpoint survives collapse once, and pausing removes previews")
    check(capture.entries.first?.fullResponse() == [checkpoint,body,end].joined(separator:"\n\n"),
          "Claude desktop response text keeps the previous update and completed answer once")
    check(capture.reviewGroups.count == 1 && capture.entries.count == 2 &&
          capture.entries.first?.text == body + "\n\n" + end && capture.entries.last?.text == question,
          "the original Write review keeps a matched complete pair without a keypress or duplicate")
    check(capture.transcripts.count == 1 && capture.transcripts.first?.replyCount == 1,"group Claude by local conversation identity")
    let formal = Node("AXList",children:[
        group([Node("AXListMarker","• "),text("m′ = m, so m(1) = e.")]),
        group([Node("AXListMarker","• "),text("m′ = m(t) − m(t−1).")])
    ])
    let beforeList = "Two checkpoints."
    let afterList = "The answer is e² − e."
    rows.childrenInChat = [sent,group([group([Node("AXHeading","",label:"Claude responded: Two checkpoints."),
        button("Working through the math"),group([text("Activity A."),text("Activity B."),text("Activity C."),text("Activity D.")]),
        group([text(beforeList)]),formal,button("Check a calculation"),
        text(afterList),bar([button("Copy"),button("Good response")])])],"Message 2 of 2")]
    let withList = try cursor.read(page:page,window:window.identity,route:"one",importRoute:"one")
    check(withList.exchanges.first?.answer == [beforeList,"• m′ = m, so m(1) = e.","• m′ = m(t) − m(t−1).",afterList].joined(separator:"\n\n"),
          "a multi-stage answer keeps both list items, drops activity buttons and retains its last line")
    let completed = root.appendingPathComponent("claude-chat.jsonl")
    check(capture.finishExport(to:completed),"Write desktop export after direct capture")
    let data = try String(contentsOf:completed,encoding:.utf8)
    check(data.contains(end) && data.contains(question) && !data.contains("claude.ai/chat"),"no chat address in exported turns")
}

@MainActor private func codexHookReplies(_ root: URL) throws {
    step("Codex completion hook records exact text without a visible reply or focused window")
    let base = root.appendingPathComponent("completion-hook")
    let r = Recorder(options:Options(["--show"]),base:base,simulated:true)
    r.appear(); r.simulateAccess(true,screen:false)
    r.policy.apps = [Policy.codexID:Policy.chatName]; r.policy.tools = []
    r.policy.docs = false; r.policy.slackWeb = false
    r.policy.replyScope = .withChatGPT; r.confirmSetup()
    let window = AXUIElementCreateApplication(9648)
    let key = FieldID(pid:9640,field:AXUIElementCreateApplication(9646),context:Policy.codexID,
        composer:ComposerLocation(window:window,role:"AXTextArea",identifier:"editor",bounds:nil))
    let prompt = "What does the purple lighthouse look like?"
    let answer = "A violet lighthouse shines. 🪁\n\nIt is surrounded by snow."
    func event(_ kind:String,_ turn:String,_ values:[String:Any] = [:]) throws {
        var obj = values; obj["hook_event_name"] = kind; obj["session_id"] = "test-session"; obj["turn_id"] = turn
        CodexHookInbox.accept(try JSONSerialization.data(withJSONObject:obj),base:base)
    }
    func send() -> UUID {
        for value in ["",prompt,""] { r.observe(.field(key,Policy.chatName,snap(value),true)) }
        let id = r.entries.first!.id
        r.changeFocus()
        return id
    }
    let id = send()
    try event("UserPromptSubmit","first",["prompt":prompt,"transcript_path":NSNull()])
    r.pollHistories()
    check(r.codexHookNote?.contains("prompt received") == true,"prompt hook is visible in diagnostics")
    try event("Stop","different",["last_assistant_message":answer])
    r.pollHistories()
    check(!r.entries.contains{$0.method.isReply},"unrelated turn ignored")
    try event("Stop","first",["last_assistant_message":answer,"tool_output":"ignored"])
    r.pollHistories()
    check(r.entries.filter{$0.replyTo == id}.map(\.text) == [answer],"exact hook text saved and attached")
    check(r.codexHookNote?.contains("completed reply received") == true,"hook completion is visible in diagnostics")
    try event("Stop","first",["last_assistant_message":answer]); r.pollHistories()
    check(r.entries.filter{$0.replyTo == id}.count == 1,"duplicate stop ignored")
    try event("UserPromptSubmit","paused",["prompt":prompt]); r.pause()
    try event("Stop","paused",["last_assistant_message":"Paused content"])
    r.start(); try event("Stop","paused",["last_assistant_message":"Old interval"]); r.pollHistories()
    check(r.entries.filter{$0.method.isReply}.count == 1,"no reply crosses recording intervals")
    r.pause()

    let config = root.appendingPathComponent("test-hook-config.json")
    let existing = ["hooks":["Stop":[["hooks":[["type":"command","command":"echo existing"]]]]]]
    try JSONSerialization.data(withJSONObject:existing).write(to:config)
    let exe = "/some path/DiffData Write.app/Contents/MacOS/DiffDataWrite"
    try CodexHookInbox.install(executable:exe,config:config)
    try CodexHookInbox.install(executable:exe,config:config)
    let obj = try JSONSerialization.jsonObject(with:Data(contentsOf:config)) as! [String:Any]
    let hooks = obj["hooks"] as! [String:[[String:Any]]]
    check(hooks["Stop"]?.count == 2 && hooks["UserPromptSubmit"]?.count == 1 && hooks["Interrupt"]?.count == 1,
          "installer preserves existing hook and is idempotent")
    try CodexHookInbox.install(executable:exe,config:config,remove:true)
    let cleaned = try JSONSerialization.jsonObject(with:Data(contentsOf:config)) as! NSDictionary
    check(cleaned.isEqual(to:existing),"uninstall leaves unrelated hooks intact")
}

private func audioFixture(_ format: AVAudioFormat, frames: Int) throws -> CMSampleBuffer {
    let pcm = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(frames))!
    pcm.frameLength = pcm.frameCapacity
    for i in 0..<frames {
        let value = Float(sin(Double(i) * 2 * .pi * 300 / format.sampleRate)) * 0.45
        if let data = pcm.floatChannelData {
            data[0][i] = value
            if format.channelCount > 1 { data[1][i] = value * 0.5 }
        } else {
            pcm.int16ChannelData![0][i] = Int16(value * 32767)
        }
    }
    var result: CMSampleBuffer?
    guard CMAudioSampleBufferCreateWithPacketDescriptions(allocator:nil,dataBuffer:nil,dataReady:false,
            makeDataReadyCallback:nil,refcon:nil,formatDescription:format.formatDescription,
            sampleCount:frames,presentationTimeStamp:.zero,packetDescriptions:nil,sampleBufferOut:&result) == noErr,
          let result, CMSampleBufferSetDataBufferFromAudioBufferList(result,blockBufferAllocator:nil,
            blockBufferMemoryAllocator:nil,flags:0,bufferList:pcm.audioBufferList) == noErr,
          CMSampleBufferSetDataReady(result) == noErr else { throw AudioIssue.format }
    return result
}

@MainActor private func microphoneLabelChecks() throws {
    step("Browser call mic labels, standalone dictation and older transcript records")
    let now = Date()
    func record(_ mode: AudioMode, _ client: CallApp) -> Entry? {
        let session = AudioSession(mode,client:client)
        let joined = MeetState(call:client.teamsWeb ? "teams:123456789012" : "/abc-defg-hij",unmuted:true)
        var saved: Entry?, preview: String?
        session.store = { saved = $0; return true }
        session.preview = { if let text = $0 { preview = text } }
        session.simulatedDecoder = { _,done in done(.success("Sample.")) }
        session.simulate(at:now,meeting:mode == .meet ? joined : nil)
        session.receive(AudioBlock(track:.microphone,time:now,samples:[Float](repeating:0.1,count:8000)))
        if mode == .meet { session.confirmMeet(joined,at:now.addingTimeInterval(0.5)) }
        session.finish()
        check(preview == (saved?.audio?.displayLabel ?? "") + " · Sample.","mic preview uses the review label")
        return saved
    }
    let voice = record(.voice,.teamsChrome)
    check(voice?.audio?.application == nil && voice?.audio?.provider == nil && voice?.audio?.displayLabel == "Microphone",
          "Mic only cannot inherit the last selected call service or browser")
    for client in CallApp.automatic {
        guard var entry = record(.meet,client) else { check(false,"missing call mic segment"); continue }
        let source = client.teamsWeb ? "Teams · Microphone" : "Microphone"
        check(entry.valid && entry.source == source && entry.audio?.application == client.application &&
              entry.audio?.displayLabel == client.callName + " · Microphone",
              "show \(client.callName) while preserving the mic source")
        entry.audio?.application = nil
        let old = try JSONDecoder().decode(Entry.self,from:JSONEncoder().encode(entry))
        check(old.valid && old.audio?.displayLabel == source && WritingRecord.group([old],excluding:[old.id]).isEmpty,
              "older mic entries remain valid and respect exclusions without guessing a browser")
    }
}

@MainActor private func speechChecks(_ root: URL) async throws {
    try microphoneLabelChecks()
    step("Safari and microphone PCM, segmentation, WAV and Meet boundaries")
    let converter = SpeechPCM()
    for format in [AVAudioFormat(standardFormatWithSampleRate:16_000,channels:1)!,
                   AVAudioFormat(standardFormatWithSampleRate:48_000,channels:1)!,
                   AVAudioFormat(standardFormatWithSampleRate:48_000,channels:2)!,
                   AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:44_100,channels:1,interleaved:true)!] {
        let input = try audioFixture(format,frames:Int(format.sampleRate)/100)
        var frames = [Float]()
        for _ in 0..<100 { frames += try converter.read(input) }
        check((15_850...16_050).contains(frames.count),"one second of device audio becomes 16 kHz mono")
        check(frames.max()! > 0.12 && frames.min()! < -0.12,"conversion retains nonzero audio")
    }
    let now = Date(timeIntervalSince1970:1730100100)
    let tone = [Float](repeating:0.15,count:8_000)
    let native = AVAudioPCMBuffer(pcmFormat:AVAudioFormat(standardFormatWithSampleRate:48_000,channels:1)!,frameCapacity:4800)!
    native.frameLength = 4800
    for i in 0..<4800 { native.floatChannelData![0][i] = sin(Float(i) * 0.1) * 0.2 }
    // AVAudioConverter primes the resampler and emits uneven frame counts.
    // Check the stream, including its first buffer, over ten seconds.
    let microphone = SpeechPCM()
    var tapCount = 0, peak: Float = 0
    for _ in 0..<100 {
        let tap = try microphone.read(native)
        tapCount += tap.count
        peak = max(peak,tap.max() ?? 0)
    }
    check(abs(tapCount - 160_000) < 320 && peak > 0.18,"mono microphone tap tracks ten seconds within one speech frame")
    let silence = [Float](repeating:0,count:16_000)
    var weak = SpeechCuts(.microphone)
    let micNoise = [Float](repeating:0.000015,count:16_000)
    let faint = tone.map { $0 / 500 }
    check(weak.add(micNoise,at:now).isEmpty && weak.finish() == nil,"low-level room noise never queues a request")
    let soft = weak.add(micNoise + faint + micNoise,at:now)
    check(soft.count == 1 && soft[0].recognitionSamples.max()! > 0.05 && soft[0].samples.max()! < 0.001,
          "faint speech survives and receives local gain only at recognition")
    var onset = SpeechCuts(.microphone)
    let softStart = [Float](repeating:0.00003,count:6400)
    let leading = onset.add(softStart + tone + silence,at:now)
    check(leading.count == 1 && leading[0].start == now && leading[0].samples.starts(with:softStart),
          "retain a quiet first syllable up to half a second before normal microphone speech")
    var cuts = SpeechCuts(.safari)
    check(cuts.add(silence,at:now).isEmpty && cuts.finish() == nil,"silence never queues recognition")
    var clips = [SpeechClip]()
    let data = silence + tone + silence + tone
    for offset in stride(from:0,to:data.count,by:397) {
        clips += cuts.add(Array(data[offset..<min(data.count,offset+397)]),at:now.addingTimeInterval(Double(offset)/16000))
    }
    check(clips.count == 1,"a natural break produces one segment, independent of input frame size")
    let last = cuts.finish()!
    check(last.track == .safari && last.start == now.addingTimeInterval(2.3) && last.end == now.addingTimeInterval(3),
          "pre-roll, timestamps and last words on Finish")
    check(cuts.finish() == nil,"cannot flush the same speech twice")
    let wav = last.wave
    check(wav.count == 44+2*last.samples.count && wav.prefix(4) == Data("RIFF".utf8) &&
        wav[8..<12] == Data("WAVE".utf8) && Array(wav[24..<28]) == [128,62,0,0] && Array(wav[22..<24]) == [1,0],
        "mono 16 kHz WAV payload for local stdin")
    check(last.entry("[BLANK_AUDIO]",session:UUID(),engine:.whisper) == nil &&
        last.entry("password=private",session:UUID(),engine:.whisper) == nil,"blank markers and suspect text withheld")
    let continuous = cuts.add([Float](repeating:0.1,count:16_000*30),at:now)
    check(continuous.count == 2 && continuous.allSatisfy { $0.samples.count == 14*16_000 } &&
          cuts.finish()?.samples.count == 2*16_000,"long monologues split with no lost samples")
    check(MeetState.action("Turn off microphone (⌘ + d)") == .mute &&
          MeetState.action("Turn on microphone") == .unmute && MeetState.action("Leave call") == .leave &&
          MeetState.action("Mute everyone") == nil && MeetState.action("Mute") == nil,"explicit Meet actions only")
    check(MeetState.callID(URL(string:"https://meet.google.com/abc-defg-hij?authuser=0")) == "/abc-defg-hij" &&
          MeetState.callID(URL(string:"https://meet.google.com.fake/abc-defg-hij")) == nil &&
          MeetState.callID(URL(string:"http://meet.google.com/abc-defg-hij")) == nil &&
          MeetState.callID(URL(string:"https://meet.google.com/landing")) == nil,"exact Meet origin and meeting path")
    let open = MeetState(call:"synthetic-a",unmuted:true)
    let muted = MeetState(call:"synthetic-a",unmuted:false)
    let other = MeetState(call:"synthetic-b",unmuted:true)
    func block(_ track:AudioOrigin.Track,_ seconds:Double = 0,_ samples:[Float]? = nil) -> AudioBlock {
        AudioBlock(track:track,time:now.addingTimeInterval(seconds),samples:samples ?? tone)
    }
    var gate = MeetGate(open,at:now)
    gate.hold(block(.microphone)); gate.hold(block(.safari))
    try check(gate.confirm(muted,at:now.addingTimeInterval(0.6)).map(\.track) == [.safari],"discard local speech crossing mute")
    gate.hold(block(.microphone,0.6))
    try check(gate.confirm(open,at:now.addingTimeInterval(1.2)).isEmpty,"muted room audio never queued")
    gate.hold(block(.microphone,1.19))
    gate.hold(block(.safari,1.19))
    try check(gate.confirm(open,at:now.addingTimeInterval(1.5)).map(\.track) == [.safari],
              "a packet starting before unmute must be dropped only on the mic")
    gate.hold(block(.microphone,1.49))
    gate.hold(block(.safari,1.49))
    try check(gate.confirm(open,at:now.addingTimeInterval(1.8)).count == 2,
              "a continuous stream loses no packets across healthy control checks")
    func opening(_ initial: MeetState, _ final: MeetState?, after delay: Double = 0.6) -> [SpeechClip] {
        let session = AudioSession(.meet,client:.chrome)
        var decoded = [SpeechClip]()
        session.simulatedDecoder = { clip,done in decoded.append(clip); done(.success("First.")) }
        session.receive(block(.microphone,-0.6))
        session.armMeeting(initial,at:now)
        session.receive(block(.microphone,-0.1))
        session.receive(block(.microphone,0))
        session.receive(block(.application,0))
        check(decoded.isEmpty,"no speech submitted to the recognizer during setup")
        let valid = session.confirmOpening(final,at:now.addingTimeInterval(delay))
        check(valid == (final?.call == initial.call),"startup must confirm the original room")
        session.finish()
        return decoded
    }
    let early = opening(open,open)
    check(early.count == 2 && early.allSatisfy { $0.start == now && $0.samples == tone },
          "preserve the first verified half-second of both tracks, never pre-join audio")
    check(opening(open,muted).map(\.track) == [.application] &&
          opening(muted,open).map(\.track) == [.application],"opening packets respect mute and unmute")
    check(opening(open,nil).isEmpty && opening(open,other).isEmpty &&
          opening(open,open,after:1.6).isEmpty,"loss of controls, another room or a stale opening discard the buffer")
    let dual = AudioSession(.meet)
    dual.simulate(at:now,meeting:open)
    var completed = [AudioOrigin.Track]()
    var didEnd = false
    dual.simulatedDecoder = { clip,done in completed.append(clip.track); done(.success("Checked.")) }
    dual.ended = { _ in didEnd = true }
    dual.receive(block(.safari)); dual.receive(block(.microphone))
    dual.confirmMeet(open,at:now.addingTimeInterval(0.6))
    dual.finish()
    check(completed == [.safari,.microphone] && didEnd,"Finish drains both tracks even with immediate results")
    for after in [nil,other,open] {
        var gate = MeetGate(open,at:now)
        gate.hold(block(.safari))
        do {
            _ = try gate.confirm(after,at:now.addingTimeInterval(after == open ? 2.5 : 0.4))
            check(false,"missing, changed and stale call must fail closed")
        } catch { check(error is AudioIssue,"missing, changed and stale call fail closed") }
    }

    step("Manual opt-in, separate tracks, delayed results, interruptions, review and JSONL")
    let base = root.appendingPathComponent("audio-project")
    let r = Recorder(options:Options(),base:base,simulated:true)
    r.appear()
    r.policy.apps = [:]; r.policy.domains = []; r.policy.tools = []; r.policy.docs = false
    r.policy.vision = false; r.policy.slackWeb = false
    check(!r.mayStart,"empty scope cannot start")
    r.policy.manualAudio = true
    check(r.mayStart && r.simulatedPrompts.isEmpty && PermissionPlan().missing(policy:r.policy,access:false,screens:false).isEmpty,
          "manual audio alone never requires a grant on install")
    r.confirmSetup()
    check(r.live && r.canTranscribe && r.audio == nil,"project start is not microphone consent")
    r.startAudio(.voice,consent:false)
    check(r.audio == nil,"each audio session requires consent")
    r.startAudio(.meet,consent:true)
    let call = r.audio!
    call.simulate(at:now,meeting:open)
    call.simulatedDecoder = { clip,done in done(.success(clip.track == .safari ? "Remote question." : "A voice nearby.")) }
    r.startAudio(.voice,consent:true)
    check(r.audio === call && !r.canExport && !r.finishExport(to:root.appendingPathComponent("too-early")),"one live session and no partial export")
    call.receive(block(.safari)); call.receive(block(.microphone))
    call.confirmMeet(open,at:now.addingTimeInterval(0.6))
    call.receive(block(.microphone,0.6)); call.receive(block(.safari,0.6))
    call.confirmMeet(muted,at:now.addingTimeInterval(1.1))
    call.confirmMeet(nil,at:now.addingTimeInterval(1.3))
    check(r.audio == nil && r.entries.count == 2 && r.included.isEmpty,"lost controls end recording and hold both segments for review")
    check(Set(r.entries.compactMap { $0.audio?.session }) == [call.id] &&
          Set(r.entries.compactMap { $0.audio?.track }) == [.microphone,.safari],"local session and separate origin tracks")
    check(r.entries.first(where:{ $0.audio?.track == .microphone })?.updatedAt == now.addingTimeInterval(0.5),
          "no room audio from muted interval")
    check(r.reviewRecords.allSatisfy { $0.kind == .speech && $0.quality.tier == .review && $0.quality.flags.contains(.speechEstimate) },
          "speech is never a draft, reply or submitted human prompt")
    try render(r,"audio-project")
    let restored = Recorder(options:Options(),base:base,simulated:true)
    check(restored.entries.count == 2 && restored.included.isEmpty && restored.audio == nil,"exclusions persist without restoring audio")
    var resolve: ((Result<String,AudioIssue>) -> Void)?
    r.startAudio(.safari,consent:true)
    let playback = r.audio!
    playback.simulate(at:now)
    playback.simulatedDecoder = { clip,done in check(clip.track == .safari,"playback rejects mic samples"); resolve = done }
    playback.receive(block(.microphone))
    playback.receive(block(.safari))
    playback.finish()
    check(playback.finishing && resolve != nil && r.audio != nil,"finish drains accepted samples")
    resolve?(.success("Last line."))
    check(r.entries.count == 3 && r.audio == nil,"last partial clip saved once")
    for action in ["pause","sleep","switch","stop","configure","quit"] {
        r.startAudio(.voice,consent:true)
        let voice = r.audio!
        voice.simulate(at:now)
        resolve = nil
        voice.simulatedDecoder = { _,done in resolve = done }
        voice.receive(block(.safari))
        voice.receive(block(.microphone,0,tone + silence))
        check(resolve != nil,"queued synthetic voice")
        switch action {
        case "pause": r.pause(); r.start()
        case "sleep": r.interruption(.sleep,began:true); r.interruption(.sleep,began:false)
        case "switch": r.interruption(.switched,began:true); r.interruption(.switched,began:false)
        case "stop": r.stop(); r.start()
        case "configure": r.configure(); r.cancelSetup()
        default: r.closeForExit(); r.start()
        }
        resolve?(.success("Do not save this late response."))
        check(r.live && r.audio == nil && r.entries.count == 3,"\(action) cancels queued audio and cannot restore a session")
    }
    let target = root.appendingPathComponent("audio.jsonl")
    check(!r.finishExport(to:target),"transcripts excluded by default")
    let safari = r.entries.first { $0.text == "Remote question." }!
    r.setIncluded(safari.id,true)
    check(r.finishExport(to:target),"explicitly reviewed transcript exports")
    let dataOut = try Data(contentsOf:target)
    let fields = try JSONSerialization.jsonObject(with:dataOut) as! [String:Any]
    let audio = fields["audio"] as? [String:Any]
    check(fields["kind"] as? String == "speech_transcript" && fields["role"] == nil &&
          fields["submissionConfirmed"] as? Bool == false && fields["text"] as? String == "Remote question." &&
          audio?["track"] as? String == "safari" && audio?["engine"] as? String == "apple_on_device",
          "export makes no speaker, author or submission claims")
    let text = String(decoding:dataOut,as:UTF8.self)
    check(!text.contains("synthetic-a") && !text.contains("nearby") && !text.contains("samples") && !text.contains("Last line"),
          "no meeting identifier, raw audio or excluded text in JSONL")
    let vault = try ProjectStore(root:base).vault(for:r.project!)
    let files = try FileManager.default.contentsOfDirectory(at:vault.directory,includingPropertiesForKeys:nil)
    check(files.count == 3 && files.allSatisfy { $0.pathExtension == "json" },"only text entries saved")
    r.startAudio(.voice,consent:true)
    check(r.audio == nil,"no post-export recording")
}

// With ./setup-audio, exercise the real recognizer and Swift process pipes,
// using whisper.cpp's public sample. No microphone, screen or project access.
private final class CallFixture: NSObject, CallNode {
    var role: String, label: String, address: String?
    var identifier: String?
    var selectedTab: Bool?
    var children: [CallFixture]
    var enabled = true, hidden = false
    init(_ role: String, _ label: String = "", url: String? = nil, children: [CallFixture] = []) {
        self.role = role; self.label = label; address = url; self.children = children
    }
    func attr(_ name: String) -> CFTypeRef? {
        switch name {
        case "AXChildren": return children as NSArray
        case "AXEnabled": return enabled as NSNumber
        case "AXHidden": return hidden as NSNumber
        case "AXValue": return selectedTab.map { $0 as NSNumber }
        default: return nil
        }
    }
    func string(_ name: String) -> String? {
        if name == "AXDOMIdentifier" { return identifier }
        if name == "AXSubrole", selectedTab != nil { return "AXTabButton" }
        return name == "AXRole" ? role : name == "AXDescription" ? label : nil
    }
    func url(_ key: String) -> URL? { address.flatMap(URL.init(string:)) }
}

@MainActor private func safariStartPageChecks() {
    step("Safari switches to the Start Page and a loading document without a web area")
    let address = "https://teams.microsoft.com/meet/123456789012"
    let mic = CallFixture("AXButton","Mute mic"), leave = CallFixture("AXButton","Leave")
    let page = CallFixture("AXWebArea",url:address,children:[mic,leave])
    let callTab = CallFixture("AXRadioButton"), blankTab = CallFixture("AXRadioButton")
    callTab.selectedTab = true; blankTab.selectedTab = false
    let bar = CallFixture("AXOpaqueProviderGroup",children:[callTab,blankTab])
    let window = CallFixture("AXWindow",children:[bar,page])
    var reader = CallWindows<CallFixture>(.safari)
    guard let joined = reader.scan([window]).single else { check(false,"establish a Safari call"); return }
    func follow() -> CallScan { reader.scan([window],following:joined.call) }
    window.children = [bar]
    check(follow() == .none,"loss of a web area alone does not prove a switch")
    callTab.selectedTab = false; blankTab.selectedTab = true
    check(follow() == .joined(joined),"a verified switch to the Safari Start Page keeps the same call")
    mic.label = "Unmute mic"
    check(follow().single?.unmuted == false,"Start Page follows the mic action on the original page")
    bar.children = [blankTab]
    check(follow() == .none,"a missing original tab cannot be replaced by another tab at the same index")
    window.address = "https://example.org/"
    check(follow() == .none,"an unrelated document cannot authorize a closed tab with stale buttons")
    bar.children = [callTab,blankTab]
    check(follow().single?.unmuted == false,"a new document can precede its loaded web area")
    page.children = []
    check(follow() == .none,"detached button objects cannot prove the call is still active")
    page.children = [mic,leave]
    window.address = address
    window.children = [CallFixture("AXWebArea",url:address,children:[mic,leave])]
    check(follow().single == nil,"a different page with the same invite cannot take over")
}

@MainActor private func chromeTeamsMeetNowChecks() {
    step("Chrome personal Teams Meet now, from the lobby through a background tab switch")
    let url = "https://teams.live.com/v2/meet/meet-now"
    let mic = CallFixture("AXButton","Mute mic"), leave = CallFixture("AXButton","Leave")
    let page = CallFixture("AXWebArea",url:url,children:[mic,CallFixture("AXButton","Join now")])
    let window = CallFixture("AXWindow",url:url,children:[page])
    var reader = CallWindows<CallFixture>(.chrome)
    mic.identifier = "microphone-button"
    check(reader.scan([window]) == .none,"the Meet now lobby has no hang-up button")
    page.children = [mic,leave]
    check(reader.scan([window]) == .none,"the Leave label alone cannot confirm a Meet now call")
    leave.identifier = "hangup-button"
    mic.identifier = nil
    check(reader.scan([window]) == .none,"the local microphone identifier is also required")
    mic.identifier = "microphone-button"
    let observed = reader.scan([window])
    guard let joined = observed.single(for:.teamsChrome) else { check(false,"recognize Chrome Meet now"); return }
    check(joined.unmuted && observed.single(for:.chrome) == nil,"only the Teams choice can start this call")
    var trigger = CallTrigger()
    let key = CallKey(app:.teamsChrome,pid:101,call:joined.call)
    check(trigger.consider([key],ambiguous:false) == nil,"wait for confirmation")
    page.address = url + "/?p=private"
    let next = reader.scan([window]).single(for:.teamsChrome)
    check(next == joined && trigger.consider([key],ambiguous:false) == key,
          "the second scan confirms the same page and buttons without keeping query parameters")
    window.address = "https://example.org/"
    window.children = [CallFixture("AXWebArea",url:window.address)]
    mic.label = "Unmute mic"
    check(reader.scan([window],following:joined.call) == .joined(MeetState(call:joined.call,unmuted:false)),
          "read the current mute state on the original Meet now page")
    page.children = [mic]
    check(reader.scan([window],following:joined.call) == .none,"leaving Meet now in the background ends detection")
    page.children = [mic,leave]
    window.children = [page]
    for address in [url + "/chat","https://teams.live.com/v2/chat","http://teams.live.com/v2/meet/meet-now",
                    "https://teams.live.com.example.org/v2/meet/meet-now","https://teams.microsoft.com/v2/meet/meet-now"] {
        window.address = address
        page.address = address
        check(reader.scan([window]) == .none,"require the exact personal Teams Meet now route even with both controls")
    }
}

@MainActor private func teamsWindowChecks() {
    step("Teams room identity, live English controls, service isolation and browser tab changes")
    let host = "https://teams.microsoft.com"
    let meeting = "/meet/123456789012"
    let url = host + meeting + "?p=private"
    let thread = "/l/meetup-join/19%3Ameeting_Example%40thread.v2/0"
    let coords = Data(#"{"meetingCode":"123456789012","passcode":"private"}"#.utf8).base64EncodedString()
    let guest = host + "/light-meetings/launch?coords=" + coords
    check(Set(CallApp.playback.map(\.bundleID)).count == CallApp.playback.count,
          "the playback menu offers each physical application only once")
    for choice in [CallApp.teamsChrome, .teamsSafari] {
        let browser = choice.application
        check(choice.bundleID == browser.bundleID && choice.track == browser.track && choice.callName != browser.callName,
              "separate Teams choice uses the same browser and audio route")
        var reader = CallWindows<CallFixture>(browser)
        let leave = CallFixture("AXButton","Leave (⌘⇧H)")
        let mic = CallFixture("AXToggleButton","Mute mic (Command+Shift+M)")
        let toolbar = CallFixture("AXToolbar",children:[mic,CallFixture("AXButton","Join now")])
        let page = CallFixture("AXWebArea",url:url,children:[toolbar])
        let window = CallFixture("AXWindow",url:browser == .safari ? url : nil,children:[page])
        func navigate(_ address: String) {
            page.address = address
            window.address = browser == .safari ? address : nil
        }
        check(reader.scan([window]) == .none,"a Teams lobby cannot start capture")
        toolbar.children = [leave,mic]
        let observation = reader.scan([window])
        guard let joined = observation.single(for:choice) else { check(false,"joined Teams page"); continue }
        check(joined.unmuted && !joined.call.contains("private") && observation.single(for:browser) == nil,
              "Meet permission cannot authorize Teams or reuse its key")
        for address in [host + "/v2/?meetingjoin=true#" + meeting + "?p=changed",guest,url] {
            navigate(address)
            check(reader.scan([window]) == .joined(joined),"guest and v2 routes identify the same call without credentials")
        }
        for address in [host + thread + "?context=private",host + "/v2/?meetingjoin=true#" + thread,
                        "https://teams.cloud.microsoft" + meeting,"https://teams.live.com" + meeting] {
            navigate(address)
            let other = reader.scan([window]).single(for:choice)
            check(other?.unmuted == true && other?.call != joined.call,"distinct Teams rooms and hosts stay separate")
        }
        for address in ["http://teams.microsoft.com" + meeting,"https://teams.microsoft.com.fake" + meeting,
                        "https://user@teams.microsoft.com" + meeting,host + ":8443" + meeting,
                        host + "/v2/#/chat/123456789012",host + "/l/message/123456789012",host + "/meet/",
                        host + meeting + "/chat",host + "/light-meetings/launch?coords=invalid",
                        host + "/dl/launcher/launcher.html?url=" + meeting,"https://meet.google.com/abc-defg-hij"] {
            navigate(address)
            check(reader.scan([window]) == .none,"lookalikes, chat, redirects and Meet with Teams controls fail closed")
        }
        navigate(url)
        window.address = host + "/meet/234567890123"
        check(reader.scan([window]) == .none,"mismatched Teams document and page")
        navigate(url)
        mic.label = "Mute everyone"
        check(reader.scan([window]) == .none,"a participant control is not a mic")
        mic.label = "Mute (Guest)"
        check(reader.scan([window]) == .none,"parenthesized participant names are not shortcut hints")
        mic.label = "Unmute (⌘⇧M)"
        leave.label = "Hang up"
        let muted = MeetState(call:joined.call,unmuted:false)
        check(reader.scan([window]) == .joined(muted),"Unmute means the mic is off")
        let participant = CallFixture("AXButton","Mute")
        toolbar.children = [leave,participant,mic]
        check(reader.scan([window]) == .none,"ambiguous mic labels cannot authorize recording")
        mic.identifier = "microphone-button"
        check(reader.scan([window]) == .joined(muted),"identified local mic takes precedence over another Mute button")
        participant.identifier = "participant-mute"
        mic.identifier = nil
        check(reader.scan([window]) == .joined(muted),"ignore identified participant controls")
        toolbar.children = [leave]
        check(reader.scan([window]) == .none,"a detached mic cannot authorize a Teams call")
        toolbar.children = [leave,mic]
        toolbar.hidden = true
        check(reader.scan([window]) == .none,"a hidden Teams toolbar cannot authorize audio")
        toolbar.hidden = false
        leave.enabled = false
        check(reader.scan([window]) == .none,"disabled leave control")
        leave.enabled = true
        page.children = [CallFixture("AXWebArea",url:url,children:[toolbar])]
        check(reader.scan([window]) == .none,"embedded Teams controls cannot authorize a join")
        page.children = [toolbar]
        navigate(host + "/v2/")
        check(reader.scan([window]) == .none,"signed-in shell needs Teams control identifiers")
        mic.identifier = "microphone-button"
        check(reader.scan([window]) == .none,"both control identifiers are required")
        leave.identifier = "hangup-button"
        guard let full = reader.scan([window]).single(for:choice) else { check(false,"signed-in Teams call"); continue }
        check(!full.unmuted && full.call != joined.call,"signed-in call pinned to its live controls")
        window.address = "https://example.org/"
        window.children = [CallFixture("AXWebArea",url:window.address)]
        check(reader.scan([window],following:full.call) == .joined(full),"follow a verified signed-in Teams tab")
        let newLeave = CallFixture("AXButton","Leave")
        newLeave.identifier = leave.identifier
        toolbar.children = [newLeave,mic]
        check(reader.scan([window],following:full.call) == .none,"a different background hang-up control loses the signed-in call")
        window.children = [page]; window.address = page.address
        guard let rebuilt = reader.scan([window]).single else { check(false,"rebuilt toolbar"); continue }
        check(rebuilt.call != full.call,"a new call in the same Teams shell cannot inherit audio")
        var trigger = CallTrigger()
        trigger.ignore(CallKey(app:choice,pid:123,call:full.call))
        let key = CallKey(app:choice,pid:123,call:rebuilt.call)
        check(trigger.consider([key],ambiguous:false) == nil && trigger.consider([key],ambiguous:false) == nil,
              "a toolbar rebuild cannot undo Finish on the signed-in page")
        navigate(url)
        let meet = CallFixture("AXWindow",children:[CallFixture("AXWebArea",url:"https://meet.google.com/abc-defg-hij",
            children:[CallFixture("AXButton","Turn on microphone"),CallFixture("AXButton","Leave call")])])
        check(reader.scan([meet]).single(for:choice) == nil,"manual Teams selection rejects Meet")
        check(reader.scan([meet,window]) == .multiple,"mixed Teams and Meet calls share one browser audio stream")
        check(reader.scan([window]) == .joined(muted),"reverify the selected Teams tab")
        window.address = "https://example.org/"
        window.children = [CallFixture("AXWebArea",url:window.address)]
        mic.label = "Mute"
        check(reader.scan([window],following:joined.call) == .joined(joined),
              "\(browser.name) follows the verified Teams page and its current mute control")
        toolbar.children = [mic]
        check(reader.scan([window],following:joined.call) == .none,"leaving while in the background drops the call")
    }
}

@MainActor private func browserTabSwitchChecks(_ choice: CallApp) {
    step("\(choice.callName) tab switch, background mute state and exact room continuity")
    let url = choice.teamsWeb ? "https://teams.microsoft.com/meet/123456789012" : "https://meet.google.com/abc-defg-hij"
    let secondURL = choice.teamsWeb ? "https://teams.microsoft.com/meet/234567890123" : "https://meet.google.com/def-ghij-klm"
    let leave = CallFixture("AXButton",choice.teamsWeb ? "Leave" : "Leave call")
    let mic = CallFixture("AXButton",choice.teamsWeb ? "Mute mic" : "Turn off microphone")
    let page = CallFixture("AXWebArea",url:url,children:[mic,leave])
    let other = CallFixture("AXWebArea",url:"https://example.org/",children:[
        CallFixture("AXButton",mic.label),CallFixture("AXButton",leave.label)])
    let window = CallFixture("AXWindow",url:choice.application == .safari ? url : nil,children:[page])
    var reader = CallWindows<CallFixture>(choice.application)
    guard let open = reader.scan([window]).single(for:choice), open.unmuted else {
        check(false,"verify the foreground call before following a tab"); return
    }
    let path = open.call, muted = MeetState(call:open.call,unmuted:false)
    func follow() -> CallScan { reader.scan([window],following:path) }
    func select(_ tab: CallFixture) {
        window.children = [tab]
        window.address = choice.application == .safari ? tab.address : nil
    }
    select(other)
    check(reader.scan([window]) == .none && follow() == .none,"a background page alone cannot start a session")
    select(page)
    check(reader.scan([window]) == .joined(open),"foreground re-establishes the exact meeting page")
    select(other)
    check(follow() == .joined(open),"follow a background page while another site is selected")
    window.address = other.address
    let replacement = CallFixture("AXButton",choice.teamsWeb ? "Unmute mic" : "Turn on microphone")
    page.children = [leave,replacement]
    check(follow() == .joined(muted),"read the rebuilt mute control, ignoring buttons from the active site")
    page.children = [replacement]
    check(follow() == .none,"the old leave button no longer belongs to the page")
    page.children = [replacement,leave]
    check(follow() == .joined(muted),"a short toolbar rebuild can recover on the same page")
    replacement.enabled = false
    check(follow() == .none,"disabled background controls cannot authorize audio")
    replacement.enabled = true
    replacement.hidden = true
    check(follow() == .none,"hidden background controls cannot authorize audio")
    replacement.hidden = false
    page.hidden = true
    check(follow() == .none,"an explicitly hidden page with stale controls is insufficient")
    page.hidden = false
    page.children = [mic,leave]
    check(follow() == .joined(open),"recheck the restored page before testing navigation")
    page.address = secondURL
    check(follow() == .none,"navigation to a different background room invalidates the original call")
    page.address = url
    select(page)
    check(reader.scan([window]) == .joined(open),"reverify the original meeting in front")
    select(other)
    let second = CallFixture("AXWindow",url:secondURL,children:[CallFixture("AXWebArea",url:secondURL,
        children:[CallFixture("AXButton",mic.label),CallFixture("AXButton",leave.label)])])
    check(reader.scan([window,second],following:path) == .multiple,"a second call cannot take over")
    check(reader.scan([],following:path) == .none && follow() == .none,"closing the tracked window clears its anchor")

    select(page)
    let key = CallKey(app:choice,pid:101,call:path)
    var trigger = CallTrigger()
    let idleDelay = trigger.pollDelay
    check(trigger.consider([key],ambiguous:false) == nil && trigger.pollDelay < idleDelay &&
          trigger.consider([key],ambiguous:false) == key,"confirm a join promptly and still require two matching observations")
    let session = AudioSession(.meet,client:choice,detected:key)
    let now = Date()
    session.simulate(at:now,meeting:reader.scan([window]).single(for:choice))
    var clips = [SpeechClip]()
    session.simulatedDecoder = { clip,done in clips.append(clip); done(.success("Speech.")) }
    // Distinct samples per poll catch missing or duplicated speech in the middle.
    let blocks = (0..<44).map { [Float](repeating:Float($0 + 1)/100,count:4800) }
    for (i,samples) in blocks.enumerated() {
        if i == 1 { select(other) }
        if choice.teamsWeb && i == 20 { mic.label = "Unmute mic" }
        if choice.teamsWeb && i == 26 { mic.label = "Mute mic" }
        if i == 43 { select(page) }
        let time = now.addingTimeInterval(Double(i)*0.3)
        session.receive(AudioBlock(track:.microphone,time:time,samples:samples))
        session.receive(AudioBlock(track:choice.track,time:time,samples:samples))
        session.confirmMeet(follow().single(for:choice),at:now.addingTimeInterval(Double(i+1)*0.3))
    }
    session.finish()
    let expectedMic = blocks.indices.filter { !choice.teamsWeb || !(20...26).contains($0) }.flatMap { blocks[$0] }
    check(clips.filter { $0.track == choice.track }.flatMap(\.samples) == blocks.flatMap { $0 } &&
          clips.filter { $0.track == .microphone }.flatMap(\.samples) == expectedMic,
          "\(choice.callName) keeps 12.6 seconds of verified background speech and the return, excluding mic across mute")
}

@MainActor private func automaticCallChecks(_ root: URL) async throws {
    teamsWindowChecks()
    chromeTeamsMeetNowChecks()
    safariStartPageChecks()
    for choice in CallApp.automatic { browserTabSwitchChecks(choice) }
    step("Joined windows in Chrome and Safari, automatic calls, mute, interruptions and speaker groups")
    let path = "/abc-defg-hij", url = "https://meet.google.com" + path + "?authuser=1"
    let open = MeetState(call:path,unmuted:true), muted = MeetState(call:path,unmuted:false)
    for app in CallApp.primary {
        var reader = CallWindows<CallFixture>(app)
        let leave = CallFixture("AXButton","Leave call (⌘W)")
        let mic = CallFixture("AXButton","Turn off microphone (⌘ + D)")
        let page = CallFixture("AXWebArea",url:url,children:[mic,CallFixture("AXButton","Join now")])
        let doc = app == .safari ? url : nil
        let window = CallFixture("AXWindow",url:doc,children:[CallFixture("AXTabGroup",children:[page])])
        let other = CallFixture("AXWindow","Meet",url:"https://example.org",children:[page])
        check(reader.scan([other,window]) == .none,"a lobby or title does not start \(app.name)")
        page.children.append(leave)
        check(reader.scan([other,window]) == .joined(open),"see a joined \(app.name) call behind another window")
        mic.label = "Turn on microphone (⌘ + D)"
        check(reader.scan([window,other]) == .joined(muted),"refresh the \(app.name) mute action on the cached controls")
        page.hidden = true
        check(reader.scan([window]) == .none,"a cached hidden page cannot keep recording")
        page.hidden = false
        check(reader.scan([window]) == .joined(muted),"a visible selected page can recover")
        mic.enabled = false
        check(reader.scan([window]) == .none,"disabled mic is not a control")
        mic.enabled = true
        page.address = "https://meet.google.com.invalid" + path
        check(reader.scan([window]) == .none,"discard cached controls after navigation")
        page.address = url
        let nested = CallFixture("AXWebArea",url:url,children:[mic,leave])
        page.children = [nested,CallFixture("AXStaticText","Leave call")]
        check(reader.scan([window]) == .none,"ignore iframe controls and text")
        page.children = [mic,leave]
        let second = CallFixture("AXWindow",url:doc,children:[nested])
        check(reader.scan([window,second]) == .multiple,"simultaneous \(app.name) calls stop automatic selection")
        window.address = "https://meet.google.com/xyz-wxyz-xyz"
        check(reader.scan([window]) == .none,"window and document must agree")
    }
    for client in CallApp.allCases where !client.browser {
        var reader = CallWindows<CallFixture>(client)
        let window = CallFixture("AXWindow",children:[CallFixture("AXButton","Mute")])
        check(reader.scan([window]) == .none,"one native action alone cannot start \(client.name)")
        let end = client == .discord ? "Disconnect" : client == .slack ? "Leave huddle" : "End call"
        window.children.append(CallFixture("AXButton",end))
        check(reader.scan([window]).single?.unmuted == true,"pair of \(client.name) controls")
    }
    let generic = CallFixture("AXWindow",children:[CallFixture("AXButton","Mute"),CallFixture("AXButton","Leave")])
    var slack = CallWindows<CallFixture>(.slack)
    check(slack.scan([generic]) == .none,"ordinary Slack channel actions do not identify a huddle")
    let base = root.appendingPathComponent("automatic-calls")
    let r = Recorder(options:Options(),base:base,simulated:true)
    r.appear()
    r.policy = Options(["--prompts-only"]).policy
    r.policy.tools = []; r.policy.manualAudio = true
    check(r.policy.callApps.isEmpty && r.mayStart,"manual audio alone never opts into call detection")
    r.selectCallApp(.zoom,on:true); r.selectCallApp(.teams,on:true)
    check(r.policy.callApps.isEmpty,"native Teams and Zoom remain manual only")
    r.policy.automaticCalls = [.zoom,.teams,.brave,.chrome]
    check(r.policy.callApps == [.chrome],"legacy experimental choices cannot trigger audio")
    r.selectCallApp(.chrome,on:true); r.selectCallApp(.safari,on:true)
    check(r.missingAccess == [.accessibility,.screen] &&
          PermissionPlan().next(policy:r.policy,access:true,screens:false,setup:true) == .screen,
          "Meet alone schedules screen after device access even without Docs or app sources")
    check(!r.mayStart && r.accessChecklist == [.accessibility,.screen,.microphone],"automatic calls require ready inputs")
    let shared = try SetupFile.parse(SetupFile.data(name:"Call setup",policy:r.policy))
    check(shared.offered.manualAudio == true && shared.offered.callApps.isEmpty,"shared setup cannot enable automatic calls")
    r.simulateAccess(true,screen:true)
    r.simulateAudioAccess(SetupAccess(microphone:.available,whisper:true))
    try render(r,"calls-setup")
    r.confirmSetup()
    check(r.live && r.callStatus != nil && r.audio == nil,"watch only in a live opted-in project")
    let chrome = CallKey(app:.chrome,pid:101,call:path)
    let safari = CallKey(app:.safari,pid:102,call:path)
    let other = CallKey(app:.zoom,pid:103,call:"other")
    func poll(_ keys: [CallKey]) { r.detectCalls(keys); r.detectCalls(keys) }
    let teamsChrome = CallKey(app:.teamsChrome,pid:chrome.pid,call:"teams:123456789012")
    poll([other]); poll([teamsChrome]); poll([chrome,safari])
    r.detectCalls([chrome]); r.detectCalls([chrome],ambiguous:true); r.detectCalls([chrome])
    check(r.audio == nil,"ignore unselected apps, ambiguous observations and a single match")
    r.detectCalls([chrome])
    guard let call = r.audio else { check(false,"Chrome auto-started"); return }
    check(call.automatic && call.client == .chrome && call.callKey == chrome,"pin the app, process and call")
    poll([safari])
    check(r.audio === call,"a second client cannot take over")
    let now = Date()
    func at(_ offset: Double) -> Date { now.addingTimeInterval(offset) }
    let samples = [Float](repeating:0.1,count:8_000)
    func block(_ track: AudioOrigin.Track, _ offset: Double) -> AudioBlock {
        AudioBlock(track:track,time:at(offset),samples:samples)
    }
    call.simulate(at:now,meeting:muted)
    try render(r,"calls-live")
    call.simulatedDecoder = { clip,done in done(.success(clip.track == .application ? "Question." : "Answer.")) }
    call.receive(block(.microphone,0)); call.receive(block(.application,0)); call.receive(block(.safari,0))
    call.confirmMeet(open,at:at(0.5))
    call.receive(block(.microphone,0.5)); call.confirmMeet(nil,at:at(1))
    call.receive(block(.application,1)); call.receive(block(.microphone,1))
    check(r.audio === call && r.entries.count == 1 && r.entries.first?.audio?.application == .chrome,
          "a lost toolbar drops pending and new audio, preserves verified Chrome speech only")
    call.confirmMeet(open,at:at(1.6))
    call.receive(block(.microphone,1.6)); call.confirmMeet(open,at:at(2.1))
    r.finishAudio()
    check(r.audio == nil && r.entries.count == 2 && r.included.isEmpty &&
          r.entries.first?.audio?.track == .microphone && r.entries.first?.startedAt == at(1.6),
          "recovery begins with fresh mic boundaries, both tracks excluded")
    poll([]); poll([chrome])
    check(r.canRetryCall && r.audio == nil,"Finish is sticky across a temporary loss of controls")
    r.retryCalls(); poll([chrome])
    r.audio?.simulate(at:now,meeting:open)
    r.audio?.confirmMeet(nil,at:at(0.3)); r.audio?.confirmMeet(nil,at:at(4.5))
    check(r.audio == nil && !r.canRetryCall,"long loss ends cleanly and rearms")
    poll([safari])
    check(r.audio?.callKey == safari,"automatic Safari start after Chrome")
    r.audio?.simulate(at:now,meeting:open)
    r.audio?.confirmMeet(MeetState(call:"another",unmuted:true),at:at(0.3))
    check(r.audio == nil,"changing rooms stops the old session immediately")
    r.startAudio(.safari,consent:true,client:.chrome)
    poll([safari])
    check(r.audio?.mode == .safari && r.audio?.automatic == false,"manual playback has priority")
    r.finishAudio(); r.simulateAccess(true,screen:false); poll([safari])
    check(r.audio == nil,"missing access blocks new sessions")
    r.simulateAccess(true,screen:true); poll([chrome])
    let pending = r.audio
    var deliver: ((Result<String,AudioIssue>) -> Void)?
    pending?.simulatedDecoder = { _,done in deliver = done }
    pending?.simulate(at:now,meeting:open)
    pending?.receive(block(.application,0)); pending?.confirmMeet(open,at:at(0.5))
    pending?.confirmMeet(nil,at:at(0.9))
    r.pause(); poll([safari]); deliver?(.success("Delayed text."))
    check(deliver != nil && r.audio == nil && r.entries.count == 2 && r.callStatus == nil,"Pause cancels detection and pending results")
    let restored = Recorder(options:Options(),base:base,simulated:true)
    check(restored.policy.callApps == [.chrome,.safari] && !restored.live && restored.entries.count == 2,
          "local project preserves call choices and paused state")
    r.start(); poll([safari]); check(r.audio?.client == .safari,"resume re-arms detection")
    r.configure(); poll([chrome])
    check(r.audio == nil && r.callStatus == nil,"Configure stops all audio")
    r.selectCallApp(.chrome,on:false); r.selectCallApp(.safari,on:false); r.confirmSetup()
    poll([safari]); poll([chrome])
    check(r.live && r.audio == nil && r.callStatus == nil,"clearing automatic clients keeps manual-only setup")

    step("Independent Teams web choices, manual consent, call mute and local project restore")
    let teamsSafari = CallKey(app:.teamsSafari,pid:safari.pid,call:teamsChrome.call)
    let teamsMuted = MeetState(call:teamsChrome.call,unmuted:false)
    let teamsOpen = MeetState(call:teamsChrome.call,unmuted:true)
    for key in [teamsChrome,teamsSafari] {
        r.startAudio(.meet,consent:false,client:key.app)
        check(r.audio == nil,"manual Teams transcription needs consent")
        r.startAudio(.meet,consent:true,client:key.app)
        check(r.audio?.client == key.app && r.audio?.automatic == false && r.policy.callApps.isEmpty,
              "manual Teams in either browser leaves automatic choices unchanged")
        r.finishAudio()
    }
    r.configure()
    r.selectCallApp(.teamsChrome,on:true)
    check(r.policy.callApps == [.teamsChrome] && r.accessChecklist == [.accessibility,.screen,.microphone],
          "Teams alone requires call access without enabling Meet or another browser")
    let proposal = try SetupFile.parse(SetupFile.data(name:"Teams setup",policy:r.policy))
    check(proposal.offered.callApps.isEmpty,"Teams automatic choices stay out of shared setups")
    r.confirmSetup()
    poll([chrome]); poll([teamsSafari])
    check(r.audio == nil,"Teams in Chrome cannot start Meet in Chrome or Teams in Safari")
    r.configure()
    r.selectCallApp(.teamsSafari,on:true); r.selectCallApp(.chrome,on:true)
    r.confirmSetup()
    poll([teamsChrome,chrome])
    check(r.audio == nil,"two providers in one browser are ambiguous")
    for key in [teamsChrome,teamsSafari] {
        poll([key])
        guard let session = r.audio else { check(false,"Teams call should start"); continue }
        check(session.automatic && session.callKey == key && session.title.contains("Teams"),"pin selected Teams call")
        session.simulate(at:now,meeting:teamsMuted)
        session.simulatedDecoder = { _,done in done(.success("Teams speech.")) }
        let track: AudioOrigin.Track = key.app == .teamsSafari ? .safari : .application
        session.receive(block(.microphone,0)); session.receive(block(track,0))
        session.confirmMeet(teamsOpen,at:at(0.5))
        session.receive(block(.microphone,0.5)); session.confirmMeet(teamsOpen,at:at(1))
        r.finishAudio()
        let saved = r.entries.filter { $0.audio?.session == session.id }
        check(saved.count == 2 && saved.allSatisfy { $0.audio?.provider == .teams } &&
              saved.contains { $0.audio?.track == track && $0.startedAt == now } &&
              saved.contains { $0.audio?.track == .microphone && $0.startedAt == at(0.5) } && r.included.isEmpty,
              "Teams keeps browser audio through mute, drops muted mic and excludes both tracks")
        poll([key])
        check(r.audio == nil && r.canRetryCall,"Finish suppresses just this Teams web call")
    }
    poll([chrome])
    check(r.audio?.callKey == chrome,"finishing Teams in Chrome leaves Meet in Chrome enabled")
    r.pause()
    let reopened = Recorder(options:Options(),base:base,simulated:true)
    check(reopened.policy.callApps == [.teamsChrome,.teamsSafari,.chrome] &&
          reopened.entries.filter { $0.audio?.provider == .teams }.count == 4 && reopened.included.isEmpty,
          "Teams selections, provider and review exclusions survive reopening the project")
    var groups = SpeakerGroups()
    check(groups.assign([0,0]) == nil && groups.assign([.nan,0]) == nil,"ignore invalid voice samples")
    check(groups.assign([1,0]) == 1 && groups.assign([0,2]) == 2 && groups.assign([1,0.05]) == 1,"consistent anonymous labels")
    check(groups.assign([1,1]) == nil && groups.assign([1]) == nil,"ambiguous or malformed speakers stay unknown")
    var fresh = SpeakerGroups()
    check(fresh.assign([0,2]) == 1,"labels have no identity across sessions")
}

@MainActor private func localWhisperCheck(_ root: URL) async throws {
    let folder = URL(fileURLWithPath:FileManager.default.currentDirectoryPath).appendingPathComponent("build/audio-engine")
    guard FileManager.default.fileExists(atPath:folder.path) else {
        print("   Real Whisper check skipped (run ./setup-audio to enable).")
        return
    }
    step("Real Whisper and per-call speaker labeling for Meet and Teams in Chrome and Safari")
    let source = try AVAudioFile(forReading:folder.appendingPathComponent("jfk.wav"))
    check(source.processingFormat.sampleRate == 16000 && source.processingFormat.channelCount == 1,"speech test format")
    let buf = AVAudioPCMBuffer(pcmFormat:source.processingFormat,frameCapacity:AVAudioFrameCount(source.length))!
    try source.read(into:buf)
    let samples = Array(UnsafeBufferPointer(start:buf.floatChannelData![0],count:Int(buf.frameLength)))
    for client in CallApp.automatic {
        let r = Recorder(options:Options(),base:root.appendingPathComponent("speech-integration-" + client.rawValue),simulated:true)
        r.appear()
        r.policy = Options(["--prompts-only"]).policy
        r.policy.tools = []; r.policy.manualAudio = true
        r.selectCallApp(client,on:true)
        r.simulateAccess(true,screen:true)
        r.simulateAudioAccess(SetupAccess(microphone:.available,whisper:true))
        r.confirmSetup()
        let time = Date()
        let teams = client == .teamsChrome || client == .teamsSafari
        let key = CallKey(app:client,pid:101,call:teams ? "teams:123456789012" : "/abc-defg-hij")
        let joined = MeetState(call:key.call,unmuted:true)
        r.detectCalls([key]); r.detectCalls([key])
        guard let call = r.audio else { check(false,"verified call should start"); continue }
        call.armMeeting(joined,at:time)
        call.useTestEngine(folder)
        for offset in stride(from:0,to:samples.count,by:4800) {
            let t = time.addingTimeInterval(Double(offset)/16000)
            let part = Array(samples[offset..<min(offset+4800,samples.count)])
            // Switch tracks at the pause. Attenuate the microphone by 40 dB.
            call.receive(AudioBlock(track:offset < 48000 ? client.track : .microphone,time:t,
                                   samples:offset < 48000 ? part : part.map { $0 * 0.01 }))
            let end = time.addingTimeInterval(Double(offset+4800)/16000)
            // Start the real speech sample while the call is still connecting.
            if offset == 9600 {
                check(call.confirmOpening(joined,at:end),"verify the same room after the first 900 ms of speech")
            } else if offset > 9600 { call.confirmMeet(joined,at:end) }
        }
        r.finishAudio()
        let deadline = Date().addingTimeInterval(25)
        while r.audio != nil && Date() < deadline { try await Task.sleep(for:.milliseconds(40)) }
        check(r.audio == nil && r.entries.count >= 2 && r.included.isEmpty,"real recognizer drains, default exclusion applies")
        let playback = r.entries.reversed().filter { $0.audio?.track == client.track }.map(\.text).joined(separator:" ").lowercased()
        let mic = r.entries.reversed().filter { $0.audio?.track == .microphone }.map(\.text).joined(separator:" ").lowercased()
        check(playback.hasPrefix("and so") && playback.contains("fellow americans") && mic.contains("your country") &&
              !mic.contains("fellow americans") && !playback.contains("your country"),"recover distinct phrases in the correct tracks")
        check(r.entries.allSatisfy { $0.audio?.engine == .whisper && $0.audio?.session == call.id },"Whisper and session metadata survive")
        print("   Real speech · \(client.callName) \(playback.debugDescription) · Mic \(mic.debugDescription) · \(String(format:"%.2f",Date().timeIntervalSince(time)))s")
        let hasSpeakers = FileManager.default.fileExists(atPath:folder.deletingLastPathComponent().appendingPathComponent("wespeaker.mlmodelc").path)
        if hasSpeakers {
            check(r.entries.contains { $0.audio?.track == client.track && $0.audio?.speaker == 1 } &&
                  r.entries.allSatisfy { $0.audio?.track != .microphone || $0.audio?.speaker == nil },
                  "anonymous remote speaker estimate and distinct local mic")
        }
        r.reviewing = true
        try render(r,"audio-review-" + client.rawValue)
        r.select([])
        let output = root.appendingPathComponent("speech-export-" + client.rawValue + ".jsonl")
        check(r.finishExport(to:output),"real speech in project export")
        let raw = try Data(contentsOf:output)
        let exported = String(decoding:raw,as:UTF8.self)
        check(!exported.contains("abc-defg-hij") && !exported.contains("123456789012") && !exported.contains("embedding") &&
              (!hasSpeakers || exported.contains("\"speaker\":1")),"no room identifiers or voice profiles in the export")
        struct Row: Decodable { let source: String; let audio: AudioOrigin }
        let results = try raw.split(separator:10).map { try JSONDecoder().decode(Row.self,from:$0) }
        check(results.count == r.entries.count && Set(results.map { $0.audio.track }) == [client.track,.microphone] &&
              results.allSatisfy { $0.audio.engine == .whisper && $0.audio.provider == (teams ? .teams : nil) },
              "both tracks export with the right provider and engine")
        check(results.allSatisfy { row in
            let app: CallApp? = row.audio.track == .safari ? nil : client.application
            guard row.audio.application == app else { return false }
            return row.audio.track != .microphone ||
                (row.audio.speaker == nil && row.source == (teams ? "Teams · Microphone" : "Microphone"))
        },"physical browser on call mic and Chrome playback, unchanged mic source and Safari playback")
    }
}

@MainActor private func earlierChatHistory(_ root: URL) throws {
    step("Opt-in ChatGPT context in an anchored desktop panel, local archive, review and export")
    let base = root.appendingPathComponent("earlier")
    let r = Recorder(options:Options(["--show"]),base:base,simulated:true)
    r.appear(); r.simulateAccess(true,screen:false)
    r.policy.apps = [Policy.codexID:Policy.chatName]; r.policy.tools = []
    r.policy.docs = false; r.policy.slackWeb = false; r.policy.replyScope = .withChatGPT
    check(!r.policy.readEarlierChatGPT,"a live reply opt-in never backfills a chat by itself")
    r.policy.earlierChatGPT = true
    try render(r,"history-setup")
    r.confirmSetup()
    let frame = CGRect(x:0,y:0,width:900,height:700)
    let page = ReplyFixture("AXWebArea",frame)
    let window = AXUIElementCreateApplication(9627)
    let editor = ReplyFixture("AXTextArea",CGRect(x:270,y:600,width:540,height:40))
    let key = FieldID(pid:9530,field:editor.identity,context:Policy.codexID,
        composer:ComposerLocation(window:window,role:"AXTextArea",identifier:"editor",bounds:editor.chatBounds))
    let panel = ReplyFixture("AXGroup",CGRect(x:250,y:60,width:600,height:520))
    func heading(_ t: String) -> ReplyFixture { ReplyFixture("AXHeading",nil,t) }
    func label(_ t: String) -> ReplyFixture { ReplyFixture("AXStaticText",nil,t) }
    func button(_ name: String) -> ReplyFixture {
        let n = ReplyFixture("AXButton"); n.label = name; return n
    }
    let question = "How does this violet kite respond to a crosswind?"
    let answer = "It turns toward the wind."
    let sent = label(question)
    let before = "What color is the kite?", previous = "It is violet."
    let untrusted = label("Private sidebar")
    let sidebar = ReplyFixture("AXGroup")
    sidebar.traits?.subrole = "AXLandmarkNavigation"; sidebar.childrenInChat = [untrusted]
    panel.childrenInChat = [sidebar,heading("You said:"),label(before),button("Copy message"),
        heading("ChatGPT said:"),label(previous),button("Copy response"),
        heading("You said:"),sent,button("Copy message"),heading("ChatGPT said:"),label(answer),button("Copy response")]
    page.childrenInChat = [panel,editor]
    let link = WorkTranscript(page:page.identity,region:panel.identity,bubble:sent.identity,column:frame,semanticList:false)
    let slice = DDVisibleSlice(node:panel,clip:frame,mounted:true)
    let history = ChatScan.earlier(slice,anchor:link,prompt:question,deadline:Date().addingTimeInterval(3))
    check(history == [ChatHistoryTurn(prompt:before,answer:previous)] && untrusted.reads == 0,
          "desktop history begins at the same verified prompt, excludes the live reply and ignores navigation")
    check(ChatScan.earlier(slice,anchor:link,prompt:before,deadline:Date().addingTimeInterval(3)).isEmpty,
          "a changed prompt blocks all historical text")
    for value in ["",question,""] { r.observe(.field(key,Policy.chatName,snap(value),true)) }
    let id = r.entries.first!.id
    let now = Date()
    for t in [0.5,1.0,3.0] {
        var sample = DesktopReplySample(t<1 ? .streaming : .checking,user:sent.identity,answer:t<1 ? nil : answer,route:"local")
        sample.wholeUserBubble = true; sample.stopControl = t<1; sample.transcript = link
        r.acceptPendingReply(sample,key:key,expected:id,now:now.addingTimeInterval(t))
    }
    let pairs = RecordedChat.pairs(r.entries,excluding:r.excluded)
    guard let pair = pairs.first else { check(false,"fixture should produce a live anchor"); return }
    let only = RecordedChat(prompt:pair.prompt,answer:nil)
    let original = panel.childrenInChat
    let visit = WorkConversation.opened(editor,window:window,frame:frame,pairs:pairs,previous:nil)
    check(visit.outcome == .matched && visit.batch?.turns == history && visit.completed == 2 && untrusted.reads == 0,
          "opening a recorded chat without sending another prompt discovers its history")
    let idle = WorkConversation.opened(editor,window:window,frame:frame,pairs:pairs,previous:visit.mark)
    check(idle.outcome == .unchanged,"an unchanged pane skips the second history read")
    page.pageURL = URL(string:"app://-/index.html#/c/elsewhere")
    panel.childrenInChat = [heading("You said:"),label("A different question"),button("Copy message"),
        heading("ChatGPT said:"),label("Unrelated"),button("Copy response")]
    let other = WorkConversation.opened(editor,window:window,frame:frame,pairs:pairs,previous:visit.mark)
    check(other.outcome == .unmatched && other.batch == nil,"switching chats in the same window cannot borrow the last anchor")
    page.pageURL = nil
    let later = "Does the kite rise?", last = "Yes, it rises."
    panel.childrenInChat = [sidebar,heading("You said:"),label(before),button("Copy message"),
        heading("ChatGPT said:"),label("I will check."),label("Read files"),
        heading("ChatGPT said:"),label(previous),heading("You said:"),sent,button("Copy message"),
        heading("ChatGPT said:"),label(answer),heading("You said:"),label(later),button("Copy message"),
        heading("ChatGPT said:"),label(last),button("Copy response")]
    let loaded = WorkConversation.opened(editor,window:window,frame:frame,pairs:pairs,previous:other.mark)
    if let context = loaded.batch {
        let result = ChatHistoryPlan(context,project:r.project!,entries:r.entries,excluding:[],now:now)
        let updated = Dictionary(uniqueKeysWithValues:result.revised.map{ ($0.id,$0) })
        let newest = r.entries.map{ updated[$0.id] ?? $0 } + result.added
        let ordered = WritingRecord.group(newest).reversed().map(\.preview)
        check(ordered == [before,previous,question,answer,later,last] && result.added.allSatisfy(\.valid),
              "older answers without hover controls and later completed turns surround the matched pair in order")
        check(result.added.first{$0.text == previous}?.progressMessages == ["I will check."],
              "a completed historical answer keeps the updates above its activity label")
        check(ChatHistoryPlan(context,project:r.project!,entries:newest,excluding:[],now:now).added.isEmpty,
              "reopening a second time cannot duplicate context on either side of a recorded exchange")
    } else { check(false,"a following user can delimit an older completed exchange") }
    let streaming = ChatScan.history([slice],page:page.identity,stop:true,deadline:Date().addingTimeInterval(3))
    check(streaming.rows.map(\.prompt) == [before,question],"the newest streaming answer never enters history")
    if let reopened = ChatHistoryBatch.opened(streaming.rows,pairs:[only]) {
        let recovered = ChatHistoryPlan(reopened,project:r.project!,entries:[pair.prompt],excluding:[],now:now)
        check(recovered.added.contains{$0.replyTo == id && $0.text == answer},
              "a unique distinctive submitted prompt recovers its missing reply on reopening")
    } else { check(false,"a unique distinctive prompt can anchor an open chat") }
    let short = Entry(id:UUID(),source:Policy.chatName,method:.field,startedAt:now,updatedAt:now,fragments:["test!"],edit:pair.prompt.edit)
    check(ChatHistoryBatch.opened([ChatHistoryTurn(prompt:"test!",answer:"OK")],pairs:[RecordedChat(prompt:short,answer:nil)]) == nil &&
          ChatHistoryBatch.opened(streaming.rows+streaming.rows,pairs:pairs) == nil,
          "short unanswered prompts and repeated exchanges cannot identify a conversation")
    let generic = ChatHistoryBatch(anchor:pair,turns:[ChatHistoryTurn(prompt:"test!",answer:"OK")],via:.desktop)
    let detached = ChatHistoryPlan(generic,project:r.project!,entries:r.entries+[short],excluding:[],now:now)
    check(detached.added.map(\.text) == ["test!","OK"] && detached.added.last?.replyTo == detached.added.first?.id &&
          detached.added.first?.id != short.id &&
          ChatHistoryPlan(generic,project:r.project!,entries:r.entries+[short],excluding:[short.id],now:now).added.isEmpty,
          "a separate confirmed anchor preserves a short turn without falsely linking it to an unrelated or excluded draft")
    panel.childrenInChat = original
    let older = ChatHistoryTurn(prompt:question,answer:answer,askedAt:pair.prompt.updatedAt)
    let overlap = ChatHistoryTurn(prompt:"Which wind makes a paper kite fly over the hill?",answer:"A steady southerly breeze.")
    let firstTurn = ChatHistoryTurn(prompt:"Where do we meet?",answer:"Near the old oak tree.")
    func elements(_ t:ChatHistoryTurn) -> [ReplyFixture] {
        var items = [heading("You said:"),label(t.prompt),button("Copy message")]
        if let body = t.answer { items += [heading("ChatGPT said:"),label(body),button("Copy response")] }
        return items
    }
    let rows = ReplyFixture("AXList",panel.chatBounds)
    let shown = elements(overlap)+elements(older)
    rows.childrenInChat = shown
    rows.historyItems = elements(firstTurn)+shown
    panel.childrenInChat = [sidebar,rows]
    let allRows = WorkConversation.opened(editor,window:window,frame:frame,pairs:pairs,previous:nil)
    check(allRows.batch?.turns == [firstTurn,overlap] && allRows.completed == 3,
          "history can recover additional offscreen list rows without doubling the visible subset")
    rows.historyItems = nil
    let bottom = WorkConversation.opened(editor,window:window,frame:frame,pairs:pairs,previous:nil)
    rows.childrenInChat = elements(firstTurn)+elements(overlap)
    let top = WorkConversation.opened(editor,window:window,frame:frame,pairs:pairs,previous:bottom.mark)
    check(top.extended && top.batch?.turns == [firstTurn,overlap] && top.linked == 3,
          "an overlapping page can reveal older turns after the recorded pair leaves the mounted list")
    let back = WorkConversation.opened(editor,window:window,frame:frame,pairs:pairs,previous:top.mark)
    check(back.outcome == .unchanged && back.mark?.context?.turns.count == 2,
          "the unchanged page retains the in-memory chain without re-reading text")
    page.pageURL = URL(string:"app://-/index.html#/c/elsewhere")
    let wrong = WorkConversation.opened(editor,window:window,frame:frame,pairs:pairs,previous:bottom.mark)
    check(wrong.batch == nil && !wrong.extended,"another route cannot inherit continuity even via a common exchange")
    page.pageURL = nil
    check(bottom.batch?.extending([firstTurn,overlap,overlap],pairs:pairs) == nil &&
          bottom.batch?.extending([firstTurn,overlap],pairs:[]) == nil,
          "ambiguous page alignment and an excluded anchor both terminate the chain")
    let busy = button("Stop working")
    page.childrenInChat = [panel,editor,busy]
    rows.childrenInChat = elements(firstTurn)+elements(older)+elements(overlap)
    let during = WorkConversation.opened(editor,window:window,frame:frame,pairs:pairs,previous:nil)
    check(during.generating && during.batch?.turns == [firstTurn] && during.batch?.following.isEmpty == true,
          "an active agent hides only the newest turn from a history scan")
    page.childrenInChat = [panel,editor]
    let separateControls = [heading("You said:"),label(before),button("Copy message"),
        heading("ChatGPT said:"),label("Checking the color."),button("Copy message"),
        heading("ChatGPT said:"),label(previous),button("Copy message")]
    rows.childrenInChat = separateControls + elements(ChatHistoryTurn(prompt:"One more detail",answer:nil)) + elements(older)
    let bounded = WorkConversation.opened(editor,window:window,frame:frame,pairs:pairs,previous:nil)
    check(bounded.batch?.turns == [ChatHistoryTurn(prompt:before,answer:previous,updates:["Checking the color."]),
                                    ChatHistoryTurn(prompt:"One more detail",answer:nil)],
          "separate actions on older public updates and a prompt without a final remain distinct")
    panel.childrenInChat = original
    let full = ChatHistoryBatch(anchor:only,turns:history,via:.export,matched:older)
    let plan = ChatHistoryPlan(full,project:r.project!,entries:[pair.prompt],excluding:[],now:now)
    let ordered = WritingRecord.group(plan.revised+plan.added).reversed().map(\.preview)
    check(ordered == [before,previous,question,answer] && plan.added.contains{$0.replyTo == id && $0.text == answer},
          "an archive with a unique timed prompt recovers its missing reply in chronological order")
    let unchecked = Set(plan.added.map(\.id))
    let reloaded = plan.revised + plan.added
    let reopenedPairs = RecordedChat.pairs(reloaded,excluding:unchecked,allowMissing:true)
    if let reopen = ChatHistoryBatch.opened([firstTurn]+history+[older],pairs:reopenedPairs) {
        let more = ChatHistoryPlan(reopen,project:r.project!,entries:reloaded,excluding:unchecked,now:now)
        check(more.added.count == 2 && more.added.first?.text == firstTurn.prompt && !more.added.contains{$0.replyTo == id},
              "a selected prompt still loads earlier pages after its recovered reply was excluded by default")
    } else { check(false,"recovered text need not be included for the next scan") }
    let longChat = (0..<100).map { index in
        ChatHistoryTurn(prompt:"Question about the winds on day \(index)",answer:"The kite flew for \(index) minutes.")
    }
    var pageBatch = ChatHistoryBatch.opened(Array(longChat.suffix(6))+[older],pairs:pairs)
    for start in stride(from:90,through:0,by:-5) {
        pageBatch = pageBatch?.extending(Array(longChat[start..<(start+6)]),pairs:pairs)
    }
    check(pageBatch?.turns == longChat,"one hundred earlier exchanges reconstruct in order from overlapping six-turn pages")
    if let pageBatch {
        let longPlan = ChatHistoryPlan(pageBatch,project:r.project!,entries:r.entries,excluding:[],now:now)
        let changes = Dictionary(uniqueKeysWithValues:longPlan.revised.map{ ($0.id,$0) })
        let stored = r.entries.map{ changes[$0.id] ?? $0 }+longPlan.added
        let projection = WritingRecord.transcripts(WritingRecord.group(stored))
        check(projection.count == 1 && projection.first?.replyCount == 101 &&
              projection.first?.turns.map{$0.records[0].preview} == longChat.map(\.prompt)+[question] &&
              ChatHistoryPlan(pageBatch,project:r.project!,entries:stored,excluding:Set(longPlan.added.map(\.id)),now:now).added.isEmpty,
              "all historical pairs appear once after storage and another visit")
    }
    var off = full
    off.matched?.askedAt = pair.prompt.updatedAt.addingTimeInterval(180)
    check(ChatHistoryPlan(off,project:r.project!,entries:[pair.prompt],excluding:[],now:now).added.isEmpty,
          "a prompt without a saved reply cannot match another time or conversation")
    check(RecordedChat.pairs(r.entries,excluding:[pair.answer!.id],allowMissing:true).isEmpty,
          "an excluded reply does not turn a pair into an eligible unmatched prompt")
    let batch = ChatHistoryBatch(anchor:pair,turns:history,via:.desktop)
    r.setIncluded(id,false)
    check(r.acceptHistory(batch) == 0,"an excluded anchor blocks the whole read")
    r.setIncluded(id,true)
    check(r.acceptHistory(batch) == 2 && r.acceptHistory(batch) == 0,"older pair added exactly once")
    check(r.exportRecords.count == 2 && r.reviewRecords.count == 4,"history is reviewable but begins excluded")
    r.reviewing = true
    try render(r,"history-review")
    let chats = r.transcripts
    check(chats.count == 1 && chats[0].replyCount == 2 &&
          chats[0].turns.flatMap(\.records).map(\.preview) == [before,previous,question,answer],
          "the transcript automatically shows previously stored and unchecked historical pairs in chronological order")
    r.reviewingTranscripts = true
    try render(r,"agent-transcript")
    if let chat = r.entries.first(where:{$0.id == id})?.conversationId {
        r.requestOlderPages(chat)
        check(r.pagingChat == chat,"paging is explicitly initiated for the chosen conversation")
        r.cancelOlderPages()
        check(r.pagingChat == nil,"a pending page scan cancels without scrolling")
    }
    r.reviewingTranscripts = false

    typealias Object = [String:Any]
    func node(_ parent: String?, _ role: String, _ text: String, hidden: Bool = false) -> Object {
        ["parent":parent as Any? ?? NSNull(),"message":["author":["role":role],
         "content":["content_type":"text","parts":[text]],"metadata":["is_visually_hidden_from_conversation":hidden]] as Object]
    }
    func message(_ parent:String,_ channel:String,_ recipient:String,_ text:String) -> Object {
        var item = node(parent,"assistant",text)
        var body = item["message"] as! Object
        body["channel"] = channel
        body["recipient"] = recipient
        item["message"] = body
        return item
    }
    let mixed: Object = ["u":node(nil,"user",before),
        "a":message("u","commentary","all","Let me check."),
        "b":message("a","commentary","tool","Not public"),
        "c":message("b","analysis","all","Not public either"),
        "d":message("c","commentary","all","I found it."),
        "e":message("d","final","all",previous)]
    let visible = ChatGPTArchive.turns(["current_node":"e","mapping":mixed])
    check(visible == [ChatHistoryTurn(prompt:before,answer:previous,updates:["Let me check.","I found it."])],
          "an export preserves only public assistant updates in order before the final answer")
    let oldest = "Where is the {\"test\"} kite? 🪁"
    let mapping: Object = ["u":node(nil,"user",oldest),"s":node("u","system","Not a message"),
        "hidden":node("s","assistant","Not visible",hidden:true),"tool":node("hidden","tool","Tool output"),
        "a":node("tool","assistant","On the beach."),"edit":node("u","assistant","Abandoned branch"),
        "b":node("a","user",before),"c":node("b","assistant",previous),
        "d":node("c","user",question),"e":node("d","assistant",answer),
        "f":node("e","user","Future message")]
    let example: Object = ["current_node":"f","mapping":mapping]
    var extended = mapping
    extended["g"] = node("f","assistant","Follow-up answer")
    let extendedFile = root.appendingPathComponent("conversations-002.json")
    try JSONSerialization.data(withJSONObject:[["current_node":"g","mapping":extended] as Object]).write(to:extendedFile)
    let after = try ChatGPTArchive.read([extendedFile],pairs:pairs)
    if let file = after.first {
        let capture = ChatHistoryPlan(file,project:r.project!,entries:r.entries,excluding:r.excluded,now:now)
        check(file.following == [ChatHistoryTurn(prompt:"Future message",answer:"Follow-up answer")] &&
              capture.added.filter{ ($0.history?.offset ?? -1) > 1 }.map(\.text) == ["Future message","Follow-up answer"] &&
              capture.added.allSatisfy(\.valid),"an export also restores completed turns following the last project match")
    } else { check(false,"the active export branch includes later answers") }
    let unrelated: Object = ["current_node":"2","mapping":["1":node(nil,"user",question),"2":node("1","assistant","Different answer")]]
    let shard = root.appendingPathComponent("conversations-001.json")
    try JSONSerialization.data(withJSONObject:[unrelated,example]).write(to:shard)
    let zip = root.appendingPathComponent("sample.zip")
    let task = Process()
    task.executableURL = URL(fileURLWithPath:"/usr/bin/zip")
    task.arguments = ["-jq",zip.path,shard.path]; try task.run(); task.waitUntilExit()
    let files = try ChatGPTArchive.read([zip],pairs:pairs)
    check(files.count == 1 && files[0].turns.map(\.prompt) == [oldest,before] &&
          files[0].turns.compactMap(\.answer) == ["On the beach.",previous],
          "ZIP keeps only the matched active path before the exchange, without tools or branches")
    try check(ChatGPTArchive.read([shard,shard],pairs:pairs).isEmpty,"an ambiguous archive match fails closed")
    if let file = files.first {
        check(r.acceptHistory(file) == 2 && r.acceptHistory(file) == 0,"the archive fills only the desktop gap")
        r.select([])
        let expected = [oldest,"On the beach.",before,previous,question,answer]
        check(r.exportRecords.reversed().map(\.preview) == expected,"JSONL places earlier context before the recorded turn")
        let rows = try r.exportRecords.reversed().map { try JSONSerialization.jsonObject(with:JSONEncoder().encode($0)) as! Object }
        check(Set(rows.compactMap{$0["conversationId"] as? String}).count == 1 && rows.count == 6 &&
              rows.filter{$0["history"] != nil}.count == 4 && rows.compactMap{$0["replyTo"] as? String}.count == 3,
              "earlier messages have provenance and retain the live pair's local conversation ID")
        r.setIncluded(id,false)
        check(r.exportRecords.isEmpty && r.included.isEmpty,"hiding the recorded exchange also hides its previous messages")
        r.setIncluded(id,true)
        let earlierID = r.entries.first{$0.text == oldest}!.id
        r.remove(earlierID)
        check(r.acceptHistory(file) == 0 && r.entries.count == 4,"a removed history pair stays deleted on another import")
    }
    r.pause()
    check(r.acceptHistory(batch) == 0,"pause rejects pending context reads")
    let restored = Recorder(options:Options(["--show"]),base:base,simulated:true)
    restored.appear()
    check(restored.reviewGroups.count == 2 && restored.entries.count == 4,"context survives a restart")
    restored.remove(id)
    check(restored.entries.isEmpty,"removing the recorded prompt removes its attached context as well")
}

@MainActor private func sharedSessions(_ root: URL) throws {
    step("Scoped collaborative messages, visible Docs changes, separate review and export")
    var p = Policy()
    p.apps = [Policy.signalID:"Signal", Policy.slackID:"Slack"]
    p.tools = []; p.slackWeb = false; p.manualAudio = true
    check(!SharedSource.slack.allows("com.apple.Safari",policy:p), "desktop Slack selection cannot enable the web reader")
    check(SharedSource.signal.allows(Policy.signalID,policy:p) &&
          !SharedSource.signal.allows(Policy.signalID + "-beta",policy:p), "pin exact Signal client")
    check(SharedReader.titleMatches("\u{2068}Research\u{2069}",expected:"Research") &&
          !SharedReader.titleMatches("Other Research",expected:"Research"), "one-shot check pins the exact title")
    let tab = DocumentTarget(pid:101,windowID:23,frame:.zero,area:.zero,context:"docs.google.com/document/d/Q2/edit?tab=t.alpha")
    check(SharedReader.docMatches(tab,link:"https://docs.google.com/document/d/Q2/edit?tab=t.alpha#heading=h.1") &&
          !SharedReader.docMatches(tab,link:"https://docs.google.com/document/d/Q2/edit?tab=t.other") &&
          !SharedReader.docMatches(tab,link:"https://docs.google.com/document/d/other/edit?tab=t.alpha"),
          "one-shot check verifies document and tab before reading pixels")
    check(SharedReader.docMatches(tab,link:"https://docs.google.com/document/u/1/d/Q2/edit?tab=t.alpha#heading=h.2") &&
          !SharedReader.docMatches(tab,link:"https://docs.google.com/document/d/Q2/edit?tab=t.alpha&tab=t.other") &&
          !SharedReader.docMatches(tab,link:"https://docs.google.com/document/d/Q2/edit?tab") &&
          !SharedReader.docMatches(tab,link:"https://docs.google.com/document/foo/d/Q2/edit?tab=t.alpha"),
          "account-specific links still pin one unambiguous editor")
    let base = root.appendingPathComponent("shared")
    let r = Recorder(options:Options(["--show"]),base:base,simulated:true)
    r.appear(); r.simulateAccess(true,screen:true); r.policy = p
    check(r.sharedChoices.isEmpty, "no shared reader before a project starts")
    r.confirmSetup()
    check(r.shared == nil && Set(r.sharedChoices) == Set(SharedSource.allCases),"source selection never starts shared capture")
    try render(r,"shared")
    r.prepareShared(.signal,includeVisible:true,consent:false)
    check(r.shared == nil && !r.addSharedExcerpt("sample",from:.slack,consent:false), "confirmation required for both paths")
    r.prepareShared(.signal,includeVisible:false,consent:true)
    guard let s = r.shared else { check(false,"Signal ready"); return }
    let chat = SharedTarget(pid:13,window:9,route:"temporary-route",header:"temporary-header")
    func rows(_ last: Int, _ target: SharedTarget, scroll: Bool = false) -> SharedSnapshot {
        SharedSnapshot(target:target,messages:(max(1,last-2)...last).map {
            SharedRow(key:"private-key-\($0)",text:$0 == 1 ? "old message" : "hello world")
        },scrolling:scroll)
    }
    r.receiveShared(rows(1,chat),for:s)
    check(r.entries.isEmpty,"exclude already visible messages by default")
    r.receiveShared(rows(2,chat),for:s)
    r.receiveShared(rows(2,chat),for:s)
    r.receiveShared(rows(3,chat),for:s)
    check(r.entries.count == 2 && r.entries.allSatisfy { $0.text == "hello world" } && r.exportRecords.isEmpty,
          "identical messages from separate rows survive, repeats do not")
    r.receiveShared(rows(4,chat,scroll:true),for:s)
    r.receiveShared(rows(4,chat),for:s)
    r.receiveShared(rows(19,chat),for:s)
    check(r.entries.count == 2, "scroll and disconnected windows do not import history")
    let other = SharedTarget(pid:13,window:9,route:"temporary-route",header:"another chat")
    r.receiveShared(rows(20,other),for:s)
    check(r.shared == nil && r.entries.count == 2,"stop before saving anything from another conversation")
    r.prepareShared(.slack,includeVisible:true,consent:true)
    guard let slack = r.shared else { check(false,"Slack ready"); return }
    r.receiveShared(rows(2,chat),for:slack)
    check(r.entries.count == 4 && r.entries.first?.source == "Slack" && r.exportRecords.isEmpty,
          "include visible is session-specific and still excluded")
    r.pause()
    r.receiveShared(rows(3,chat),for:slack)
    check(r.shared == nil && r.entries.count == 4,"late result after pause ignored")
    r.start()
    check(r.shared == nil && r.exportRecords.isEmpty,"resume does not reactivate shared sessions")
    r.prepareShared(.docs,includeVisible:false,consent:true)
    r.observe(.document(target))
    guard let docs = r.shared else { check(false,"Docs ready"); return }
    r.pinSharedDoc(target,for:docs)
    let a = Page(lines:[Line(text:"Initial content",x:0.12,y:0.18)])
    let b = Page(lines:[Line(text:"Initial content + collaboration",x:0.12,y:0.18)])
    let time = Date()
    for (i,page) in [a,a,b,b,b].enumerated() {
        r.accept(page,at:time.addingTimeInterval(Double(i)),activity:90,scroll:90)
    }
    check(r.entries.count == 5 && r.entries.contains { $0.shared?.via == .ocr && $0.text.contains("collaboration") && !$0.text.contains("Initial") },
          "accept a stable addition without local typing, never copy the baseline")
    r.changeFocus()
    check(r.shared == nil && r.exportRecords.isEmpty,"changing documents ends collaboration and keeps OCR excluded")
    check(r.addSharedExcerpt("Local excerpt\nLine two",from:.call,consent:true), "keep multiline call excerpt")
    check(!r.addSharedExcerpt("123456",from:.call,consent:true),"normal sensitive text filter applies")
    check(SharedReader.messageText(["\u{2068}Sender\u{2069}","Body","9:45 PM"],signal:true) == "Body",
          "Signal row omits the sender and displayed time")
    r.selectWriting()
    check(r.exportRecords.isEmpty,"bulk selection cannot silently include shared text")
    let reloaded = Recorder(options:Options(["--show"]),base:base,simulated:true)
    check(reloaded.entries.count == 6 && reloaded.exportRecords.isEmpty && reloaded.shared == nil, "review decisions persist without rearming")
    guard let e = r.entries.last else { return }
    r.setIncluded(e.id,true)
    let out = root.appendingPathComponent("shared-export.jsonl")
    check(r.finishExport(to:out),"export only the checked shared record")
    let json = try String(contentsOf:out,encoding:.utf8)
    let row = try JSONSerialization.jsonObject(with:Data(json.utf8)) as? [String:Any]
    check(row?["kind"] as? String == "collaborative_text" && row?["role"] == nil &&
          row?["submissionConfirmed"] as? Bool == false && !json.contains("temporary-") &&
          !json.contains("private-key-") && !json.contains("Local excerpt"), "no author claim, private route or unreviewed content")
}

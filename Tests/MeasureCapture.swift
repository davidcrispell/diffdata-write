import AppKit

// Run only on the public test phrase or generated examples. The project, the CLI
// histories, and the export destination all live under a new temporary directory.
private let phrase = FixtureValue.phrase
private struct Trace: Decodable {
    let source: TestSource
    let input: String
    let ageMS: Int
    // Microseconds since baseline, exact prefix length, suffix index, caret.
    let reads: [[Int]]
}

private struct Output: Decodable {
    let id: UUID
    let role: String?
    let replyTo: UUID?
    let source: String
    let fragments: [String]
}

private struct Score {
    let matches: Int, expected: Int, extra: Int, records: Int, pieces: Int
    init(_ target: String, _ rows: [[String]]) {
        let text = rows.flatMap { $0 }.joined()
        let goal = Array(target)
        // Longest common subsequence counts each observed character at most once.
        // No whitespace normalization or separators inserted between fragments.
        var lengths = [Int](repeating: 0, count: goal.count + 1)
        for c in text {
            var previous = 0
            for (i, wanted) in goal.enumerated() {
                let old = lengths[i+1]
                lengths[i+1] = c == wanted ? previous+1 : max(old, lengths[i])
                previous = old
            }
        }
        expected = goal.count
        matches = lengths[goal.count]
        extra = text.count - matches
        records = rows.count
        pieces = rows.flatMap { $0 }.count
    }
    var exact: Bool { matches == expected && extra == 0 && records == 1 && pieces == 1 }
    var label: String {
        let pct = String(format:"%.1f", 100 * Double(matches) / Double(expected))
        return "\(matches)/\(expected) (\(pct)%)  extra=\(extra)  records=\(records)  pieces=\(pieces)"
    }
}

@main @MainActor
private struct MeasureCapture {
    static func model(_ base: URL, _ policy: Policy) throws -> Recorder {
        var opts = Options(["--record"])
        opts.policy = policy
        let r = Recorder(options:opts, base:base, simulated:true)
        r.openAtLogin = true // simulated only
        r.appear()
        guard r.live, r.error == nil else { throw CocoaError(.fileWriteUnknown) }
        return r
    }

    static func exported(_ r: Recorder, _ root: URL) throws -> [Output] {
        r.stop()
        guard r.error == nil, r.entries.count == r.exportRecords.flatMap(\.observations).count
            else { throw CocoaError(.fileWriteUnknown) }
        if r.entries.isEmpty { return [] }
        let output = root.appendingPathComponent(UUID().uuidString + ".jsonl")
        guard r.finishExport(to:output) else { throw CocoaError(.fileWriteUnknown) }
        return try Data(contentsOf:output).split(separator:10).map {
            try JSONDecoder().decode(Output.self, from:Data($0))
        }
    }

    static func measure(_ name: String, _ target: String, _ source: String, _ root: URL,
                        _ policy: Policy, _ send: (Recorder, URL) throws -> Void) throws -> Score {
        let folder = root.appendingPathComponent(UUID().uuidString)
        let r = try model(folder, policy)
        try send(r,folder)
        let out = try exported(r,root)
        guard out.allSatisfy({ $0.source == source }) else { throw CocoaError(.fileReadCorruptFile) }
        let result = Score(target, out.map(\.fragments))
        print("\(name)  \(result.label)")
        return result
    }

    static func field(_ r: Recorder, _ key: FieldID, _ source: String, _ value: String,
                      _ at: Date, _ ageMS: Int, _ caret: Int? = nil) {
        var snap = Snapshot(value:value, selection:NSRange(location:caret ?? value.utf16.count,length:0))
        precondition(snap.valid)
        let age = Double(ageMS) / 1000
        snap.activityAge = age
        r.observe(.field(key, source, snap, age < Snapshot.recentActivityWindow), now:at)
    }

    static func replay(_ trace: Trace, _ root: URL) throws -> Bool {
        // The virtual keyboard did not advance the system activity clock. Keep
        // that result separate from both counterfactual activity schedules.
        var good = true
        for clock in ["observed", "fresh", "coarse"] {
            let name = "\(trace.source.title) \(trace.input) / \(clock)"
            let result = try measure(name,phrase,trace.source.rawValue,root,trace.source.policy) { r,_ in
                let key = FieldID(pid:getpid(),field:AXUIElementCreateApplication(getpid()),context:"fixture")
                let start = Date()
                var previous = -1, lastEdit: Int?
                for row in trace.reads {
                    precondition(row.count == 4 && row[0] >= 0 && (0...phrase.count).contains(row[1]))
                    let ms = row[0] / 1000
                    if previous >= 0 && previous != row[1] { lastEdit = ms }
                    previous = row[1]
                    let raw = String(phrase.prefix(row[1])) + FixtureValue.suffixes[row[2]]
                    var age = trace.ageMS
                    if let changed = lastEdit, clock != "observed" {
                        age = clock == "fresh" ? 35 + ms - changed : 500 + ms - (changed/500)*500
                    }
                    field(r,key,trace.source.rawValue,raw,start.addingTimeInterval(Double(row[0])/1e6),age,row[3])
                }
            }
            if clock == "fresh" { good = good && result.exact }
            if clock == "observed" { good = good && result.records == 0 }
        }
        return good
    }

    static func streams(_ root: URL) throws -> Bool {
        var good = true
        for source in [Tool.codex.rawValue,Tool.claude.rawValue,Policy.chatName] {
            let target = "Describe the discrepancy.\nKeep the original sample. 🪁"
            var policy = Policy()
            policy.sessionEvents = true
            let result = try measure("\(source) / synthetic stream",target,source,root,policy) { r,dir in
                let now = Date()
                func line(_ obj: [String:Any]) throws -> Data {
                    try JSONSerialization.data(withJSONObject:obj) + Data([10])
                }
                let data: Data, file: URL
                switch source {
                case Tool.codex.rawValue:
                    data = try line(["ts":Int(now.timeIntervalSince1970),"text":target])
                    file = dir.appendingPathComponent(".codex.jsonl")
                case Tool.claude.rawValue:
                    data = try line(["timestamp":Int(now.timeIntervalSince1970*1000),"display":target])
                    file = dir.appendingPathComponent(".claude.jsonl")
                default:
                    let sessions = dir.appendingPathComponent("sessions")
                    try Vault.makePrivate(sessions)
                    file = sessions.appendingPathComponent("rollout-fixture.jsonl")
                    let stamp = ISO8601DateFormatter().string(from:now.addingTimeInterval(1))
                    let header = try line(["type":"session_meta","payload":["source":"desktop"]])
                    let reply = try line(["type":"event_msg","timestamp":stamp,"payload":["type":"agent_message","message":"Exclude this response."]])
                    let prompt = try line(["type":"event_msg","timestamp":stamp,"payload":["type":"user_message","message":target]])
                    data = header + reply + prompt
                }
                try data.dropLast(3).write(to:file)
                r.pollHistories(drain:true)
                precondition(r.entries.isEmpty, "Saved an incomplete event or a response")
                let handle = try FileHandle(forWritingTo:file)
                try handle.seekToEnd()
                try handle.write(contentsOf:data.suffix(3))
                try handle.close()
                r.pollHistories(drain:true)
                r.pollHistories(drain:true)
            }
            good = good && result.exact
        }
        return good
    }

    // Generated controls shaped like the length changes in the free-writing
    // runs. These are hypotheses about intermediate values, not reconstructions.
    // Timing from a coarse activity clock. All words and caret positions are
    // generated here. Free-writing diagnostics never contain those values.
    static func editing(_ root: URL) throws -> Bool {
        var good = true
        for source in [TestSource.notes, .pages] {
            typealias Sample = (Int, String, Int, Int?)
            let base = "Earlier notes.\n"
            func trial(_ name: String, _ goal: String, _ samples: [Sample]) throws {
                let score = try measure("\(source.title) / \(name)",goal,source.rawValue,root,source.policy) { r,_ in
                    let key = FieldID(pid:getpid(),field:AXUIElementCreateApplication(getpid()),context:"fixture")
                    let start = Date()
                    field(r,key,source.rawValue,base,start.addingTimeInterval(-0.065),10985)
                    for (ms, text, age, caret) in samples {
                        field(r,key,source.rawValue,base+text,start.addingTimeInterval(Double(ms)/1000),
                              age,caret.map { base.utf16.count+$0 })
                    }
                }
                if !score.exact { good = false }
            }
            try trial("capitalization", "Look up", [
                (0,"l",11050,nil),(77,"l",11128,nil),(104,"lo",11155,nil),(218,"lo",11269,nil),
                (253,"loo",11303,nil),(299,"look",11350,nil),(353,"look",11404,nil),
                (436,"Look ",11486,nil),(498,"Look ",549,nil),(536,"Look u",587,nil),(624,"Look up",675,nil)])
            let lead = "We know its a long way through the woods and back."
            let fixed = "We know it’s a long way through the woods and back. "
            try trial("correction and append",fixed+"I ", [
                (0,"We know ",610,nil),(120,lead,730,nil),(185,fixed,505,nil),(525,fixed,845,nil),
                (579,fixed+"i",899,nil),(600,fixed+"i",920,nil),(636,fixed+"I ",956,nil),(683,fixed+"I ",503,nil)])
            let phrase = "They said theyd walk the path through the forest gates"
            let punctuation = phrase.replacingOccurrences(of:"theyd",with:"they’d")+" by"
            try trial("punctuation with delayed activity",punctuation+" noon", [
                (0,"They ",515,nil),(80,"They said ",595,nil),(167,phrase,682,nil),
                (270,phrase+" ",785,nil),(350,phrase+" b",865,nil),(425,phrase+" by",940,nil),
                (505,punctuation,520,nil),(650,punctuation+" ",665,nil),
                (770,punctuation+" n",785,nil),(873,punctuation+" ny",888,nil),
                (925,punctuation+" no",940,nil),(1010,punctuation+" no",525,nil),
                (1070,punctuation+" noon",585,nil)])
            try trial("accepted suggestion","Watch the sunset.", [
                (0,"Watch the s",584,nil),(32,"Watch the sunset",616,12),
                (44,"Watch the sunset",628,12),(82,"Watch the sunset",666,13),
                (173,"Watch the sunset",757,14),(241,"Watch the sunset",825,15),
                (300,"Watch the sunset",884,16),(353,"Watch the sunset",507,16),
                (426,"Watch the sunset.",580,nil)])
            try trial("revised suggestion","Travel northeast ", [
                (0,"Travel n",503,nil),(145,"Travel northbound",648,9),(149,"Travel northbound",652,9),
                (296,"Travel northbound",799,10),(368,"Travel north",871,11),
                (415,"Travel northeast",918,12),(502,"Travel northeast",505,13),
                (610,"Travel northeast ",613,nil)])
            try trial("dismissal","Travel north", [
                (0,"Travel n",503,nil),(145,"Travel northbound",648,9),(180,"Travel northbound",683,10),
                (211,"Travel nor",714,nil),(305,"Travel north",808,nil)])
        }
        return good
    }

    static func nextPrompt(_ root: URL) throws -> Bool {
        let source = TestSource.codex
        let prior = String(repeating:"What is the next observation? ",count:25)
        let following = "Check the count."
        for growing in [true,false] {
            let folder = root.appendingPathComponent(UUID().uuidString)
            let r = try model(folder,source.policy)
            let key = FieldID(pid:getpid(),field:AXUIElementCreateApplication(getpid()),context:"fixture")
            let start = Date()
            func read(_ text: String, _ ms: Int, _ age: Int) {
                field(r,key,source.rawValue,text,start.addingTimeInterval(Double(ms)/1000),age)
            }
            read("\n",0,7000)
            read("What ",200,530)
            read("What is ",300,630)
            read(prior,400,730)
            read(prior,3010,2712)
            read("C",3119,2820)
            read("Ch",3143,2845)
            read("Ch",3284,2985)
            read(growing ? "Che" : "Ch",3308,510)
            if growing { read(following,3500,702) }
            let out = try exported(r,root)
            let expected = growing ? [[prior],[following]] : [[prior]]
            let exact = out.map(\.fragments) == expected && out.allSatisfy({ $0.source == source.rawValue })
            print("Codex / \(growing ? "next draft" : "static replacement")  \(out.count) records, exact=\(exact)")
            if !exact { return false }
        }
        return true
    }

    static func pageEdits(_ root: URL) throws -> Bool {
        var good = true
        for scenario in ["wrap before footer", "wrap between frames", "changing header", "unstable line", "short prefix"] {
            let wraps = scenario.hasPrefix("wrap ")
            let goal = wraps ? "Blue morning\nlight over the lake." : "Blue morning light over the lake."
            let score = try measure("Docs / "+scenario,goal,TestSource.docs.rawValue,root,TestSource.docs.policy) { r,_ in
                let time = Date(), box = CGRect(x:0,y:0,width:800,height:500)
                r.observe(.document(DocumentTarget(pid:101,windowID:11,frame:box,area:box,context:"fixture")))
                @MainActor func frame(_ i: Int, _ text: [String]) {
                    let header = i >= (scenario == "changing header" ? 1 : 2) ? "Header one" : "Header 0ne"
                    var lines = [Line(text:header,x:0.15,y:0.05),Line(text:"Existing heading",x:0.15,y:0.15)]
                    let prefix = "Earlier writing. "
                    for (n,s) in text.enumerated() {
                        lines.append(Line(text:(n == 0 ? prefix : "")+s,x:0.15,y:0.245+0.05*Double(n)))
                    }
                    lines.append(Line(text:"Other paragraph",x:0.15,y:0.62))
                    r.accept(Page(lines:lines),at:time.addingTimeInterval(0.28*Double(i)),
                             activity:i == 0 ? 9 : (i % 2 == 0 ? 0.94 : 0.66),scroll:99)
                }
                frame(0,[""])
                frame(1,[scenario == "short prefix" ? "Bl" : "Blue mo"])
                frame(2,["Blue morning"])
                frame(3,[scenario == "wrap between frames" ? "Blue morning" : "Blue morning li"])
                if scenario == "unstable line" {
                    frame(4,["Blue m0rning ligh"])
                    frame(5,["Blue m0rning light over"])
                    frame(6,["Blue m0rning light over th"])
                    frame(7,["Blue m0rning light over the"])
                } else {
                    frame(4,wraps ? ["Blue morning","light"] : ["Blue morning light"])
                    frame(5,wraps ? ["Blue morning","light over"] : ["Blue morning light over"])
                    frame(6,wraps ? ["Blue morning","light over th"] : ["Blue morning light over th"])
                    frame(7,wraps ? ["Blue morning","light over the"] : ["Blue morning light over the"])
                }
                frame(8,goal.components(separatedBy:"\n"))
                frame(9,goal.components(separatedBy:"\n"))
            }
            if !score.exact { good = false }
        }
        return good
    }

    static func documents(_ root: URL) throws -> Bool {
        var good = true
        for source in [TestSource.pages,.notes] {
            let text = "Track birds"
            let result = try measure("\(source.title) / transient tail",text,source.rawValue,root,source.policy) { r,_ in
                let key = FieldID(pid:getpid(),field:AXUIElementCreateApplication(getpid()),context:"fixture")
                let start = Date()
                let old = "Untouched heading. "
                for (ms, tail, age, caret) in [(0,"",4000,0), (180,"Track ",605,6),
                    (527,"Track balloon",953,7), (540,"Track balloon",966,7),
                    (611,"Track b",537,7), (725,"Track bi",651,8), (808,"Track bir",734,9),
                    (916,"Track birds",842,11)] {
                    field(r,key,source.rawValue,old+tail,start.addingTimeInterval(Double(ms)/1000),
                          age,old.utf16.count+caret)
                }
            }
            good = good && result.exact
            // Do not import the unconfirmed suffix or a baseline
            // when the user leaves, loses focus or the activity signal expires.
            for scenario in ["focus", "stale", "reverted"] {
                let negative = try measure("\(source.title) / \(scenario)", "Track ", source.rawValue, root, source.policy) { r,_ in
                    let key = FieldID(pid:getpid(),field:AXUIElementCreateApplication(getpid()),context:"fixture")
                    let start = Date(), base = "Pre-existing. "
                    field(r,key,source.rawValue,base,start,4000)
                    field(r,key,source.rawValue,base+"Track ",start.addingTimeInterval(0.18),605)
                    field(r,key,source.rawValue,base+"Track balloon",start.addingTimeInterval(0.527),953,base.count+7)
                    if scenario == "focus" { r.changeFocus() }
                    if scenario == "stale" { field(r,key,source.rawValue,base+"Track b",start.addingTimeInterval(1.5),1926) }
                    if scenario == "reverted" { field(r,key,source.rawValue,base+"Track ",start.addingTimeInterval(0.61),535) }
                }
                good = good && negative.exact
            }
        }
        let before = ["Baseline"]
        let paragraph = ["The blue kite","landed safely"]
        for flicker in [false,true] {
            let final = paragraph + ["Count the red ones."]
            let target = final.joined(separator:"\n")
            let result = try measure("Docs / generated lines " + (flicker ? "with flicker" : "clean"),
                            target,TestSource.docs.rawValue,root,TestSource.docs.policy) { r,_ in
                let time = Date()
                let box = CGRect(x:0,y:0,width:800,height:500)
                r.observe(.document(DocumentTarget(pid:101,windowID:11,frame:box,area:box,context:"fixture")))
                @MainActor func frame(_ i: Int, _ rows: [String]) {
                    let lines = (before + rows).enumerated().map {
                        Line(text:$0.element,x:0.2,y:0.1+0.06*Double($0.offset))
                    }
                    r.accept(Page(lines:lines),at:time.addingTimeInterval(0.29*Double(i)),
                             activity:i == 0 ? 9 : 0.08,scroll:99)
                }
                frame(0,[])
                frame(1,paragraph)
                frame(2,paragraph)
                frame(3,paragraph + [flicker ? "Cound" : "Count"])
                frame(4,paragraph + ["Count t"])
                frame(5,paragraph + ["Count the red"])
                frame(6,final)
                frame(7,final)
            }
            good = good && result.exact
        }
        return good
    }

    // High volume through the real file readers, vault, relaunch and JSONL encoder.
    // Four independent local session formats. There is no live app or network.
    static func replyVolume(_ root: URL) throws -> Bool {
        let dir = root.appendingPathComponent("reply-volume")
        let codex = dir.appendingPathComponent("sessions")
        let claude = dir.appendingPathComponent("projects/-example")
        try Vault.makePrivate(codex)
        try Vault.makePrivate(claude)
        let names = [Tool.codex.rawValue,Policy.chatName,Tool.claude.rawValue,"Claude"]
        let sessions = names.map { _ in UUID().uuidString }
        func line(_ row: [String:Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject:row) + Data([10])
        }
        let handles = try sessions.enumerated().map { i, id -> FileHandle in
            let url = i < 2 ? codex.appendingPathComponent("rollout-"+id+".jsonl") : claude.appendingPathComponent(id+".jsonl")
            let header = try i < 2 ? line(["type":"session_meta","payload":["source":i == 0 ? "cli" : "desktop","id":id]]) : Data()
            try header.write(to:url)
            let handle = try FileHandle(forWritingTo:url)
            _ = try handle.seekToEnd()
            return handle
        }
        defer { handles.forEach { try? $0.close() } }
        var policy = Policy()
        policy.agentReplies = true
        policy.docs = false
        var r = try model(dir,policy)
        var expected = [String:(String,String)]()
        let rounds = 120
        for n in 0..<rounds {
            if n == 30 { r.pause(); r.start() }
            if n == 60 { r.interruption(.sleep,began:true); r.interruption(.sleep,began:false) }
            if n == 90 {
                r.closeForExit()
                r = Recorder(options:Options([]),base:dir,simulated:true)
                r.appear()
                guard r.live, r.policy.collectReplies else { return false }
            }
            let stamp = Date.ISO8601FormatStyle(includingFractionalSeconds:true).format(Date().addingTimeInterval(0.05))
            for i in names.indices {
                let prompt = "Round \(n), client \(i). Count the kites."
                let answer = "Result \(n) 🪁 (\(i))\n" + String(repeating:phrase+"\n",count:1+n%40)
                expected[prompt] = (names[i],answer)
                let bytes: Data
                if i < 2 {
                    bytes = try line(["type":"event_msg","timestamp":stamp,"payload":["type":"user_message","message":prompt]]) +
                        line(["type":"event_msg","timestamp":stamp,"payload":["type":"agent_message","phase":"final_answer","message":answer]]) +
                        line(["type":"event_msg","timestamp":stamp,"payload":["type":"task_complete","last_agent_message":answer]])
                } else {
                    let origin = i == 2 ? "cli" : "claude-desktop"
                    bytes = try line(["type":"user","timestamp":stamp,"entrypoint":origin,"sessionId":sessions[i],
                                      "message":["role":"user","content":prompt]]) +
                        line(["type":"assistant","timestamp":stamp,"sessionId":sessions[i],
                              "message":["role":"assistant","stop_reason":"end_turn","content":[["type":"text","text":answer]]]])
                }
                try handles[i].write(contentsOf:bytes)
            }
            r.pollHistories(drain:true)
        }
        let rows = try exported(r,root)
        let users = rows.filter { $0.role == "user" }
        let answers = rows.filter { $0.role == "assistant" }
        let byID = Dictionary(users.map { ($0.id,$0) },uniquingKeysWith:{ first,_ in first })
        var exact = 0, chars = 0
        var linked = [String:Int]()
        for row in answers {
            guard let id = row.replyTo, let user = byID[id], user.fragments.count == 1,
                  let pair = expected.removeValue(forKey:user.fragments[0]), user.source == pair.0,
                  row.source == pair.0, row.fragments == [pair.1] else { continue }
            exact += 1
            chars += pair.1.count
            linked[row.source,default:0] += 1
        }
        for name in names {
            print("  \(name) local transcript • \(linked[name,default:0])/\(rounds) exact linked answers")
        }
        let count = rounds*names.count
        print("Local agent fixtures / \(exact)/\(count) exact linked pairs, \(chars) answer characters, \(rows.count) records")
        return names.allSatisfy { linked[$0] == rounds } && exact == count && users.count == count && rows.count == count*2 && Set(rows.map(\.id)).count == rows.count
    }

    // Time jumps exercise state transitions and disk round trips, not the OS,
    // wall-time battery use, or hour-long pauses between real events.
    static func day(_ root: URL) throws -> Bool {
        let dir = root.appendingPathComponent("day")
        var policy = Policy()
        policy.tools = []
        policy.vision = false
        policy.apps[Policy.signalID] = "Signal"
        var r = try model(dir,policy)
        let start = Date().addingTimeInterval(-8*3600)
        let key = FieldID(pid:getpid(),field:AXUIElementCreateApplication(getpid()),context:"day")
        let sources = [TestSource.pages,.notes,.codex,.slack,.claude,.signal]
        var expected = [(String,String)]()
        let samples = 480
        for i in 0..<samples {
            let source = sources[i % sources.count].rawValue
            let time = start.addingTimeInterval(Double(i*60))
            let text = (i % 13 == 0 ? "Repeat." : "Observation \(i).") + " " +
                String(repeating:phrase + " ",count:i % 8) + "End."
            if i == 160 {
                r.pause()
                field(r,key,source,"",time,20)
                field(r,key,source,"Omit paused text",time,40)
                r.closeForExit()
                r = Recorder(options:Options([]),base:dir,simulated:true)
                r.appear()
                guard !r.live else { return false }
                r.start()
            }
            if i == 260 {
                r.interruption(.sleep,began:true)
                r.interruption(.sleep,began:false)
            }
            if i == 320 {
                r.closeForExit()
                r = Recorder(options:Options([]),base:dir,simulated:true)
                r.appear()
                guard r.live else { return false }
            }
            field(r,key,source,"",time,4500)
            var typed = ""
            for (index, character) in text.enumerated() {
                typed.append(character)
                field(r,key,source,typed,time.addingTimeInterval(Double(index+1)*0.06),100)
            }
            r.changeFocus()
            expected.append((source,text))
        }
        let out = try exported(r,root)
        let exact = zip(expected,out).filter { a,b in a.0 == b.source && [a.1] == b.fragments }.count
        let chars = expected.reduce(0) { $0 + $1.1.count }
        let actual = out.reduce(0) { $0 + $1.fragments.joined().count }
        print("8h simulated / \(out.count) records, \(exact)/\(samples) exact in order, \(actual) exported vs \(chars) expected characters")
        return exact == samples && out.count == samples && Set(out.map(\.id)).count == samples
    }

    // Change the clock only on an in-memory copy of fully identified, fixed
    // test inputs. The original report and recorded export remain untouched.
    static func timingControl(_ report: DiagnosticReport) throws -> DiagnosticReport.Run? {
        var lastChange: Int?, previous: String?
        let rows = report.rows.map { sample -> ProbeRow in
            guard sample.event == .field, let text = sample.fixture?.value else { return sample }
            if let previous, previous != text { lastChange = sample.us }
            previous = text
            var row = sample
            if let lastChange {
                let age = 35 + (sample.us-lastChange)/1000
                row.ageMS = age
                row.recent = Double(age)/1000 < Snapshot.recentActivityWindow
            }
            return row
        }
        return try DiagnosticReport(rows:rows).replay()
    }

    // Read only test logs, never project data. Score a saved fragment only
    // if its public fixture value or exact match offset was verified at capture.
    static func latest() throws -> Bool {
        let reports = CaptureTest.reports(base:Vault.base)
        var measured = 0
        for report in reports {
            guard let source = report.rows.first?.source else { continue }
            let label = source.title
            guard report.kind == .sentence, report.rows.last?.event == .stop,
                  report.rows.last?.limited != true else {
                print("\(label)  unscored (free writing or incomplete)")
                continue
            }
            let samples = report.rows.filter { $0.event == .field || $0.event == .ocr }
            guard samples.contains(where:{ $0.event == (source == .docs ? .ocr : .field) }) else {
                print("\(label)  unscored (no readable samples)")
                continue
            }
            var final = [Int:ProbeRow]()
            for row in report.rows {
                guard let id = row.outputID else { continue }
                if row.event == .output { final[id] = row }
                if row.event == .removed { final.removeValue(forKey:id) }
            }
            let pieces: [[String]] = final.keys.sorted().compactMap { id in
                guard let row = final[id], let n = row.length else { return nil }
                if row.exact == true && n == phrase.count { return [phrase] }
                if let f = row.fixture?.value, f.utf16.count == n { return [f] }
                guard let k = row.outputStart, (0..<phrase.count).contains(k),
                      n >= 3 && n <= phrase.count-k else { return nil }
                return [String(phrase.dropFirst(k).prefix(n))]
            }
            let idle = samples.allSatisfy({ $0.ageMS == 60000 }) ? "  activity timer capped" : ""
            let head = "\(label)  best read=\(report.peak)/\(phrase.count)  "
            if pieces.count == final.count {
                print(head + "diagnostic output " + Score(phrase,pieces).label + idle)
                measured += 1
            } else {
                print(head + "diagnostic output unscored (unidentified text)" + idle)
            }
            if let replay = try report.replay(), !replay.partial, replay.emptyStart {
                print("  replay export  " + Score(phrase,replay.fragments).label)
                if !idle.isEmpty, replay.completeInput, let control = try timingControl(report) {
                    print("  simulated fresh activity export  " + Score(phrase,control.fragments).label)
                }
            }
        }
        if measured == 0 { print("No completed, scorable fixed-sentence diagnostic.") }
        return measured > 0
    }

    static func main() {
        do {
            if try !run() { print("Control failed. Check the per-case scores."); exit(1) }
        } catch {
            print("Measurement failed: \(error)")
            exit(1)
        }
    }

    static func run() throws -> Bool {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--latest"] { return try latest() }
        guard args.isEmpty || args == ["--day"] else {
            print("Usage: Tests/measure-capture [--day | --latest]")
            exit(2)
        }
        let duplicate = Score("ab", [["ab"], ["ab"]])
        precondition(duplicate.matches == 2 && duplicate.extra == 2 && !duplicate.exact)
        precondition(Score("abc", [["a"],["bc"]]).matches == 3 && !Score("abc", [["a"],["bc"]]).exact)
        precondition(Score("abc", [["acb"]]).matches == 2)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("measure-"+UUID().uuidString)
        try Vault.makePrivate(root)
        defer { try? FileManager.default.removeItem(at:root) }
        let data = try Data(contentsOf:URL(fileURLWithPath:"Tests/Fixtures/desktop-sentence.json"))
        let traces = try JSONDecoder().decode([Trace].self,from:data)
        var good = !traces.isEmpty
        for trace in traces { if try !replay(trace,root) { good = false } }
        if try !streams(root) { good = false }
        if try !nextPrompt(root) { good = false }
        if try !editing(root) { good = false }
        if try !pageEdits(root) { good = false }
        if try !documents(root) { good = false }
        if args == ["--day"] {
            if try !replyVolume(root) { good = false }
            if try !day(root) { good = false }
        }
        return good
    }
}

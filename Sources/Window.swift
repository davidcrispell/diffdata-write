import AppKit
import SwiftUI
import UniformTypeIdentifiers

private let ink = Color.primary
private let quiet = Color.secondary
private let green = Color(red: 0.10, green: 0.62, blue: 0.37)

private struct CheckStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 7) {
                Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(configuration.isOn ? ink : quiet)
                configuration.label
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

private struct MainButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .medium))
            .foregroundStyle(Color(nsColor: .windowBackgroundColor))
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(ink.opacity(configuration.isPressed ? 0.70 : 1), in: Capsule())
    }
}

enum InstalledBuild {
    static var label: String {
        guard let build = Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String else { return "Development build" }
        return "Build " + build
    }
}

struct Dashboard: View {
    @ObservedObject var r: Recorder
    let navigate: () -> Void
    @State private var addingSite = false
    @State private var site = ""
    @State private var deletion: UUID?
    @State private var chosenTranscript: WritingRecord.Transcript.Key?
    @State private var resetSelection: [PermissionPlan.Step]?

    @Environment(\.dismissWindow) private var dismissWindow
    private var settingUp: Bool { r.configuring }
    private var newProject: Bool { r.project == nil || r.mode == .finished }
    private var startLabel: String {
        if !r.repairSetup && newProject && r.promptsOnlyNow && r.policy.needsAccess && !r.policy.tools.isEmpty {
            if r.policy.manualAudio == true { return "Start without writing apps" }
            return r.policy.collectReplies ? "Start with CLI prompts and replies" : "Start with CLI prompts only"
        }
        return newProject ? "Start project" : "Save and resume"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment:.leading,spacing:2) {
                    Text("DiffData Write").font(.system(size: 23, weight: .semibold)).tracking(-0.7)
                    Text(InstalledBuild.label).font(.system(size:11,weight:.medium)).foregroundStyle(quiet)
                        .accessibilityLabel("Installed " + InstalledBuild.label)
                }
                Spacer()
                if settingUp {
                    Label("On this Mac", systemImage: "lock").foregroundStyle(quiet).font(.system(size: 12))
                } else {
                    Circle().fill(r.live ? green : quiet).frame(width: 9, height: 9)
                    Text(r.interrupted ? "Suspended" : r.modeLabel).fontWeight(.medium)
                }
                if !r.diagnosticMode || !r.live {
                    Divider().frame(height:16).padding(.horizontal,3)
                    Button(action:navigate) {
                        Label(r.navigationTitle,systemImage:r.diagnosticMode ? "chevron.left" : "waveform")
                    }
                    .disabled(!r.canNavigate)
                    .help(r.diagnosticMode ? "Return without starting recording" :
                          r.live ? "Pause this project and open a separate capture test" :
                          "Try one writing source separately from your project")
                }
            }
            .padding(.bottom, 10)
            if let message = r.error { banner(message, color: .red) }
            if let warning = r.loginWarning { banner(warning, color: .orange) }
            if let audio = r.audio {
                VStack(alignment:.leading,spacing:5) {
                    HStack {
                        Label(audio.mode.rawValue,systemImage:"waveform.circle.fill").foregroundStyle(.red).fontWeight(.medium)
                        Spacer()
                        Button(audio.finishing ? "Finishing…" : "Finish transcription") { audio.finish() }.disabled(audio.finishing)
                    }
                    Text(r.audioStatus ?? "Preparing audio…").font(.callout).foregroundStyle(quiet)
                    if let text = r.audioPreview { Text(verbatim:text).lineLimit(2).font(.callout) }
                }.padding(12).background(.quaternary,in:RoundedRectangle(cornerRadius:10))
            }
            if r.diagnosticMode { testPanel }
            else if settingUp { setup }
            else if r.reviewing {
                HStack {
                    Button { r.reviewing = false; r.reviewingTranscripts = false } label: { Label("Project", systemImage: "chevron.left") }.buttonStyle(.plain)
                    Spacer()
                    Text("\(r.reviewRecords.count) records  ·  \(r.included.count) of \(r.entries.count) observations selected").foregroundStyle(quiet)
                }.padding(.vertical, 12)
                if r.policy.readEarlierChatGPT || r.entries.contains(where:{ $0.method.isReply }) {
                    Picker("Review",selection:$r.reviewingTranscripts) {
                        Text("All records").tag(false)
                        Text("Agent transcripts").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).padding(.bottom,6)
                }
                if r.reviewingTranscripts { transcriptReview } else { review }
            } else { project }
            Divider()
            if r.diagnosticMode { testFooter.padding(.top,14) }
            else { footer.padding(.top, 14) }
        }
        .padding(.horizontal, 26).padding(.top, 20).padding(.bottom, 18)
        .frame(minWidth: 550, idealWidth: 600, minHeight: 422, idealHeight: 535)
        .onAppear {
            r.appear()
            if r.consumeQuietLaunch() { DispatchQueue.main.async { dismissWindow(id: "writing") } }
        }
        .disabled(r.restarting || r.refreshingAccess)
        .sheet(isPresented:$r.showingAudioSetup) { AudioSetup(r:r) }
        .onChange(of: r.policy) { old,new in
            if new.docs && !old.docs { r.policy.vision = true }
            r.sourceSelectionChanged()
        }
        .alert("Remove this entry from this Mac?", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } })) {
            Button("Cancel", role: .cancel) { deletion = nil }
            Button("Remove", role: .destructive) { if let id = deletion { r.remove(id) }; deletion = nil }
        } message: {
            Text(deletion.map { id in r.entries.contains { $0.history?.before == id } } == true
                 ? "This also removes the reply and earlier messages linked to this prompt. Previously exported files keep their copies."
                 : deletion.map { id in r.entries.contains { $0.replyTo == id } } == true
                 ? "This also removes the linked agent reply. Previously exported files keep their copies."
                 : "Previously exported files will keep their copy.")
        }
        .alert("Refresh access for DiffData Write?", isPresented:Binding(
            get:{ resetSelection != nil },set:{ if !$0 { resetSelection = nil } }),presenting:resetSelection) { steps in
            Button("Reset and reopen",role:.destructive) {
                Task { await r.refreshMissingAccess(confirmed:steps) }
            }
            Button("Cancel",role:.cancel) {}
        } message: { steps in
            let list = steps.map { $0 == .accessibility ? r.accessibilityName : $0.title }.joined(separator:" and ")
            Text("Reset this app’s \(list) decisions for your account. macOS will ask for approval again. Your project and other apps will stay unchanged.")
        }
    }
    func banner(_ title: String, color: Color) -> some View {
        Text(title).foregroundStyle(color).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true).padding(.bottom, 6)
    }
    func heading(_ text: String) -> some View {
        Text(text.uppercased()).tracking(1.1).font(.system(size: 10, weight: .semibold)).foregroundStyle(quiet)
    }
    func grant(_ name: String, purpose: String, screen: Bool, allowed: Bool) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).fontWeight(.medium)
                Text(purpose).font(.system(size: 12)).foregroundStyle(quiet).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if allowed {
                Label("Allowed", systemImage: "checkmark").font(.system(size: 12)).foregroundStyle(green)
            } else {
                Button("Allow…") { r.requestAccess(screen: screen) }.accessibilityLabel("Allow " + name)
            }
        }.padding(.vertical, 5)
    }
    @ViewBuilder private var permissions: some View {
        if r.policy.needsAccess {
            Divider().padding(.vertical, 13)
            heading("Permissions").padding(.bottom, 4)
            let visibleReplies = r.policy.readChatGPT || (r.policy.collectReplies && r.policy.claudeDesktop)
            grant(r.accessibilityName, purpose: visibleReplies
                  ? "Read selected writing fields and match visible desktop replies."
                  : "Accessibility for edits in selected app and web fields.", screen: false, allowed: r.access)
            if r.policy.docs && r.policy.vision {
                grant("Screen Recording", purpose: "Tests this window, then reads active Docs edits. No audio.", screen: true, allowed: r.screens)
                if r.screens && r.access && r.docsCheck != .ready {
                    HStack {
                        if r.docsCheck.failed {
                            Text(r.docsCheck.label).foregroundStyle(.orange)
                            Spacer()
                            Button("Retry test") { r.retryDocsTest() }
                            Button("Restart & check") { r.restartForPermissions() }
                        } else {
                            ProgressView().controlSize(.small)
                            Text("If macOS asks about direct window access, choose Allow for Docs.")
                                .foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
                        }
                    }.font(.system(size:12)).controlSize(.small).padding(.vertical,4)
                }
            }
            if r.showRecovery {
                VStack(alignment:.leading,spacing:6) {
                    Text("Enable DiffData Write in System Settings. If it’s missing, use + to add the installed app.")
                        .font(.system(size:12)).fixedSize(horizontal:false,vertical:true)
                    HStack(spacing:14) {
                        Button("Show app in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                        }.help(Bundle.main.bundlePath)
                        Button("Restart & check") { r.restartForPermissions() }
                    }.controlSize(.small)
                }.padding(.top,5)
            }
        }
    }

    private func testPreview(_ result: DiagnosticReport) -> some View {
        let items = result.preview
        return Grid(alignment:.leading,horizontalSpacing:18,verticalSpacing:8) {
            ForEach(items.indices,id:\.self) { i in
                GridRow {
                    Text(items[i].label).font(.system(size:12,weight:.medium)).foregroundStyle(quiet)
                    Text(verbatim:items[i].value)
                        .font(.system(size:13,design:.monospaced))
                        .textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                }
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .padding(14)
        .background(.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:9))
    }

    private var freeTestPreview: some View {
        let items = r.freePreview
        return LazyVStack(alignment:.leading,spacing:10) {
            if r.trace?.previewCleared == true {
                Text("The preview was cleared for privacy.").foregroundStyle(quiet)
            } else if r.live, r.diagnosticSource != .docs {
                if let initial = r.trace?.initialCharacters {
                    if r.testChatReady && items.isEmpty {
                        Label(r.diagnosticSource.isDocument ? "Empty document detected. Ready to type." : "Empty draft detected. Ready to type.",systemImage:"checkmark.circle")
                            .foregroundStyle(green)
                    } else if items.isEmpty && initial == 0 {
                        Text(r.diagnosticSource.isDocument ? "Waiting for the document body…" : "Waiting for a chat draft…").foregroundStyle(quiet)
                    } else {
                        Text(DiagnosticReport.baselineNote(initial)).font(.system(size:12))
                            .foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
                    }
                } else {
                    Text(r.diagnosticSource.isDocument ? "Waiting for the document body…" : "Waiting for a chat draft…").foregroundStyle(quiet)
                }
            } else if items.isEmpty && r.live {
                Text("Waiting for new writing…").foregroundStyle(quiet)
            }
            ForEach(items.indices,id:\.self) { index in
                let item = items[index]
                VStack(alignment:.leading,spacing:7) {
                    HStack {
                        Text("Record \(index + 1)").fontWeight(.medium)
                        if item.method == .docs { Text("·  OCR estimate") }
                        else if !r.live {
                            let tier = WritingRecord(observations:[item]).quality.tier
                            Text(tier == .draftCandidate ? "·  Draft candidate" : "·  Needs review")
                        }
                        Spacer()
                        Text("\(item.text.count) \(item.text.count == 1 ? "character" : "characters")")
                            .monospacedDigit()
                    }.font(.system(size:12)).foregroundStyle(quiet)
                    ForEach(item.fragments.indices,id:\.self) { i in
                        if i > 0 { Divider() }
                        Text(verbatim:item.fragments[i]).textSelection(.enabled)
                            .font(.system(size:14)).fixedSize(horizontal:false,vertical:true)
                    }
                }
                .frame(maxWidth:.infinity,alignment:.leading)
                .padding(14)
                .background(.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:9))
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private var testPanel: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:0) {
                if settingUp || r.live {
                    HStack {
                        heading(settingUp ? "Test capture" : "Testing " + r.diagnosticSource.rawValue)
                        Spacer()
                        if settingUp {
                            Picker("Test mode",selection:Binding(get:{r.testKind},set:r.selectTestKind)) {
                                Text("Free writing").tag(TestKind.free)
                                Text("Test sentence").tag(TestKind.sentence)
                            }.labelsHidden().pickerStyle(.menu).fixedSize()
                        }
                    }
                    if settingUp {
                        Picker("Source",selection:Binding(get:{r.diagnosticSource},set:r.selectTestSource)) {
                            ForEach(TestSource.allCases,id:\.self) { source in
                                Text(source.title).tag(source)
                            }
                        }.pickerStyle(.menu).frame(maxWidth:320).padding(.top,10)
                    }
                    let source = r.diagnosticSource
                    let chat = source == .codex ? "Codex" : source.rawValue
                    if r.testKind == .free {
                        let whereToWrite = source == .docs ? "a Google Doc" :
                            source.isDocument ? source.rawValue : "a " + chat + " desktop draft"
                        Text((settingUp ? "Start the test, then write anything in " : "Write anything in ") + whereToWrite + ".")
                            .fixedSize(horizontal:false,vertical:true).padding(.top,18)
                        Text(r.diagnosticSource == .docs ?
                             "Give OCR a moment before and after typing. Estimates can include a collaborator’s edits." :
                             source.isDocument ? "Click in the body of a blank document. Existing text stays out of the preview." :
                             "For a complete draft, focus an empty message box and wait for Ready to type. Sending is optional.")
                            .foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true).padding(.top,6)
                    } else {
                        let destination = r.diagnosticSource == .docs ? "a blank Google Doc" :
                            source.isDocument ? "a blank document in " + source.rawValue : "an empty " + chat + " desktop draft"
                        Text((settingUp ? "Start the test, then type this in " : "Type this in ") + destination + ".")
                            .fixedSize(horizontal:false,vertical:true).padding(.top,22)
                        Text(FixtureValue.phrase)
                            .font(.system(size:21,weight:.medium,design:.monospaced))
                            .textSelection(.enabled).padding(.vertical,15)
                        Text(r.diagnosticSource == .docs ?
                            "Give recognition a few seconds before and after typing." :
                            "Leave it visible for a second. You don’t need to send it.")
                            .foregroundStyle(quiet)
                    }
                    if settingUp {
                        permissions
                        if r.refreshingAccess {
                            Text("Refreshing missing access…").foregroundStyle(quiet).padding(.top,8)
                        } else if r.showRecovery {
                            if let warning = r.refreshWarning { Text(warning).foregroundStyle(.orange).padding(.top,5) }
                            Button("Refresh access…") { resetSelection = r.missingAccess }.padding(.top,6)
                        }
                    } else {
                        Divider().padding(.vertical,17)
                        if let trace = r.trace {
                            // Trace writes do not publish a recorder state change.
                            // Refresh this local preview without polling the editor.
                            TimelineView(.periodic(from:.now,by:0.33)) { _ in
                                if trace.kind == .free {
                                    VStack(alignment:.leading,spacing:12) {
                                        if trace.source == .docs {
                                            Text(DiagnosticReport(rows:trace.rows).docsMetrics.joined(separator:"\n"))
                                                .font(.system(size:12)).monospacedDigit().lineSpacing(4)
                                                .foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
                                        } else if let changes = DiagnosticReport(rows:trace.rows).largeEdits {
                                            Text(changes).font(.system(size:12)).monospacedDigit()
                                                .foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
                                        }
                                        freeTestPreview
                                    }
                                } else { testPreview(DiagnosticReport(rows:trace.rows)) }
                            }
                        }
                        Text(r.testKind == .free ? "The preview updates as you edit. Click Stop test for the final records." :
                             "Click Stop test for the final records. Only matching test text is shown.")
                            .font(.system(size:12)).foregroundStyle(quiet).padding(.top,9)
                    }
                    Divider().padding(.vertical,17)
                    Text(r.testKind == .free ?
                         "Preview new edits here for up to three minutes. The log keeps counts, timing, decisions and error codes. Test text and images stay out of your project and logs." :
                         "Each test runs for up to three minutes. This Mac keeps one log per source with timing, lengths, test matches and decisions. A new test replaces only that source’s log. Drafts and images stay out of the log and your project.")
                        .font(.system(size:12)).foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
                } else if let trace = r.trace {
                    let result = DiagnosticReport(rows:trace.rows)
                    heading(r.diagnosticSource.rawValue + " · Test result")
                    Label(result.verdict,systemImage:trace.kind == .free ? "text.alignleft" :
                          result.passed ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .font(.title3.weight(.medium)).foregroundStyle(result.passed ? green : ink)
                        .fixedSize(horizontal:false,vertical:true).padding(.vertical,15)
                    if trace.kind == .free { freeTestPreview.padding(.bottom,14) }
                    else { testPreview(result).padding(.bottom,14) }
                    Text(result.summary.split(separator:"\n").dropFirst().joined(separator:"\n"))
                        .monospacedDigit().lineSpacing(7).textSelection(.enabled)
                    Divider().padding(.vertical,19)
                    Text(trace.kind == .free ?
                         "The preview clears when you leave the test or start another. Your project is unchanged." :
                         "Only matching test text is shown. Your project is unchanged.")
                        .fixedSize(horizontal:false,vertical:true).padding(.bottom,6)
                    Text(trace.kind == .free ? "Use ./start --report for diagnostic details without the text." :
                         r.diagnosticSource == .docs ?
                         "Use ./start --report for frame and recognition details." :
                         "Use ./start --report for details or ./start --replay to check how observed edits export.")
                        .font(.system(size:12)).foregroundStyle(quiet)
                }
            }.frame(maxWidth:.infinity,alignment:.leading).padding(.vertical,16).padding(.trailing,6)
        }
    }
    private var testFooter: some View {
        HStack {
            if r.live {
                if let trace = r.trace {
                    Text("Time left").foregroundStyle(quiet)
                    Text(timerInterval:trace.start...trace.start.addingTimeInterval(CaptureTest.limit),countsDown:true)
                        .monospacedDigit().frame(width:65,alignment:.leading)
                }
                Spacer()
                Button("Stop test") { r.stop() }.buttonStyle(MainButtonStyle())
            } else {
                Button("Quit") { NSApp.terminate(nil) }
                if settingUp, let hint = r.grantHint { Text(hint).font(.caption).foregroundStyle(quiet) }
                Spacer()
                if settingUp {
                    Button("Start test") { r.confirmSetup() }.buttonStyle(MainButtonStyle())
                        .disabled(!r.mayStart).opacity(r.mayStart ? 1 : 0.45)
                } else {
                    Button("Test again") { r.configure() }.buttonStyle(MainButtonStyle())
                }
            }
        }
    }

    private func replyLabel(_ scope: Policy.ReplyScope) -> String {
        switch scope {
        case .off: return "Off"
        case .agents:
            guard r.policy.chats else { return "On" }
            return r.policy.claudeDesktop || r.policy.tools.contains(.claude) ? "Codex & Claude" : "Local Codex"
        case .withChatGPT: return "Include ChatGPT desktop"
        }
    }
    private var replyDetail: String {
        let policy = r.policy
        switch policy.replyScope {
        case .off:
            return policy.chats
                ? "For Work Mode answers, choose Include ChatGPT desktop."
                : "Save new prompts and drafts without agent replies."
        case .agents:
            let sources = policy.claudeDesktop
                ? "Save replies from selected coding sessions and open Claude chats, including replies that finish while you use another app."
                : "Save final replies from selected local coding sessions."
            return policy.chats ? "Visible ChatGPT replies are off. " + sources : sources
        case .withChatGPT:
            return "Save replies with their prompts. Write checks open ChatGPT chats in the background and catches up when you reopen a chat in the same window."
        }
    }
    private var replyPicker: some View {
        VStack(alignment:.leading,spacing:7) {
            heading("Agent replies")
            Picker("Agent replies",selection:$r.policy.replyScope) {
                ForEach(r.policy.replyScopes,id:\.self) { scope in
                    Text(replyLabel(scope)).tag(scope)
                }
            }.pickerStyle(.segmented).labelsHidden()
            Text(replyDetail).fixedSize(horizontal:false,vertical:true)
            if r.policy.readChatGPT {
                Toggle("Collect earlier messages in recorded ChatGPT chats",isOn:Binding(
                    get:{ r.policy.readEarlierChatGPT },set:{ r.policy.earlierChatGPT = $0 ? true : nil }))
                    .toggleStyle(CheckStyle()).foregroundStyle(ink).padding(.top,3)
                Text("When you open a chat, Write checks for a recorded exchange and reads the available conversation. Messages from before recording and during pauses may be included. History starts excluded from export.")
                    .padding(.leading,21).fixedSize(horizontal:false,vertical:true)
            }
            if r.policy.collectReplies {
                Text("Replies can contain private code or data. Review them before export.")
                    .fixedSize(horizontal:false,vertical:true)
            } else if r.activeProject && r.entries.contains(where:{ $0.method.isReply }) {
                Text("Previously saved replies stay in this project. Use Review writing to exclude them from export.")
                    .fixedSize(horizontal:false,vertical:true)
            }
        }.font(.system(size:12)).foregroundStyle(quiet)
    }
    var setup: some View {
        VStack(alignment: .leading, spacing: 0) {
            if r.refreshingAccess {
                HStack(spacing:8) {
                    ProgressView().controlSize(.small)
                    Text("Refreshing missing access for this installation…").font(.system(size:13))
                }.padding(.bottom,13)
            } else if r.showRecovery {
                HStack(spacing:12) {
                    Text(r.refreshWarning ?? (r.changedIdentity
                        ? "macOS may still show the previous version as approved. If the switches are on, refresh access for this update."
                        : "If access is already on in System Settings, try Restart & check. If it still fails, refresh access."))
                        .font(.system(size:13)).fixedSize(horizontal:false,vertical:true)
                    Spacer(minLength:0)
                    Button("Refresh access…") { resetSelection = r.missingAccess }
                }.padding(.bottom,13)
            } else {
                Text(r.repairSetup ? "Check your sources and access. Recording stays off until you confirm." : "Choose what to collect. New writing can include unsent drafts.")
                    .foregroundStyle(quiet).font(.system(size: 13)).padding(.bottom, 15)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if r.policy.hasAgents {
                        replyPicker
                        Divider().padding(.vertical,12)
                    }
                    HStack {
                        heading("Sources")
                        Spacer()
                        Button(anyMissing ? "Select all" : "Clear all") { setAll(anyMissing) }
                            .font(.system(size: 12)).buttonStyle(.plain)
                        Menu {
                            Button("Add app…") { chooseApp() }
                            Button("Add site…") { site = ""; addingSite = true }
                        } label: { Label("Add", systemImage: "plus") }
                        .menuStyle(.borderlessButton).fixedSize()
                        .popover(isPresented: $addingSite) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Add a writing site").font(.headline)
                                Text("Only editable fields on this HTTPS host will be eligible.").font(.caption)
                                TextField("editor.example.org", text: $site).frame(width: 290)
                                HStack {
                                    Button("Cancel") { addingSite = false }
                                    Spacer()
                                    Button("Add site") {
                                        r.policy.domains.insert(site.lowercased())
                                        addingSite = false
                                    }.disabled(!Policy.allowedSite(site.lowercased()) || ["app.slack.com","docs.google.com"].contains(site.lowercased()))
                                }
                            }.padding(18)
                        }
                    }.padding(.bottom, 11)
                    LazyVGrid(columns: [GridItem(.flexible(),alignment:.leading), GridItem(.flexible(),alignment:.leading), GridItem(.flexible(),alignment:.leading)], alignment:.leading, spacing: 11) {
                        appToggle("com.tinyspeck.slackmacgap")
                        sourceToggle("Slack web", .slackWeb, $r.policy.slackWeb)
                        sourceToggle("Google Docs", .docs, $r.policy.docs)
                        appToggle("com.openai.codex")
                        ForEach(Tool.allCases, id: \.self) { tool in
                            sourceToggle(tool.rawValue, .tool(tool), Binding(get: { r.policy.tools.contains(tool) }, set: {
                                if $0 { r.policy.tools.insert(tool) } else { r.policy.tools.remove(tool) }
                            }))
                        }
                        ForEach(Policy.defaults.merging(r.policy.apps) { _, new in new }.keys.filter { !["com.openai.codex","com.tinyspeck.slackmacgap"].contains($0) }.sorted(), id: \.self) { key in
                            appToggle(key)
                        }
                        ForEach(r.policy.domains.sorted(), id: \.self) { host in
                            sourceToggle(host, .site(host), Binding(get: { r.policy.domains.contains(host) }, set: { if !$0 { r.policy.domains.remove(host) } })).lineLimit(1).help(host)
                        }
                    }.toggleStyle(CheckStyle())
                    if r.policy.chats && !r.policy.collectReplies {
                        Text(r.policy.tools.contains(.codex) ? "Capture desktop drafts and new user prompts from local Codex sessions." : "Capture drafts in the Codex desktop app.")
                            .font(.system(size:12)).foregroundStyle(quiet).padding(.top,9)
                    } else if !r.policy.chats && r.policy.tools.contains(.codex) {
                        Text("Select Codex chats to capture desktop chat messages.").font(.system(size:12)).foregroundStyle(quiet).padding(.top,9)
                    }
                    if r.policy.docs {
                        Toggle("Read the Google Docs canvas with on-device OCR",isOn:$r.policy.vision)
                            .toggleStyle(CheckStyle()).padding(.top,11)
                    }
                    Toggle("Safari and voice transcripts",isOn:Binding(
                        get:{ r.policy.manualAudio == true },set:{ r.policy.manualAudio = $0 ? true : nil }))
                        .toggleStyle(CheckStyle()).padding(.top,11)
                    Text("Start each session manually. Audio stays off until you confirm.")
                        .foregroundStyle(quiet).font(.system(size:12)).padding(.leading,21).padding(.top,3)
                    permissions
                    Divider().padding(.vertical, 13)
                    VStack(alignment: .leading, spacing: 9) {
                        Toggle("Open at login until the project ends", isOn: $r.openAtLogin)
                        if r.policy.vision && r.policy.docs {
                            Toggle("Include labeled Google Docs estimates in the export", isOn: $r.includeEstimates)
                                .help("Estimates may include other people’s edits. You can exclude them in Review.")
                        }
                    }.toggleStyle(CheckStyle())
                    if r.policy.vision && r.policy.docs && r.includeEstimates {
                        Text("Estimates can include a collaborator’s edits.").foregroundStyle(quiet).font(.system(size: 12)).padding(.leading, 21).padding(.top, 4)
                    }
                }.padding(.trailing, 6).padding(.vertical, 12)
            }
        }
    }
    private var anyMissing: Bool {
        !r.policy.docs || !r.policy.slackWeb || r.policy.manualAudio != true || !r.policy.tools.isSuperset(of: Tool.allCases) ||
            !Set(r.policy.apps.keys).isSuperset(of: Policy.defaults.keys)
    }
    private func setAll(_ on: Bool) {
        if on {
            r.policy.apps.merge(Policy.defaults) { current,_ in current }
            r.policy.tools = Set(Tool.allCases)
        } else {
            r.policy.agentReplies = nil
            r.policy.visibleChatGPT = nil
            r.policy.earlierChatGPT = nil
            r.policy.apps.removeAll()
            r.policy.domains.removeAll()
            r.policy.tools.removeAll()
        }
        r.policy.docs = on; r.policy.slackWeb = on
        r.policy.manualAudio = on ? true : nil
        r.refreshPermissions()
    }
    func sourceToggle(_ label: String, _ key: SourceKey, _ selected: Binding<Bool>) -> some View {
        Toggle(isOn:selected) {
            VStack(alignment:.leading,spacing:2) {
                Text(label).lineLimit(1)
                if selected.wrappedValue {
                    Text(r.checkLabel(key) ?? "Checking…")
                        .foregroundStyle(quiet).font(.system(size:11)).lineLimit(1).minimumScaleFactor(0.85)
                }
            }
        }
    }
    func appToggle(_ key: String) -> some View {
        let label = Policy.defaults[key] ?? r.policy.apps[key] ?? key
        return sourceToggle(label, .app(key), Binding(get: { r.policy.apps[key] != nil }, set: { r.policy.apps[key] = $0 ? label : nil }))
            .lineLimit(1).help(key)
    }
    var project: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let project = r.project {
                Text("Started " + project.created.formatted(date: .long, time: .shortened)).font(.system(size: 12)).foregroundStyle(quiet)
            }
            Divider().padding(.top, 16)
            Spacer()
            VStack(alignment: .leading, spacing: 6) {
                if r.mode == .finished {
                    Label("Project complete", systemImage: "checkmark.circle").font(.system(size: 24, weight: .medium))
                    Text(r.notice ?? "Recording has ended. Your local copy is still available.").foregroundStyle(quiet)
                } else {
                    Text("\(r.reviewRecords.count) \(r.reviewRecords.count == 1 ? "record" : "records") saved").font(.system(size: 28, weight: .medium)).tracking(-0.6)
                    Text(r.status).foregroundStyle(quiet)
                }
            }.padding(.vertical, 18)
            Spacer()
            if r.mode != .finished {
                heading("Sources").padding(.bottom, 7)
                Text(r.sourceSummary).font(.system(size: 13)).foregroundStyle(quiet).lineLimit(3)
                if !r.entries.isEmpty {
                    Text(r.savedSummary).font(.system(size:12)).foregroundStyle(quiet).lineLimit(3).padding(.top,6)
                }
                if let hook = r.codexHookNote, r.policy.readChatGPT {
                    Text(hook).font(.system(size:12)).foregroundStyle(quiet).padding(.top,6)
                }
                if let note = r.lastDesktopNote, r.policy.collectReplies {
                    Text(note).font(.system(size:12)).foregroundStyle(quiet).padding(.top,6)
                }
                if r.live && !r.connected.isSuperset(of:r.policy.tools) {
                    let missing = Tool.allCases.filter { r.policy.tools.contains($0) && !r.connected.contains($0) }.map(\.rawValue).joined(separator: ", ")
                    Text("Waiting for local history from \(missing).").foregroundStyle(quiet).font(.system(size: 12)).padding(.top, 6)
                }
                if r.policy.docs && !r.policy.vision {
                    Text("Docs canvas capture is off. Enable OCR in Configure.").foregroundStyle(.orange).font(.system(size:12)).padding(.top,6)
                }
                if r.partial {
                    Text(!r.access ? "App and web fields need Accessibility." : r.docsCheck.failed ? "Google Docs check failed. Retry in Configure." : "Google Docs estimates need Screen Recording.")
                        .font(.system(size: 12)).foregroundStyle(.orange).padding(.top, 6)
                }
                Divider().padding(.vertical, 15)
                if r.policy.manualAudio == true && r.audio == nil {
                    HStack(spacing:12) {
                        Button { r.showingAudioSetup = true } label: {
                            Label("Transcribe audio…",systemImage:"waveform")
                        }.disabled(!r.canTranscribe)
                        Text(r.audioStatus ?? (r.live ? "Safari, Google Meet or a voice note" : "Resume the project to transcribe."))
                            .font(.system(size:12)).foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                    }
                } else {
                    Text(r.audio != nil ? "Finish transcription to keep the last words. Pause discards pending audio." :
                         r.live ? "Use the menu bar to pause or export. Enable transcripts in Configure." : "No new records will be saved until you resume.")
                        .font(.system(size: 12)).foregroundStyle(quiet)
                }
            }
            HStack {
                Button("Review records") { r.reviewingTranscripts = false; r.reviewing = true }.disabled(r.entries.isEmpty)
                if r.policy.readEarlierChatGPT || r.entries.contains(where:{ $0.method.isReply }) {
                    Button("Agent transcripts") { r.reviewingTranscripts = true; r.reviewing = true }
                }
                Spacer()
                if r.mode != .finished {
                    if r.policy.chats && !r.policy.readEarlierChatGPT && !r.entries.contains(where:{ $0.method.isReply }) {
                        Text(r.policy.readChatGPT ? "ChatGPT desktop replies · On" : "ChatGPT desktop replies · Off")
                            .font(.system(size:12,weight:.medium)).foregroundStyle(ink)
                    }
                    Button("Configure…") { r.configure() }.help("Pause and edit project settings")
                }
            }.padding(.vertical, 15)
        }
    }
    @ViewBuilder var footer: some View {
        HStack(spacing: 12) {
            if settingUp {
                if r.project != nil {
                    Button("Cancel") { r.cancelSetup() }
                    if r.setupMissing, let hint = r.grantHint {
                        Text(hint).font(.system(size:11)).foregroundStyle(quiet).fixedSize(horizontal: false,vertical: true)
                    }
                } else {
                    Text(!r.policy.canStart ? "Choose at least one source." : !r.mayStart ? (r.grantHint ?? "Recording is unavailable.") : "Export from the menu bar when done.")
                        .font(.system(size:12)).foregroundStyle(quiet)
                }
                Spacer()
                Button(startLabel) {
                    r.confirmSetup()
                    if r.live && r.loginWarning == nil && r.policy.manualAudio != true { dismissWindow(id: "writing") }
                }.buttonStyle(MainButtonStyle()).disabled(!r.mayStart).opacity(r.mayStart ? 1 : 0.48)
            } else if r.mode == .finished {
                Button("Export again…") { r.export() }.disabled(!r.canExport)
                Spacer()
                Button("New project") { r.configure() }.buttonStyle(MainButtonStyle())
            } else {
                Button(r.live ? "Pause" : "Resume") { if r.live { r.pause() } else { r.start() } }
                    .disabled(r.interrupted)
                if r.mode != .stopped { Button("Stop") { r.stop() } }
                Spacer()
                Button("Export project…") { r.export() }.buttonStyle(MainButtonStyle()).disabled(!r.canExport)
            }
        }
    }
    func chooseApp() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.applicationBundle]; p.allowsMultipleSelection = false
        p.directoryURL = URL(fileURLWithPath: "/Applications")
        guard p.runModal() == .OK, let url = p.url else { return }
        guard let id = Bundle(url: url)?.bundleIdentifier, Guard.allowedApp(id), !Policy.browsers.contains(id) else {
            r.error = "This app is excluded. For a browser, add a specific writing site."
            return
        }
        if !r.live { r.policy.apps[id] = url.deletingPathExtension().lastPathComponent }
    }
    private func removeButton(_ id: UUID) -> some View {
        Button { deletion = id } label: { Image(systemName:"trash") }
            .buttonStyle(.plain).foregroundStyle(quiet).help("Remove this observation")
            .accessibilityLabel("Remove this observation")
    }
    private func time(_ date: Date) -> String {
        date.formatted(date:.omitted,time:.standard)
    }
    private func original(_ entry: Entry) -> some View {
        HStack(alignment:.top,spacing:9) {
            Toggle("",isOn:Binding(get:{ !r.excluded.contains(entry.id) },set:{ r.setIncluded(entry.id,$0) }))
                .toggleStyle(CheckStyle()).accessibilityLabel("Include fragment")
            Text(time(entry.updatedAt)).foregroundStyle(quiet).monospacedDigit()
            ForEach(entry.fragments.indices,id:\.self) { i in
                Text(verbatim:entry.fragments[i]).font(.system(size:12,design:.monospaced))
                    .textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
            }
            Spacer()
            removeButton(entry.id)
        }.font(.system(size:11)).padding(.vertical,3)
    }
    private func recordRow(_ record: WritingRecord) -> some View {
        let total = record.observations.count
        let selected = record.observations.filter(r.isIncluded).count
        let anchorExcluded = record.first.history.map { r.excluded.contains($0.before) } ?? false
        let parentExcluded = anchorExcluded || (record.first.replyTo.map(r.excluded.contains) ?? false)
        let uncertain = record.kind == .estimate || record.kind == .speech || record.kind == .fragments || record.first.method == .visibleResponse
        return HStack(alignment:.top,spacing:11) {
            Button {
                r.setIncluded(record,selected != total)
            } label: {
                Image(systemName:selected == 0 ? "square" : selected == total ? "checkmark.square.fill" : "minus.square.fill")
                    .font(.system(size:14,weight:.medium)).foregroundStyle(selected == 0 ? quiet : ink)
            }.buttonStyle(.plain).disabled(parentExcluded)
                .help(parentExcluded ? "Include the prompt first" : "Include in export")
                .accessibilityLabel("Include record").accessibilityValue("\(selected) of \(total)")
            VStack(alignment:.leading,spacing:7) {
                HStack(spacing:9) {
                    Text(record.source).fontWeight(.semibold)
                    Text(record.first.history != nil ? record.label : record.turnId == record.id ? "Prompt" :
                         record.first.method == .visibleResponse && record.source == Policy.chatName ? "ChatGPT reply" : record.label)
                        .foregroundStyle(uncertain ? Color.orange : quiet)
                    Spacer()
                    if let history = record.first.history {
                        Text(history.sentAt?.formatted(date:.abbreviated,time:.shortened) ?? "Earlier context").foregroundStyle(quiet)
                    } else {
                        Text(record.updatedAt.formatted(date:.abbreviated,time:record.kind == .speech ? .standard : .shortened)).foregroundStyle(quiet)
                    }
                }.font(.system(size:12))
                if record.first.userAttached == true {
                    Text("Added in review").font(.caption).foregroundStyle(.secondary)
                } else if record.observations.count == 1 && r.allowsReviewReply(record.first) {
                    HStack(spacing:10) {
                        if let status = r.pendingChatStatus(record.id) {
                            Text("ChatGPT · " + status).font(.caption).foregroundStyle(.secondary)
                        }
                        DDAddReply(recorder:r,prompt:record.first)
                    }
                }
                if parentExcluded {
                    Text(anchorExcluded ? "Excluded with the recorded exchange" : "Excluded with its prompt")
                        .font(.system(size:11)).foregroundStyle(quiet).lineLimit(1)
                }
                if let recovered = record.first.recoveredUpdates {
                    Toggle("Include updates recovered from chat history",isOn:Binding(
                        get:{ !r.excluded.contains(recovered.id) },set:{ r.setIncluded(recovered.id,$0) }))
                        .toggleStyle(CheckStyle()).font(.caption).disabled(selected == 0)
                }
                if let updates = record.first.allUpdates {
                    ForEach(updates.indices,id:\.self) { index in
                        let recovered = record.first.recoveredUpdates != nil && record.first.progressMessages?.contains(updates[index]) != true
                        Text("Update \(index+1)" + (recovered ? " · From chat history" : "")).font(.caption).foregroundStyle(quiet)
                        Text(verbatim:updates[index]).textSelection(.enabled)
                            .fixedSize(horizontal:false,vertical:true).foregroundStyle(selected > 0 ? ink : quiet)
                    }
                    Text("Final answer").font(.caption).foregroundStyle(quiet)
                }
                Text(verbatim:record.preview).textSelection(.enabled)
                    .fixedSize(horizontal:false,vertical:true)
                    .foregroundStyle(selected > 0 ? ink : quiet)
                if let preview = r.pendingChatPreview(record.id) {
                    Text("ChatGPT reply · Live preview").font(.caption).foregroundStyle(quiet)
                    Text(verbatim:preview).textSelection(.enabled).foregroundStyle(ink)
                        .fixedSize(horizontal:false,vertical:true)
                }
                if total > 1 {
                    DisclosureGroup {
                        VStack(alignment:.leading,spacing:0) {
                            Text("… marks an unknown gap. Adjacent pieces may be from different messages.")
                                .foregroundStyle(quiet).padding(.vertical,5)
                            ForEach(record.observations) { entry in original(entry) }
                        }
                    } label: {
                        Text(record.detail + (selected < total ? " · \(selected) included" : ""))
                            .foregroundStyle(quiet)
                    }.font(.system(size:11))
                } else {
                    Text(record.detail).font(.system(size:11)).foregroundStyle(quiet)
                }
            }
            if total == 1 { removeButton(record.id) }
        }.padding(.vertical,13).padding(.trailing,6)
    }
    @ViewBuilder private func earlierMessages(_ chat: WritingRecord.Transcript? = nil) -> some View {
        let rows = chat?.turns.flatMap { $0.records.map(\.first) } ?? r.entries
        let prior = rows.filter { $0.history != nil }
        let recovered = rows.filter { $0.recoveredUpdates != nil }
        if !prior.isEmpty || !recovered.isEmpty || r.policy.readEarlierChatGPT {
            VStack(alignment:.leading,spacing:7) {
                HStack {
                    Text(chat != nil && chat?.id != .unlinked ? "Earlier messages in this chat" : "Earlier ChatGPT messages").fontWeight(.medium)
                    Spacer()
                    if r.policy.readEarlierChatGPT && r.live {
                        if r.importingHistory { ProgressView().controlSize(.small) }
                        Button("Read ChatGPT export…") { r.chooseChatExport() }.disabled(r.importingHistory || r.pagingChat != nil)
                    }
                }
                if !prior.isEmpty || !recovered.isEmpty {
                    let ids = Set(prior.map(\.id) + recovered.compactMap { $0.recoveredUpdates?.id })
                    let active = recovered.filter(r.isIncluded).compactMap { $0.recoveredUpdates?.id }.filter { !r.excluded.contains($0) }.count
                    HStack {
                        Text("\(prior.filter(r.isIncluded).count + active) of \(ids.count) selected").foregroundStyle(quiet)
                        Spacer()
                        Button("Include earlier messages") { r.select(r.excluded.subtracting(ids)) }
                        Button("Exclude") { r.select(r.excluded.union(ids)) }
                    }
                }
                if let note = r.historyNote { Text(note).foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true) }
                if r.policy.readEarlierChatGPT && r.live {
                    Text("For longer chats, scroll up in ChatGPT a few turns at a time. A local export can fill gaps.")
                        .foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
                }
            }.font(.system(size:12)).controlSize(.small).padding(.vertical,10)
            Divider()
        }
    }
    private func turnRow(_ group: WritingRecord.ReviewGroup) -> some View {
        VStack(alignment:.leading,spacing:0) {
            ForEach(group.records) { record in
                if record.first.replyTo != nil { Divider().padding(.leading,28) }
                recordRow(record)
            }
        }
        .padding(.leading,group.records.count > 1 ? 10 : 0)
        .overlay(alignment:.leading) {
            if group.records.count > 1 {
                Capsule().fill(Color.accentColor.opacity(0.6)).frame(width:3).padding(.vertical,12)
            }
        }
    }
    @ViewBuilder private var transcriptReview: some View {
        let transcripts = r.transcripts
        let selected = transcripts.first(where:{ $0.id == chosenTranscript }) ?? transcripts.first
        if let chat = selected {
            HStack {
                Picker("Conversation",selection:Binding(get:{ chat.id },set:{ chosenTranscript = $0 })) {
                    ForEach(transcripts) { item in
                        Text(verbatim:item.label).lineLimit(1).tag(item.id)
                    }
                }.labelsHidden().lineLimit(1).frame(maxWidth:.infinity,alignment:.leading).disabled(r.pagingChat != nil)
                Text("\(chat.turns.count) prompts · \(chat.replyCount) replies").font(.callout).foregroundStyle(quiet)
            }.padding(.vertical,7)
            if case let .chat(id) = chat.id, r.live, r.policy.readEarlierChatGPT {
                HStack {
                    if r.pagingChat != nil {
                        Button("Cancel scan") { r.cancelOlderPages() }
                    } else {
                        Button("Load older pages") { r.requestOlderPages(id) }.disabled(r.importingHistory)
                    }
                    Text("Scrolls this chat upward when you switch back to ChatGPT.")
                        .foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
                }.font(.callout).controlSize(.small).padding(.bottom,6)
            }
        }
        ScrollView {
            LazyVStack(alignment:.leading,spacing:0) {
                earlierMessages(selected)
                if let chat = selected {
                    if chat.id == .unlinked {
                        Text("These pairs haven't been linked to a conversation. They may be from different chats.")
                            .font(.callout).foregroundStyle(quiet).padding(.vertical,8)
                    }
                    ForEach(chat.turns) { group in
                        turnRow(group)
                        Divider()
                    }
                } else {
                    Text("No matched replies yet. Open a recorded chat in ChatGPT or read its local export.")
                        .foregroundStyle(quiet).padding(.vertical,14)
                }
            }
        }.id(selected?.id)
    }
    @ViewBuilder var review: some View {
        if r.entries.isEmpty {
            VStack(spacing:9) {
                Image(systemName:"text.cursor").font(.system(size:28)).foregroundStyle(quiet)
                Text("No writing yet").font(.headline)
                Text("New edits will appear here after a brief pause.").foregroundStyle(quiet)
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        } else {
            ScrollView {
                LazyVStack(alignment:.leading,spacing:0) {
                    earlierMessages()
                    if r.entries.contains(where:{ $0.method == .speech }) {
                        let ids = Set(r.entries.filter { $0.method == .speech }.map(\.id))
                        HStack {
                            Text("\(ids.subtracting(r.excluded).count) of \(ids.count) transcript segments selected")
                                .foregroundStyle(quiet)
                            Spacer()
                            Button("Include transcripts") { r.select(r.excluded.subtracting(ids)) }
                            Button("Exclude") { r.select(r.excluded.union(ids)) }
                        }.controlSize(.small).font(.system(size:12)).padding(.top,10)
                    }
                    HStack {
                        Text("Check for private details.").foregroundStyle(quiet)
                        Spacer()
                        Button("Select all") { r.select([]) }
                        if r.entries.contains(where:{ $0.method.isReply }) {
                            Button("Exclude replies") { r.select(r.excluded.union(r.entries.filter { $0.method.isReply }.map(\.id))) }
                        }
                        if r.entries.contains(where:{ $0.method == .docs }) {
                            Button("Exclude estimates") { r.select(r.excluded.union(r.entries.filter { $0.method == .docs }.map(\.id))) }
                        }
                    }.controlSize(.small).font(.system(size:12)).padding(.vertical,12)
                    ForEach(r.reviewGroups) { group in
                        Divider()
                        turnRow(group)
                    }
                }
            }
        }
    }
}

@MainActor private struct DDAddReply: View {
    @ObservedObject var recorder: Recorder
    let prompt: Entry
    @State private var open = false
    @State private var value = ""
    @State private var failure: String?

    var body: some View {
        Button("Add reply…") { open = true }
            .font(.system(size:12))
            .buttonStyle(.link)
            .sheet(isPresented:$open,onDismiss:{ value = ""; failure = nil }) {
                VStack(alignment:.leading,spacing:12) {
                    Text("Add ChatGPT reply").font(.title2.weight(.medium))
                    Text(verbatim:String(prompt.text.prefix(240))).lineLimit(4).foregroundStyle(.secondary)
                    Text("Paste the answer for this prompt. Write will mark it as added in review.")
                    TextEditor(text:$value).font(.body).frame(minHeight:170)
                        .accessibilityLabel("Reply text")
                        .overlay(RoundedRectangle(cornerRadius:6).stroke(.secondary.opacity(0.4)))
                    if let failure { Text(failure).foregroundStyle(.orange).font(.callout) }
                    HStack {
                        Button("Cancel") { open = false }.keyboardShortcut(.cancelAction)
                        Spacer()
                        Button("Save reply") {
                            failure = recorder.attachReviewReply(value,to:prompt)
                            if failure == nil { open = false }
                        }.keyboardShortcut(.defaultAction)
                            .disabled(value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                    }
                }.frame(width:470).padding(22)
            }
    }
}

struct AudioSetup: View {
    @ObservedObject var r: Recorder
    @State private var mode = AudioMode.safari
    @State private var consent = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            Label("Transcribe audio",systemImage:"waveform").font(.title2.weight(.semibold))
            Picker("Source",selection:$mode) {
                ForEach(AudioMode.allCases,id:\.self) { source in Text(source.rawValue).tag(source) }
            }.labelsHidden().pickerStyle(.segmented).onChange(of:mode) { _,_ in consent = false }
            VStack(alignment:.leading,spacing:9) {
                if mode.usesSafari {
                    Label("All audible Safari tabs and windows",systemImage:"safari").fontWeight(.medium)
                    Text("Mute every other tab first. macOS may ask for Screen & System Audio Recording. This session takes audio only.")
                }
                switch mode {
                case .safari:
                    Text("The microphone stays off. Finish manually when playback ends.")
                case .meet:
                    Label("Default microphone and Safari on separate tracks",systemImage:"mic").fontWeight(.medium)
                    Text("Join the call first and keep Meet selected in Safari. DiffData checks English mute and leave controls via Accessibility. Mute detection can lag. Use headphones and finish before a private conversation.")
                case .voice:
                    Label("Default microphone only",systemImage:"mic").fontWeight(.medium)
                    Text("For personal dictation. This records nearby voices independently of any call’s mute button. Use Google Meet mode for calls.")
                }
            }.fixedSize(horizontal:false,vertical:true)
            Divider()
            Text(LocalSpeech.whisper == nil ? "English · Apple Speech on this Mac" : "English · Whisper on this Mac")
                .fontWeight(.medium)
            Text("Only text and timing are kept. Transcripts start excluded from export. Include them in Review records after checking for mistakes and private details.")
                .foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
            Toggle("I have permission to transcribe this audio and everyone on the call agrees.",
                   isOn:$consent).fixedSize(horizontal:false,vertical:true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start transcription") { r.startAudio(mode,consent:consent) }
                    .keyboardShortcut(.defaultAction).disabled(!consent || !r.canTranscribe)
            }
        }.padding(24).frame(width:500)
    }
}

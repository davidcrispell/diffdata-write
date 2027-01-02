import AppKit
import SwiftUI
import UniformTypeIdentifiers

private let ink = Color.primary
private let quiet = Color.secondary
private let green = Color(red: 0.10, green: 0.62, blue: 0.37)

extension SourceKey {
    // Keep reliability labels out of saved policies, connection checks and exports.
    func experimentalCaption(offersOCR: Bool) -> String? {
        switch self {
        case .docs where offersOCR: return "Experimental OCR"
        case .app(Policy.notesID), .app(Policy.pagesID), .app(Policy.textEditID): return "Experimental"
        default: return nil
        }
    }
}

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
    @State private var accessScroll = 0
    @State private var hoveringSetup = false
    @State private var resetSelection: [PermissionPlan.Step]?

    @Environment(\.dismissWindow) private var dismissWindow
    private var settingUp: Bool { r.configuring }
    private var newProject: Bool { r.project == nil || r.mode == .finished }
    private var startLabel: String {
        if r.setupFile == nil && !r.repairSetup && newProject && r.promptsOnlyNow && r.policy.needsAccess && !r.policy.tools.isEmpty {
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
                        Label("Transcribing · " + audio.title,systemImage:"waveform.circle.fill").foregroundStyle(.red).fontWeight(.medium)
                        Spacer()
                        Button(audio.finishing ? "Finishing…" : "Finish transcription") { r.finishAudio() }.disabled(audio.finishing)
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
                    let count = r.reviewRecords.count
                    Text("\(count) \(count == 1 ? "record" : "records")  ·  \(r.included.count) of \(r.entries.count) selected").foregroundStyle(quiet)
                }.padding(.vertical, 12)
                if r.hasAgentReview {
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
        .disabled(r.restarting || r.refreshingAccess || r.requesting)
        .sheet(isPresented:$r.showingSharedSetup) { SharedSetup(r:r) }
        .sheet(isPresented:$r.showingAudioSetup) { AudioSetup(r:r) }
        .onChange(of:r.policy) { _,_ in r.sourceSelectionChanged() }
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
    private func permissionLabel(_ kind: SetupAccess.Kind) -> (String,String) {
        let audio = r.policy.manualAudio == true
        let preparation: AudioMode = r.policy.callApps.isEmpty ? r.audioPreparation : .meet
        let meet = audio && preparation == .meet
        let playback = audio && preparation.usesApp
        switch kind {
        case .accessibility:
            let fields = r.policy.needsAccess
            let purpose = fields && meet ? "Read selected writing fields and check mute and leave controls." :
                meet ? "Check call mute and leave controls." :
                r.policy.readChatGPT || (r.policy.collectReplies && r.policy.claudeDesktop)
                    ? "Read selected writing fields and match visible replies." : "Read edits in selected app and web fields."
            return (r.accessibilityName,purpose)
        case .screen:
            let purpose = playback && r.policy.needsScreen ? "Read the Docs canvas and transcribe the selected app’s audio." :
                playback ? "Transcribe the selected app, including its other audible tabs." : "Read the Google Docs canvas with on-device OCR."
            return (playback ? "Screen & System Audio Recording" : "Screen Recording",purpose)
        case .microphone:
            return ("Microphone",meet ? "Transcribe the default microphone while unmuted." : "Transcribe your voice during a mic session.")
        case .speech:
            return ("Speech Recognition","Use on-device Apple Speech for English transcripts.")
        }
    }

    private func grant(_ kind: SetupAccess.Kind) -> some View {
        let (name,purpose) = permissionLabel(kind)
        let state = r.accessState(kind)
        return HStack(spacing:10) {
            VStack(alignment:.leading,spacing:2) {
                Text(name).fontWeight(.medium)
                Text(purpose).font(.system(size:12)).foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
            }
            Spacer()
            if state == .available {
                Label("Allowed",systemImage:"checkmark").font(.system(size:12)).foregroundStyle(green)
            } else if state == .restricted {
                Text("Restricted").font(.system(size:12)).foregroundStyle(.orange)
            } else if r.requesting && r.permissionQueue.first == kind {
                ProgressView().controlSize(.small)
            } else {
                let retry = state == .denied || r.alreadyAsked(kind)
                if !r.diagnosticMode, r.showRecovery, let step = PermissionPlan.Step(rawValue:kind.rawValue) {
                    Button("Repair…") { resetSelection = [step] }
                        .accessibilityLabel("Repair " + name)
                }
                Button(retry ? "Open Settings…" : "Allow…") {
                    r.requestPermission(kind)
                }.accessibilityLabel((retry ? "Open Settings for " : "Allow ") + name)
            }
        }.padding(.vertical,6)
    }
    @ViewBuilder private var permissions: some View {
        if !r.accessChecklist.isEmpty {
            Divider().padding(.vertical, 13)
            HStack {
                heading("Permissions")
                Spacer()
                if !r.diagnosticMode {
                    Text(r.pendingAccess.isEmpty ? "All set" : "\(r.accessChecklist.count-r.pendingAccess.count) of \(r.accessChecklist.count) allowed")
                        .foregroundStyle(r.pendingAccess.isEmpty ? green : quiet).font(.caption)
                }
            }.padding(.bottom,4)
            if r.policy.manualAudio == true && r.policy.callApps.isEmpty {
                Text("You can grant audio access later when you start transcription.")
                    .font(.caption).foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true).padding(.bottom,4)
            }
            ForEach(r.accessChecklist,id:\.self) { kind in grant(kind) }
            if let next = r.permissionQueue.first {
                Text("Allow \(permissionLabel(next).0) in macOS, then return here to continue.")
                    .font(.callout).foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true).padding(.vertical,5)
            }
            if !r.access && !r.screens && r.accessChecklist.contains(.screen) &&
                r.accessChecklist.contains(.accessibility) && !r.alreadyAsked(.screen) {
                Text("Screen access is requested after \(r.accessibilityName). Return here after approval, or choose Allow beside screen access to request it now.")
                    .font(.caption).foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true).padding(.vertical,4)
            }
            if r.policy.needsScreen && r.screens && r.access && r.docsCheck != .ready && r.docsCheck != .idle {
                HStack {
                    if r.docsCheck.failed {
                        Text(r.docsCheck.label).foregroundStyle(.orange)
                        Spacer()
                        Button("Retry test") { r.retryDocsTest() }
                        Button("Restart & check") { r.restartForPermissions() }
                    } else {
                        ProgressView().controlSize(.small)
                        Text(r.diagnosticMode ? "Checking Docs capture…" : "Checking Docs capture. Other sources are ready to start.")
                            .foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
                    }
                }.font(.system(size:12)).controlSize(.small).padding(.vertical,4)
            }
            if r.showRecovery {
                VStack(alignment:.leading,spacing:6) {
                    Text("If Write is already enabled, try Restart & check, then Repair for that permission. If it’s missing, drag this copy from Finder into the list or use +.")
                        .font(.system(size:12)).fixedSize(horizontal:false,vertical:true)
                    HStack(spacing:14) {
                        Button("Show app in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                        }.help(Bundle.main.bundlePath)
                        Button("Restart & check") { r.restartForPermissions() }
                        if !r.diagnosticMode && r.missingAccess.count > 1 {
                            Button("Repair both…") { resetSelection = r.missingAccess }
                        }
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
                    if settingUp, let sharedSource = SharedSource(rawValue:source.rawValue) {
                        SharedViewCheck(source:sharedSource,policy:source.policy,ready:r.access && (source != .docs || r.screens))
                            .id(source).padding(.top,10)
                    }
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
                ? "Save public updates and replies from selected coding sessions and open Claude chats."
                : "Save public updates and replies from selected local coding sessions."
            return policy.chats ? "Visible ChatGPT replies are off. " + sources : sources
        case .withChatGPT:
            return "Save prompts, visible progress and final answers. CLIs work in any folder. Desktop drafts are saved when the input clears, including by deletion."
        }
    }
    @ViewBuilder private var historyOption: some View {
        if r.policy.readChatGPT && r.setupFile?.focus != true {
            Toggle("Collect earlier messages in recorded ChatGPT chats",isOn:Binding(
                    get:{ r.policy.readEarlierChatGPT },set:{ r.policy.earlierChatGPT = $0 ? true : nil }))
                    .toggleStyle(CheckStyle()).foregroundStyle(ink).padding(.top,3)
            Text("When you open a chat, Write checks for a recorded exchange and reads the available conversation. Messages from before recording and during pauses may be included. History starts excluded from export.")
                    .padding(.leading,21).fixedSize(horizontal:false,vertical:true)
        }
    }

    private var groupedAgents: Bool { r.setupFile?.allows(.codingAgents) ?? true }
    private var codingAgents: some View {
        VStack(alignment:.leading,spacing:5) {
            Toggle("Coding agent transcripts",isOn:Binding(
                get:{ r.policy.allCodingAgents },set:r.selectCodingAgents))
                .toggleStyle(CheckStyle()).disabled(!r.canChooseCodingAgents)
            VStack(alignment:.leading,spacing:4) {
                Text("Claude Code, Codex CLI, Claude desktop and Codex desktop. Includes ordinary chats, prompts, progress and replies. Write keeps the last full desktop draft when the input clears, even if you deleted it.")
                if r.policy.hasAgents && !r.policy.allCodingAgents {
                    let clients = r.policy.tools.map(\.rawValue).sorted() +
                        (r.policy.claudeDesktop ? ["Claude desktop"] : []) +
                        (r.policy.chats ? ["Codex desktop"] : [])
                    Text("Still selected from your previous setup — \(clients.joined(separator:", ")). \(r.policy.collectReplies ? "Replies enabled for selected clients." : "Replies are off.")")
                    Button("Clear previous selection") { r.selectCodingAgents(false) }.buttonStyle(.link)
                }
                if r.policy.readChatGPT && r.setupFile?.focus != true {
                    DisclosureGroup(r.policy.readEarlierChatGPT ? "Earlier ChatGPT history · On" : "Earlier ChatGPT history · Off") {
                        historyOption
                    }
                }
            }.font(.system(size:12)).foregroundStyle(quiet)
                .fixedSize(horizontal:false,vertical:true).padding(.leading,21)
        }.padding(.bottom,12)
    }

    private var replyPicker: some View {
        VStack(alignment:.leading,spacing:7) {
            heading("Agent replies")
            Picker("Agent replies",selection:$r.policy.replyScope) {
                ForEach(r.policy.replyScopes.filter { $0 != .withChatGPT || offered?.readChatGPT != false },id:\.self) { scope in
                    Text(replyLabel(scope)).tag(scope)
                }
            }.pickerStyle(.segmented).labelsHidden()
            Text(replyDetail).fixedSize(horizontal:false,vertical:true)
            historyOption
            if r.policy.collectReplies {
                Text("Replies can contain private code or data. Review them before export.")
                    .fixedSize(horizontal:false,vertical:true)
            } else if r.activeProject && r.entries.contains(where:{ $0.method.isReply }) {
                Text("Previously saved replies stay in this project. Use Review writing to exclude them from export.")
                    .fixedSize(horizontal:false,vertical:true)
            }
        }.font(.system(size:12)).foregroundStyle(quiet)
    }
    private func chooseSetup() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.title = "Import setup"
        panel.prompt = "Import"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        r.importSetup(url)
    }

    private func shareSetup() {
        let panel = NSSavePanel()
        panel.title = "Save setup file"
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "DiffData-setup.json"
        let name = NSTextField(string:r.setupFile?.name ?? "Research writing")
        name.frame.size.width = 260
        name.placeholderString = "Project name"
        let fields = NSStackView(views:[NSTextField(labelWithString:"Project name"),name])
        fields.spacing = 8
        fields.frame.size = NSSize(width:370,height:34)
        name.widthAnchor.constraint(equalToConstant:245).isActive = true
        panel.accessoryView = fields
        panel.message = "Share the selected sources and reply settings. The file leaves out writing, earlier chat access, login, permissions and export choices."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try r.writeSetup(name:name.stringValue,to:url)
            r.setupMessage = "Saved " + url.lastPathComponent
        } catch {
            r.setupMessage = (error as? SetupFile.Issue)?.errorDescription ?? "Couldn’t save the setup. Choose a writable location."
        }
    }

    private var setupActions: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack(spacing:10) {
                Button { chooseSetup() } label: { Label("Import setup…",systemImage:"square.and.arrow.down") }
                Button { shareSetup() } label: { Label("Save setup…",systemImage:"square.and.arrow.up") }
                    .disabled(!r.policy.canStart)
                Spacer()
                if r.setupFile != nil {
                    Button("Clear setup") { r.clearSetup() }.help("Keep selected sources and show all available options")
                } else {
                    Text("Or drop a JSON file here").font(.caption).foregroundStyle(quiet)
                }
            }.disabled(!r.mayEditSetup)
            if let message = r.setupMessage { Text(verbatim:message).font(.callout).fixedSize(horizontal:false,vertical:true) }
            if let file = r.setupFile {
                Text(verbatim:file.name).font(.headline).lineLimit(2)
                Text(file.focus ? "Evaluation only. New records start excluded from export and expire locally after seven days." :
                    "Uncheck any sources you want to leave out. Writing can include unsent drafts.")
                    .foregroundStyle(quiet).font(.callout).fixedSize(horizontal:false,vertical:true)
                if r.activeProject && !r.entries.isEmpty {
                    Text("Existing records and export selections stay in this project.").font(.caption).foregroundStyle(quiet)
                }
            } else {
                Text("Choose what to collect. New writing can include unsent drafts.").foregroundStyle(quiet)
            }
            if let warning = r.refreshWarning { Text(warning).font(.callout).foregroundStyle(.orange) }
            else if r.changedIdentity && r.showRecovery {
                Text("If macOS still shows the previous build as approved, use Repair next to the missing permission.").font(.callout).foregroundStyle(quiet)
            }
        }.padding(.bottom,11)
    }

    private var addSource: some View {
        Menu {
            Button("Add app…") { chooseApp() }
            Button("Add site…") { site = ""; addingSite = true }
        } label: { Label("Add",systemImage:"plus") }
        .menuStyle(.borderlessButton).fixedSize()
        .popover(isPresented:$addingSite) {
            VStack(alignment:.leading,spacing:10) {
                Text("Add a writing site").font(.headline)
                Text("Only editable fields on this HTTPS host will be eligible.").font(.caption)
                TextField("editor.example.org",text:$site).frame(width:290)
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
    }

    private var offered: Policy? { r.setupFile?.offered }
    private var appChoices: [String:String] {
        if let offered { return offered.apps }
        return Policy.supportedApps.merging(r.policy.apps) { known,_ in known }
    }

    private func callChoice(_ app: CallApp) -> some View {
        Toggle(app.callName,isOn:Binding(get:{ r.policy.callApps.contains(app) },
            set:{ r.selectCallApp(app,on:$0) })).toggleStyle(CheckStyle())
    }
    private var callOptions: some View {
        VStack(alignment:.leading,spacing:8) {
            Text("Auto-start on joined calls").fontWeight(.medium)
            Text("Choose where to transcribe Google Meet and Microsoft Teams calls. Get everyone’s agreement first. Write doesn’t notify participants.")
                .foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
            Grid(alignment:.leading,horizontalSpacing:24,verticalSpacing:8) {
                GridRow { callChoice(.chrome); callChoice(.safari) }
                GridRow { callChoice(.teamsChrome); callChoice(.teamsSafari) }
            }
            if !r.policy.callApps.isEmpty {
                Text("Keep the call tab selected until transcription starts. If Write loses the English mic and leave controls after a tab switch, return to the call. Mute other tabs because their audio can be included.")
                    .foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
            } else {
                Picker("Prepare access for",selection:Binding(get:{ r.audioPreparation },set:r.prepareAudio)) {
                    ForEach([AudioMode.meet,.safari,.voice],id:\.self) { mode in Text(mode.title).tag(mode) }
                }.pickerStyle(.menu).fixedSize()
                Text("Without a selected app, start sessions manually.").foregroundStyle(quiet)
            }
        }.font(.system(size:12)).padding(.leading,21).padding(.top,7)
    }

    private var sources: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                heading("Sources")
                Spacer()
                Button(anyMissing ? "Select all" : "Clear all") { setAll(anyMissing) }
                    .font(.system(size:12)).buttonStyle(.plain)
                if offered == nil { addSource }
            }.padding(.bottom,11)
            if groupedAgents { codingAgents }
            LazyVGrid(columns:Array(repeating:GridItem(.flexible(),alignment:.leading),count:3),alignment:.leading,spacing:11) {
                if appChoices[Policy.slackID] != nil { appToggle(Policy.slackID) }
                if offered?.slackWeb != false { sourceToggle("Slack web",.slackWeb,$r.policy.slackWeb) }
                if offered?.docs != false {
                    sourceToggle("Google Docs",.docs,Binding(get:{ r.policy.docs },set:{ on in
                        r.policy.docs = on
                        if on { r.policy.vision = offered?.vision ?? true }
                    }))
                }
                if !groupedAgents {
                    if appChoices[Policy.codexID] != nil { appToggle(Policy.codexID) }
                    ForEach(Tool.allCases.filter { offered?.tools.contains($0) != false },id:\.self) { tool in
                        sourceToggle(tool.rawValue,.tool(tool),Binding(get:{ r.policy.tools.contains(tool) },set:{
                            if $0 { r.policy.tools.insert(tool) } else { r.policy.tools.remove(tool) }
                        }))
                    }
                }
                ForEach(appChoices.keys.filter {
                    $0 != Policy.codexID && $0 != Policy.slackID && (!groupedAgents || $0 != Policy.claudeID)
                }.sorted(),id:\.self) { key in
                    appToggle(key)
                }
                ForEach((offered?.domains ?? r.policy.domains).sorted(),id:\.self) { host in
                    sourceToggle(host,.site(host),Binding(get:{ r.policy.domains.contains(host) },set:{
                        if $0 { r.policy.domains.insert(host) } else { r.policy.domains.remove(host) }
                    })).lineLimit(1).help(host)
                }
            }.toggleStyle(CheckStyle())
            if r.policy.apps.keys.contains(where:Policy.isSignal) {
                Text("Signal saves new writing in the focused message box, including unsent drafts.")
                    .font(.system(size:12)).foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true).padding(.top,9)
            }
            if !groupedAgents && r.policy.chats && !r.policy.collectReplies {
                Text(r.policy.tools.contains(.codex) ? "Capture desktop drafts and new user prompts from local Codex sessions." : "Capture drafts in the Codex desktop app.")
                    .font(.system(size:12)).foregroundStyle(quiet).padding(.top,9)
            }
            if r.policy.docs && offered?.vision != false {
                Toggle("Read the Google Docs canvas with on-device OCR (experimental)",isOn:$r.policy.vision)
                    .toggleStyle(CheckStyle()).padding(.top,11)
            }
            if offered == nil || offered?.manualAudio == true {
                Toggle("Call and voice transcripts",isOn:Binding(
                    get:{ r.policy.manualAudio == true },set:{ r.policy.manualAudio = $0 ? true : nil; if !$0 { r.policy.automaticCalls = nil } }))
                    .toggleStyle(CheckStyle()).padding(.top,11)
                if r.policy.manualAudio == true { callOptions }
            }
        }
    }

    var setup: some View {
        VStack(alignment:.leading,spacing:0) {
            if r.refreshingAccess {
                HStack(spacing:8) {
                    ProgressView().controlSize(.small)
                    Text("Refreshing missing access for this installation…")
                }.padding(.bottom,13)
            } else { setupActions }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment:.leading,spacing:0) {
                        sources.id("sources")
                        if !groupedAgents && r.policy.hasAgents && offered?.collectReplies != false {
                            Divider().padding(.vertical,12)
                            replyPicker
                        }
                        permissions.id("permissions")
                        Divider().padding(.vertical,13)
                        VStack(alignment:.leading,spacing:9) {
                            Toggle("Open at login until the project ends",isOn:$r.openAtLogin)
                            if r.policy.needsScreen && r.setupFile?.focus != true {
                                Toggle("Include labeled Google Docs estimates in the export",isOn:$r.includeEstimates)
                                    .help("Estimates may include other people’s edits. You can exclude them in Review.")
                                if r.includeEstimates {
                                    Text("Estimates can include a collaborator’s edits.").foregroundStyle(quiet).font(.caption).padding(.leading,21)
                                }
                            }
                        }.toggleStyle(CheckStyle())
                    }.padding(.trailing,6).padding(.vertical,12)
                }
                .onAppear {
                    if !r.permissionQueue.isEmpty { proxy.scrollTo("permissions",anchor:.top) }
                }
                .onChange(of:accessScroll) { _,_ in proxy.scrollTo("permissions",anchor:.top) }
                .onChange(of:r.setupFile) { _,_ in proxy.scrollTo("sources",anchor:.top) }
            }
            if r.setupFile != nil {
                Toggle("I have permission to collect from the selected sources.",isOn:$r.approvedSetup)
                    .toggleStyle(CheckStyle()).padding(.vertical,10)
            }
        }
        .contentShape(Rectangle())
        .dropDestination(for:URL.self) { urls,_ in
            guard urls.count == 1, let url = urls.first, url.isFileURL else { return false }
            return r.importSetup(url)
        } isTargeted: { hoveringSetup = $0 }
        .overlay { if hoveringSetup { RoundedRectangle(cornerRadius:8).stroke(Color.accentColor,lineWidth:2).allowsHitTesting(false) } }
    }
    private var anyMissing: Bool {
        if groupedAgents && !r.policy.allCodingAgents { return true }
        if let p = offered {
            return Set(p.apps.keys) != Set(r.policy.apps.keys) || p.tools != r.policy.tools ||
                p.domains != r.policy.domains || p.docs != r.policy.docs || p.slackWeb != r.policy.slackWeb ||
                p.manualAudio != r.policy.manualAudio
        }
        return !r.policy.docs || !r.policy.slackWeb || r.policy.manualAudio != true || !r.policy.tools.isSuperset(of:Tool.allCases) ||
            !Set(r.policy.apps.keys).isSuperset(of:appChoices.keys)
    }
    private func setAll(_ on: Bool) {
        if on {
            if let p = offered {
                r.policy.apps = p.apps; r.policy.domains = p.domains; r.policy.tools = p.tools
                r.policy.docs = p.docs; r.policy.slackWeb = p.slackWeb; r.policy.manualAudio = p.manualAudio
                if !p.vision { r.policy.vision = false }
            } else {
                r.policy.apps = appChoices; r.policy.tools = Set(Tool.allCases)
                r.policy.docs = true; r.policy.slackWeb = true; r.policy.manualAudio = true
            }
            if groupedAgents { r.policy.setCodingAgents(true) }
        } else {
            r.policy.setCodingAgents(false)
            r.policy.apps.removeAll(); r.policy.domains.removeAll(); r.policy.tools.removeAll()
            r.policy.docs = false; r.policy.slackWeb = false; r.policy.manualAudio = nil; r.policy.automaticCalls = nil
        }
    }
    func sourceToggle(_ label: String, _ key: SourceKey, _ selected: Binding<Bool>) -> some View {
        Toggle(isOn:selected) {
            VStack(alignment:.leading,spacing:2) {
                Text(key == .app(Policy.notesID) ? "Apple Notes" : label).lineLimit(1)
                if let caption = key.experimentalCaption(offersOCR: offered?.vision != false) {
                    Text(caption).font(.caption.weight(.medium)).foregroundStyle(quiet)
                }
                if selected.wrappedValue {
                    Text(r.checkLabel(key) ?? "Checking…")
                        .foregroundStyle(quiet).font(.system(size:11)).lineLimit(1).minimumScaleFactor(0.85)
                }
            }
        }
    }
    func appToggle(_ key: String) -> some View {
        let label = appChoices[key] ?? key
        return sourceToggle(label, .app(key), Binding(get: { r.policy.apps[key] != nil }, set: { r.policy.apps[key] = $0 ? label : nil }))
            .lineLimit(1).help(key)
    }
    var project: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let project = r.project {
                if let file = project.setupFile {
                    Text(verbatim:file.name + (file.focus ? " · Evaluation only · 7 days" : "")).font(.headline)
                }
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
                    if r.live && !r.policy.needsAccess && r.policy.tools.isEmpty && r.policy.manualAudio == true {
                        Text(r.audio == nil ? "Transcripts stay on this Mac." : "New transcripts start excluded from export.")
                            .foregroundStyle(quiet)
                    } else { Text(r.status).foregroundStyle(quiet) }
                }
            }.padding(.vertical, 18)
            Spacer()
            if r.mode != .finished {
                heading("Sources").padding(.bottom, 7)
                if !r.sharedChoices.isEmpty {
                    HStack {
                        if r.shared != nil {
                            Button("Stop shared capture") { r.stopShared() }
                        } else {
                            Button("Shared capture…") { r.showingSharedSetup = true }
                        }
                        Text(r.sharedStatus ?? "Include other people’s messages or edits in a separate session.")
                            .font(.caption).foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
                    }.padding(.bottom,7)
                }
                Text(r.sourceSummary).font(.system(size: 13)).foregroundStyle(quiet).lineLimit(3)
                if !r.entries.isEmpty {
                    Text(r.savedSummary).font(.system(size:12)).foregroundStyle(quiet).lineLimit(3).padding(.top,6)
                }
                if let hook = r.codexHookNote, r.policy.readChatGPT {
                    Text(hook).font(.system(size:12)).foregroundStyle(quiet).padding(.top,6)
                }
                if let status = r.claudeChatStatus, r.live {
                    Text("Claude · " + status).font(.system(size:12)).foregroundStyle(quiet).padding(.top,6)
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
                        VStack(alignment:.leading,spacing:3) {
                            if let state = r.callStatus { Text(state) }
                            if let note = r.audioStatus { Text(note).textSelection(.enabled) }
                            else if r.callStatus == nil { Text(r.live ? "Calls, app playback or a voice note" : "Resume the project to transcribe.") }
                            if r.canRetryCall { Button("Retry automatic calls") { r.retryCalls() } }
                        }.font(.system(size:12)).foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
                    }
                } else {
                    Text(r.audio != nil ? "Finish transcription to keep the last words. Pause discards pending audio." :
                         r.live ? "Use the menu bar to pause or export. Enable transcripts in Configure." : "No new records will be saved until you resume.")
                        .font(.system(size: 12)).foregroundStyle(quiet)
                }
            }
            HStack {
                Button("Review records") { r.reviewingTranscripts = false; r.reviewing = true }.disabled(r.entries.isEmpty)
                if r.hasAgentReview {
                    Button("Agent transcripts") { r.reviewingTranscripts = true; r.reviewing = true }
                }
                Spacer()
                if r.mode != .finished {
                    if r.policy.chats && !r.hasAgentReview {
                        Text(r.policy.readChatGPT ? "ChatGPT desktop replies · On" : "ChatGPT desktop replies · Off")
                            .font(.system(size:12,weight:.medium)).foregroundStyle(ink)
                    }
                    Button("Configure…") { r.configure() }.help("Pause and edit project settings")
                }
            }.padding(.vertical, 15)
        }
    }
    private func startProject() {
        r.confirmSetup()
        if r.live && r.loginWarning == nil && r.policy.manualAudio != true && !r.policy.needsScreen {
            dismissWindow(id:"writing")
        }
    }
    @ViewBuilder var footer: some View {
        HStack(spacing: 12) {
            if settingUp {
                if r.project != nil { Button("Cancel") { r.cancelSetup() } }
                if !r.permissionQueue.isEmpty {
                    Button("Stop guide") { r.stopPermissionGuide() }
                    Spacer()
                    Text("Waiting for macOS approval…").foregroundStyle(quiet).font(.callout)
                } else if r.pendingAccess.contains(where:{ r.accessState($0) == .needed }) {
                    if r.mayStart {
                        Button(startLabel) { startProject() }
                    }
                    Spacer()
                    Button("Set up permissions…") {
                        accessScroll += 1
                        r.guidePermissions()
                    }.buttonStyle(MainButtonStyle()).disabled(!r.mayEditSetup)
                } else {
                    if !r.pendingAccess.isEmpty {
                        Button("Review access…") { accessScroll += 1 }
                    } else if !r.policy.canStart || !r.mayStart {
                        Text(!r.policy.canStart ? "Choose at least one source." : (r.grantHint ?? "Review setup."))
                            .font(.system(size:12)).foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
                    } else if r.project == nil {
                        Text("Export from the menu bar when done.").font(.system(size:12)).foregroundStyle(quiet)
                    }
                    Spacer()
                    Button(startLabel) { startProject() }
                        .buttonStyle(MainButtonStyle()).disabled(!r.mayStart).opacity(r.mayStart ? 1 : 0.48)
                }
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
                    Text(record.first.audio?.displayLabel ?? record.source).fontWeight(.semibold)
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
                } else if record.unpairedDesktopDraft {
                    HStack(spacing:10) {
                        if let status = r.pendingChatStatus(record.id) {
                            Text(status).font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("No linked reply · Send unconfirmed").font(.caption).foregroundStyle(.secondary)
                        }
                        if r.allowsReviewReply(record.first) {
                            DDAddReply(recorder:r,prompt:record.first)
                        }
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
                        Text("Progress \(index+1)" + (recovered ? " · From chat history" : "")).font(.caption).foregroundStyle(quiet)
                        Text(verbatim:updates[index]).textSelection(.enabled)
                            .fixedSize(horizontal:false,vertical:true).foregroundStyle(selected > 0 ? ink : quiet)
                    }
                    HStack {
                        Text("Final answer").foregroundStyle(quiet)
                        Spacer()
                        CopyFullReplyButton(recorder:r,id:record.id).disabled(selected == 0)
                    }.font(.caption)
                }
                Text(verbatim:record.preview).textSelection(.enabled)
                    .fixedSize(horizontal:false,vertical:true)
                    .foregroundStyle(selected > 0 ? ink : quiet)
                if let preview = r.pendingChatPreview(record.id) {
                    Text(WritingRecord.clientName(record.source) + " · In progress").font(.caption).foregroundStyle(quiet)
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
        if !r.replySummary.isEmpty {
            Text(r.replySummary).font(.caption.monospacedDigit()).foregroundStyle(quiet)
                .fixedSize(horizontal:false,vertical:true).padding(.vertical,6)
        }
        if let chat = selected {
            HStack {
                Picker("Conversation",selection:Binding(get:{ chat.id },set:{ chosenTranscript = $0 })) {
                    ForEach(transcripts) { item in
                        Text(verbatim:item.label).lineLimit(1).tag(item.id)
                    }
                }.labelsHidden().lineLimit(1).frame(maxWidth:.infinity,alignment:.leading).disabled(r.pagingChat != nil)
                Text(chat.counts).font(.callout).foregroundStyle(quiet)
            }.padding(.vertical,7)
            if case let .chat(id) = chat.id, chat.turns.first?.records.first?.source == Policy.chatName,
               r.live, r.policy.readEarlierChatGPT {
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
                if r.live, r.policy.claudeDesktop, r.policy.collectReplies, let preview = r.claudePreview {
                    Text("Claude desktop · In progress").font(.caption.bold()).foregroundStyle(quiet)
                        .padding(.top,10)
                    Text(verbatim:preview).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                        .padding(.vertical,8)
                    Divider()
                }
                if selected == nil || selected?.id == .unlinked ||
                    selected?.turns.first?.records.first?.source == Policy.chatName {
                    earlierMessages(selected)
                }
                if let chat = selected {
                    if chat.id == .unlinked {
                        Text(chat.draftCount > 0
                             ? "These records may come from different chats. A cleared draft may have been sent or deleted."
                             : "These exchanges may be from different chats.")
                            .font(.callout).foregroundStyle(quiet).padding(.vertical,8)
                    }
                    ForEach(chat.turns) { group in
                        turnRow(group)
                        Divider()
                    }
                } else if r.claudePreview == nil {
                    Text(r.live ? "Waiting for the next agent exchange. Desktop drafts appear when the input clears." :
                         "No matching agent exchanges yet. Resume recording to collect new replies.")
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
                        if !r.entries.contains(where:{ $0.method == .shared }) { Text("Check for private details.").foregroundStyle(quiet) }
                        Spacer()
                        if r.entries.contains(where:{ $0.method == .shared }) {
                            Button("Select writing") { r.selectWriting() }
                            Button("Exclude shared") { r.select(r.excluded.union(r.entries.filter { $0.method == .shared }.map(\.id))) }
                        } else { Button("Select all") { r.select([]) } }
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
    @State private var mode: AudioMode
    @State private var client: CallApp
    init(r: Recorder) {
        self.r = r
        _mode = State(initialValue:r.audioPreparation)
        let choices = CallApp.automatic
        _client = State(initialValue:choices.first(where:r.policy.callApps.contains) ?? .safari)
    }
    @State private var consent = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            Label("Transcribe audio",systemImage:"waveform").font(.title2.weight(.semibold))
            Picker("Source",selection:$mode) {
                ForEach(AudioMode.allCases,id:\.self) { source in Text(source.title).tag(source) }
            }.labelsHidden().pickerStyle(.segmented).onChange(of:mode) { _,_ in consent = false }
            VStack(alignment:.leading,spacing:9) {
                if mode.usesApp {
                    Picker(mode == .meet ? "Call" : "App",selection:Binding(
                        get:{ mode == .meet ? client : client.application },set:{ client = $0 })) {
                        ForEach(mode == .meet ? CallApp.allCases : CallApp.playback,id:\.self) { option in
                            Text(mode == .meet ? option.callName : option.name).tag(option)
                        }
                    }.onChange(of:client) { _,_ in consent = false }
                    Label("All audible \(client.name) tabs and windows",systemImage:"speaker.wave.2").fontWeight(.medium)
                    Text("Mute other audio in this app. macOS may ask for Screen & System Audio Recording.")
                }
                switch mode {
                case .safari:
                    Text("The microphone stays off. Finish manually when playback ends.")
                case .meet:
                    Label("Default microphone and call audio on separate tracks",systemImage:"mic").fontWeight(.medium)
                    Text("Join one call first. Leave its English mic and leave controls accessible. Use a separate browser window. Mute changes can lag. Other apps are experimental.")
                    Text("Write doesn’t notify participants. Tell everyone before starting.")
                case .voice:
                    Label("Default microphone only",systemImage:"mic").fontWeight(.medium)
                    Text("For personal dictation. This records nearby voices independently of call mute buttons.")
                }
            }.fixedSize(horizontal:false,vertical:true)
            Divider()
            Text(LocalSpeech.whisper == nil ? "English · Apple Speech on this Mac" : "English · Whisper on this Mac")
                .fontWeight(.medium)
            Text(mode == .meet
                 ? "Speaker numbers are estimates for this call. Review transcripts before including them in an export."
                 : "Write saves text, timing and source details. Review transcripts before including them in an export.")
                .foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
            Toggle("I have permission to transcribe this audio and everyone on the call agrees.",
                   isOn:$consent).fixedSize(horizontal:false,vertical:true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start transcription") { r.startAudio(mode,consent:consent,client:client) }
                    .keyboardShortcut(.defaultAction).disabled(!consent || !r.canTranscribe)
            }
        }.padding(24).frame(width:500)
    }
}

private struct SharedSetup: View {
    @ObservedObject var r: Recorder
    @State private var selected: SharedSource?
    @State private var manual = false
    @State private var includeVisible = false
    @State private var consent = false
    @State private var text = ""
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss
    private var source: SharedSource { selected ?? r.sharedChoices.first ?? .signal }
    private var paste: Bool { manual || !r.canWatch(source) }
    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Text("Shared capture").font(.title2.weight(.semibold))
            Picker("Source",selection:Binding(get:{source},set:{ selected = $0; text = ""; consent = false; includeVisible = false; failed = false })) {
                ForEach(r.sharedChoices,id:\.self) { option in
                    Text(option == .docs ? "Google Docs OCR (experimental)" : option.rawValue).tag(option)
                }
            }
            if r.canWatch(source) {
                Picker("Method",selection:$manual) {
                    Text("Visible capture").tag(false)
                    Text("Paste text").tag(true)
                }.pickerStyle(.segmented).onChange(of:manual) { consent = false; includeVisible = false; failed = false }
            }
            if paste {
                Text(source == .call ? "Paste an agreed transcript here. To record a call, use Transcribe audio instead." :
                     "Paste only the messages or edits you want to review. The excerpt will be saved as one record.")
                TextEditor(text:$text).font(.body).frame(height:125).border(Color.secondary.opacity(0.45))
                if failed { Text("Couldn’t save. Check the excerpt for sensitive information and keep it under 64 KB.").foregroundStyle(.red) }
            } else {
                Text(source == .docs ? "Capture visible additions from any editor. OCR can miss or misread changes. It cannot identify authors." :
                     "Capture visible messages from both sides of one conversation. This is experimental. Messages may be missed and senders are unverified.")
                Text("Choose Continue, focus the intended \(source == .docs ? "document" : "chat"), then open Write in the menu bar and choose Start here. Switching away ends shared capture.")
                Toggle("Also include text already visible at the start",isOn:$includeVisible)
            }
            Text("Write doesn’t notify participants. Shared records stay on this Mac and start excluded from export.")
                .foregroundStyle(quiet)
            Toggle("I have permission from everyone whose contributions I’m including.",isOn:$consent)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(paste ? "Save for review" : "Continue") {
                    if paste { failed = !r.addSharedExcerpt(text,from:source,consent:consent) }
                    else { r.prepareShared(source,includeVisible:includeVisible,consent:consent) }
                }.keyboardShortcut(.defaultAction)
                    .disabled(!consent || !r.sharedChoices.contains(source) ||
                        (paste && text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty))
            }
        }.padding(24).frame(width:486).fixedSize(horizontal:false,vertical:true)
    }
}

private struct SharedViewCheck: View {
    let source: SharedSource
    let policy: Policy
    let ready: Bool
    @State private var expected = ""
    @State private var checking = false
    @State private var report = ""
    @State private var expanded = false
    var body: some View {
        DisclosureGroup("Check a shared view without saving text",isExpanded:$expanded) {
            VStack(alignment:.leading,spacing:8) {
                Text("Use only with permission. Start the check, then focus the exact view within 12 seconds. This check reports counts only.")
                    .foregroundStyle(quiet).fixedSize(horizontal:false,vertical:true)
                TextField(source == .docs ? "Google Doc URL including the tab" : "Exact conversation title",text:$expected)
                    .disabled(checking)
                HStack {
                    Button(checking ? "Cancel check" : "Check in 12 seconds") {
                        report = ""
                        checking.toggle()
                    }.disabled(!checking && (!ready || expected.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty))
                    Text(report).font(.caption).fixedSize(horizontal:false,vertical:true)
                }
            }.padding(.vertical,6)
        }.onChange(of:expanded) { if !expanded { checking = false; expected = ""; report = "" } }
        .task(id:checking) {
            guard checking else { return }
            for remaining in (1...12).reversed() {
                report = "Switch to \(source.rawValue) · \(remaining)s"
                do { try await Task.sleep(for:.seconds(1)) } catch { return }
            }
            guard ready, !Task.isCancelled else { return }
            let title = expected.trimmingCharacters(in:.whitespacesAndNewlines)
            report = "Checking…"
            let result = await SharedReader.checkView(source,expected:title,policy:policy)
            guard !Task.isCancelled else { return }
            report = result
            checking = false
        }
    }
}

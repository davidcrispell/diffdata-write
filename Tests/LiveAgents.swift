import AppKit
import SwiftUI
import Darwin

// A developer entry point for the regular Write recorder. No production setup,
// setup preferences, login item, hooks, HTTP server or persistent project.
@main @MainActor struct WriteAgentCheck: App {
    private let root: URL
    @StateObject private var writer: Recorder
    init() {
        umask(0o077)
        if CommandLine.arguments.contains("--check-update") {
            // A running check holds a disposable review. Never close or
            // replace it as a side effect of recompiling.
            let busy = NSRunningApplication.runningApplications(withBundleIdentifier:"org.diffdata.write.agentcheck")
                .contains { $0.processIdentifier != getpid() && !$0.isTerminated }
            exit(busy ? 1 : 0)
        }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("WriteAgentCheck-\(UUID())")
        root = base
        var options = Options(["--show","--no-vision"])
        options.policy = Policy.codingAgents
        _writer = StateObject(wrappedValue: Recorder(options: options, projectRoot: base))
    }
    var body: some Scene {
        Window("DiffData Write Check", id:"agents") {
            AgentWindow(writer:writer)
                .onAppear { writer.appear() }
                .onDisappear { if writer.live { writer.pause() } }
                .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in
                    if writer.live { writer.pause() }
                    try? FileManager.default.removeItem(at: root)
                }
        }.defaultSize(width:660,height:640)
    }
}

@MainActor struct AgentWindow: View {
    @ObservedObject var writer: Recorder
    @State private var detail = ""
    @State private var reading = false
    @State private var showDrafts = false
    @State private var cycle = UUID()
    private var build: String {
        Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "local"
    }
    private func summary(_ source: String, _ title: String) -> some View {
        let count = writer.entries.lazy.filter { $0.source == source && $0.method.isReply }.count
        return VStack(alignment:.leading, spacing:3) {
            Text(title).font(.callout.weight(.medium))
            Text(count == 1 ? "1 reply" : "\(count) replies")
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
    var body: some View {
        VStack(alignment:.leading, spacing:14) {
            HStack {
                Text("Write Check").font(.title2.bold())
                Text("Build \(build)").font(.callout).foregroundStyle(.secondary)
                Spacer()
                if writer.live {
                    Button("Pause") { cycle = UUID(); detail = ""; writer.pause() }.keyboardShortcut("p",modifiers:.command)
                } else if !writer.access {
                    Button("Allow Accessibility…") { Task { await SetupAccess.request(.accessibility) } }
                } else {
                    Button("Start") {
                        writer.refreshPermissions()
                        guard writer.access, writer.policy == Policy.codingAgents else { return }
                        cycle = UUID()
                        if writer.configuring { writer.confirmSetup() } else { writer.start() }
                    }.buttonStyle(.borderedProminent)
                }
            }
            HStack(spacing:12) {
                summary("Claude","Claude desktop")
                summary(Policy.chatName,"Codex desktop")
                summary(Tool.claude.rawValue,"Claude Code")
                summary(Tool.codex.rawValue,"Codex CLI")
            }
            Text("New prompts, visible progress and answers in both CLIs across all folders and in Claude and ChatGPT/Codex desktop chats. Desktop drafts included.").font(.callout)
            Text("Local only. Quit clears this test.").font(.callout).foregroundStyle(.secondary)
            if !writer.access {
                Text(writer.live ? "Desktop access lost. Both CLIs are still active." :
                    "Allow Accessibility for DiffData Write Check to start all four sources.").foregroundStyle(.orange)
            }
            if let error = writer.error { Text(error).foregroundStyle(.red) }
            HStack {
                Text(writer.live ? (writer.access ? "Recording all four" : "CLIs only") : "Off").bold()
                Text("\(writer.entries.count) records")
                Spacer()
            }
            HStack {
                Text(writer.status).font(.callout)
                Spacer()
                Toggle("Show drafts",isOn:$showDrafts)
            }
            if writer.live && writer.access {
                Text(writer.claudeChatStatus ?? "Checking Claude…").font(.callout)
                HStack {
                    Button("Read open Claude chat") { readTestChat() }.disabled(reading)
                    Text("Includes earlier messages from that chat.").font(.caption)
                }
                if !detail.isEmpty { Text(detail).font(.caption) }
            }
            Divider()
            ScrollView {
                VStack(alignment:.leading, spacing:12) {
                    if writer.live, writer.access, let preview = writer.claudePreview {
                        VStack(alignment:.leading,spacing:5) {
                            Text("Claude · In progress").font(.caption.bold()).foregroundStyle(.secondary)
                            Text(verbatim:preview).fixedSize(horizontal:false,vertical:true)
                        }.frame(maxWidth:.infinity,alignment:.leading)
                        Divider()
                    }
                    ForEach(writer.reviewGroups.filter {
                        showDrafts || $0.records.count > 1 || $0.records.first?.first.method != .field ||
                        $0.records.first.map { writer.pendingChatPreview($0.first.id) != nil } == true
                    }) { pair in
                        VStack(alignment:.leading,spacing:6) {
                            ForEach(pair.records) { entry in
                                if let updates = entry.first.allUpdates {
                                    ForEach(updates.indices,id:\.self) { index in
                                        Text("\(entry.first.source) · Progress \(index+1)")
                                            .font(.caption.bold()).foregroundStyle(.secondary)
                                        Text(verbatim:updates[index]).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                                    }
                                }
                                HStack {
                                    Text(entry.first.source + " · " + (entry.first.allUpdates == nil ? entry.first.method.label : "Final answer"))
                                        .font(.caption.bold())
                                    if entry.first.allUpdates != nil {
                                        Spacer()
                                        CopyFullReplyButton(recorder:writer,id:entry.id)
                                    }
                                }
                                Text(verbatim:entry.first.text).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                                if pair.records.count == 1, let preview = writer.pendingChatPreview(entry.first.id) {
                                    Text(entry.first.source + " · In progress").font(.caption.bold()).foregroundStyle(.secondary)
                                    Text(verbatim:preview).fixedSize(horizontal:false,vertical:true)
                                }
                            }
                        }.frame(maxWidth:.infinity,alignment:.leading)
                        Divider()
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }
        }.padding(22).frame(minWidth:575,minHeight:490)
            .onReceive(Timer.publish(every:1,on:.main,in:.common).autoconnect()) { _ in
                if !writer.live { writer.refreshPermissions() }
            }
    }
    private func readTestChat() {
        let epoch = cycle
        reading = true
        detail = "Checking this chat…"
        Task {
            defer { reading = false }
            let scan = ClaudeTranscript()
            let first = await scan.poll(importRoute:nil)
            guard writer.live, cycle == epoch else { return }
            guard let route = first.route else { detail = first.status; return }
            let frame = await scan.poll(importRoute:route)
            guard writer.live, cycle == epoch, frame.route == route else { detail = "Chat changed"; return }
            guard !frame.exchanges.isEmpty else { detail = frame.status; return }
            writer.receiveClaude(frame)
            detail = frame.exchanges.count == 1 ? "Read one complete exchange." : "Read \(frame.exchanges.count) complete exchanges."
        }
    }
}

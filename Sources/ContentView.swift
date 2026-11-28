import SwiftUI

struct ContentView: View {
    @StateObject private var model = ExportModel()

    var body: some View {
        VStack(spacing: 0) {
            if model.toolsMissing {
                ToolsBanner(model: model)
            }
            HSplitView {
                MailboxPane(model: model)
                    .frame(minWidth: 280, idealWidth: 320, maxWidth: 420)
                SettingsPane(model: model)
                    .frame(minWidth: 520)
            }
        }
        .onAppear { model.start() }
    }
}

// MARK: - Banner shown when Python (Apple Command Line Tools) is missing

struct ToolsBanner: View {
    @ObservedObject var model: ExportModel

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.title2)
            VStack(alignment: .leading, spacing: 6) {
                Text("One-time setup needed")
                    .font(.headline)
                Text("This app needs Apple's free Command Line Tools (they include Python). Click Install, follow Apple's prompts, then click Check Again.")
                    .font(.callout)
                HStack {
                    Button("Install…") { model.installCommandLineTools() }
                    Button("Check Again") { model.recheckTools() }
                }
            }
            Spacer()
        }
        .padding()
        .background(Color.orange.opacity(0.12))
    }
}

// MARK: - Left: mailbox tree

struct MailboxPane: View {
    @ObservedObject var model: ExportModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("1. Choose mailboxes")
                .font(.headline)
            Text("Tick the folders to export. If nothing is ticked, all mail is exported.")
                .font(.caption)
                .foregroundStyle(.secondary)

            content

            Divider()
            Toggle("Include subfolders", isOn: $model.includeSubfolders)
                .help("When on, ticking a folder also exports every folder inside it.")
            HStack {
                Button("Tick All Accounts") { model.selectAll() }
                Button("Clear") { model.clearSelection() }
                Spacer()
                Button {
                    model.loadMailboxes()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Reload the list of mailboxes")
                .disabled(model.isLoading || model.isRunning)
            }
        }
        .padding()
    }

    @ViewBuilder
    private var content: some View {
        switch model.loadState {
        case .idle, .loading:
            VStack {
                Spacer()
                ProgressView("Reading your mailboxes…")
                Spacer()
            }
            .frame(maxWidth: .infinity)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 10) {
                Text("Couldn’t read your mail")
                    .font(.headline)
                Text(message)
                    .font(.callout)
                Text("Give this app access in System Settings → Privacy & Security → Full Disk Access, then quit and reopen it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("Open Privacy Settings") { model.openFullDiskAccessSettings() }
                Button("Try Again") { model.loadMailboxes() }
                Spacer()
            }
        case .loaded:
            List(model.tree, children: \.children) { node in
                MailboxRow(model: model, node: node)
            }
            .listStyle(.inset)
        }
    }
}

struct MailboxRow: View {
    @ObservedObject var model: ExportModel
    let node: MailNode

    var body: some View {
        HStack {
            Toggle("", isOn: Binding(
                get: { model.selected.contains(node.id) },
                set: { on in
                    if on {
                        model.selected.insert(node.id)
                    } else {
                        model.selected.remove(node.id)
                    }
                }
            ))
            .labelsHidden()
            Text(node.title)
                .lineLimit(1)
            Spacer()
            Text("\(node.total)")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }
}

// MARK: - Right: settings

struct SettingsPane: View {
    @ObservedObject var model: ExportModel

    var body: some View {
        Form {
            Section("2. Where to save") {
                LabeledContent("Save in") {
                    HStack {
                        Text(model.outputDir?.path ?? "Not chosen yet")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(model.outputDir == nil ? .secondary : .primary)
                        Button("Choose…") { model.chooseOutputFolder() }
                    }
                }
                TextField("New folder name", text: $model.exportFolderName,
                          prompt: Text("Mail Export"))
                Picker("File type", selection: $model.format) {
                    ForEach(OutputFormat.allCases) { f in
                        Text(f.label).tag(f)
                    }
                }
                if model.format == .pdf && !model.chromeFound {
                    Label("PDF needs Google Chrome, Microsoft Edge, Brave or Chromium installed. Install one, or pick Word or Rich Text instead.",
                          systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            }

            Section("3. Dates (optional)") {
                Toggle("Only emails on or after", isOn: $model.useSince)
                if model.useSince {
                    DatePicker("From date", selection: $model.since, displayedComponents: .date)
                }
                Toggle("Only emails on or before", isOn: $model.useUntil)
                if model.useUntil {
                    DatePicker("Until date", selection: $model.until, displayedComponents: .date)
                }
            }

            Section {
                TextField("Sender", text: $model.fromText,
                          prompt: Text("name or address, e.g. smith; @acme.com"))
                TextField("Recipient (To / Cc)", text: $model.toText,
                          prompt: Text("name or address"))
                TextField("Subject contains", text: $model.subjectText,
                          prompt: Text("e.g. invoice; receipt"))
                TextField("Subject does not contain", text: $model.notSubjectText,
                          prompt: Text("e.g. newsletter"))
                TextField("Message text contains", text: $model.bodyText,
                          prompt: Text("words to look for"))
            } header: {
                Text("4. Filters (optional)")
            } footer: {
                Text("Leave a box empty to ignore it. Separate several choices with “;” — an email matching any one of them is included. Every box you fill in must match.")
                    .font(.caption)
            }

            Section("5. Options") {
                Toggle("Also save attachments as separate files", isOn: $model.saveAttachments)
                Toggle("Load pictures from the internet", isOn: $model.remoteImages)
                    .help("Makes newsletters look closer to how they appeared in Mail, but lets senders see the email was opened.")
                Toggle("Replace files that were already exported", isOn: $model.overwrite)
                Stepper(value: $model.parallel, in: 1...12) {
                    Text("Speed: \(model.parallel) at a time")
                }
            }
        }
        .formStyle(.grouped)
        .disabled(model.isRunning)
        .safeAreaInset(edge: .bottom) {
            RunBar(model: model)
        }
    }
}

// MARK: - Bottom: progress and start button

struct RunBar: View {
    @ObservedObject var model: ExportModel
    @State private var showDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.isRunning || model.total > 0 {
                ProgressView(value: Double(model.done), total: Double(max(model.total, 1)))
                Text(model.summaryText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            statusLine

            if !model.log.isEmpty {
                DisclosureGroup("Problems and details (\(model.log.count))", isExpanded: $showDetails) {
                    ScrollView {
                        Text(model.log.joined(separator: "\n"))
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 110)
                }
            }

            HStack {
                if let msg = model.validationMessage, !model.isRunning {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.showInFinder()
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .disabled(model.outputDir == nil)
                .help("Open the folder where the exported emails are saved")
                if model.isRunning {
                    Button("Cancel") { model.cancelExport() }
                } else {
                    Button("Export Emails") { model.startExport() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.validationMessage != nil || model.toolsMissing || model.isLoading)
                }
            }
        }
        .padding()
        .background(.bar)
    }

    @ViewBuilder
    private var statusLine: some View {
        switch model.runState {
        case .finished:
            Label("Finished. Your exported emails are in the folder that just opened.",
                  systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .cancelled:
            Label("Cancelled. Files already exported were kept.",
                  systemImage: "xmark.circle")
                .foregroundStyle(.secondary)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        default:
            EmptyView()
        }
    }
}

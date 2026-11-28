import Foundation
import SwiftUI
import AppKit

// MARK: - Data types

enum OutputFormat: String, CaseIterable, Identifiable {
    case pdf, docx, rtf, html

    var id: String { rawValue }

    var label: String {
        switch self {
        case .pdf:  return "PDF (best look)"
        case .docx: return "Word document (.docx)"
        case .rtf:  return "Rich Text (.rtf)"
        case .html: return "Web page (.html)"
        }
    }
}

struct MailboxEntry: Decodable {
    let key: String
    let account: String
    let path: String
    let count: Int
}

struct MailboxListing: Decodable {
    let accounts: [String: String]
    let mailboxes: [MailboxEntry]
}

/// One row in the mailbox tree (an account, a mailbox, or a subfolder).
struct MailNode: Identifiable, Hashable {
    let id: String          // matches the "--folder" key used by the script
    let title: String
    let own: Int            // messages directly in this folder
    let total: Int          // messages including subfolders
    let children: [MailNode]?
}

private final class TreeBuilder {
    let key: String
    let title: String
    var own = 0
    var kids: [String: TreeBuilder] = [:]

    init(key: String, title: String) {
        self.key = key
        self.title = title
    }
}

func buildTree(_ listing: MailboxListing) -> [MailNode] {
    var roots: [String: TreeBuilder] = [:]

    for mb in listing.mailboxes {
        let root: TreeBuilder
        if let existing = roots[mb.account] {
            root = existing
        } else {
            root = TreeBuilder(key: mb.account, title: listing.accounts[mb.account] ?? mb.account)
            roots[mb.account] = root
        }
        var current = root
        var keyPath = mb.account
        for comp in mb.path.split(separator: "/").map(String.init) {
            keyPath += "/" + comp
            if let next = current.kids[comp] {
                current = next
            } else {
                let node = TreeBuilder(key: keyPath, title: comp)
                current.kids[comp] = node
                current = node
            }
        }
        current.own += mb.count
    }

    func convert(_ b: TreeBuilder) -> MailNode {
        let kids = b.kids.values
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            .map { convert($0) }
        let total = b.own + kids.reduce(0) { $0 + $1.total }
        return MailNode(id: b.key, title: b.title, own: b.own, total: total,
                        children: kids.isEmpty ? nil : kids)
    }

    return roots.values
        .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        .map { convert($0) }
}

enum LoadState {
    case idle
    case loading
    case loaded
    case failed(String)
}

enum RunState {
    case idle
    case running
    case finished
    case cancelled
    case failed(String)
}

// MARK: - View model

@MainActor
final class ExportModel: ObservableObject {

    // Output
    @Published var outputDir: URL?
    @Published var exportFolderName = "Mail Export"
    @Published var format: OutputFormat = .pdf

    // Date range
    @Published var useSince = false
    @Published var since = Calendar.current.date(byAdding: .year, value: -1, to: Date()) ?? Date()
    @Published var useUntil = false
    @Published var until = Date()

    // Filters (several values separated by ";")
    @Published var fromText = ""
    @Published var toText = ""
    @Published var subjectText = ""
    @Published var notSubjectText = ""
    @Published var bodyText = ""

    // Options
    @Published var includeSubfolders = true
    @Published var saveAttachments = false
    @Published var remoteImages = false
    @Published var overwrite = false
    @Published var parallel = 4

    // Mailboxes
    @Published var tree: [MailNode] = []
    @Published var selected: Set<String> = []
    @Published var loadState: LoadState = .idle

    // Environment checks
    @Published var toolsMissing = false
    @Published var chromeFound = true

    // Run progress
    @Published var runState: RunState = .idle
    @Published var done = 0
    @Published var total = 0
    @Published var okCount = 0
    @Published var skippedCount = 0
    @Published var errorCount = 0
    @Published var log: [String] = []

    private var runner: ScriptRunner?
    private var cancelled = false
    private var fatalMessage: String?
    private var lastDestination: URL?

    private static let chromePaths = [
        "/Applications/Google Chrome.app",
        "/Applications/Chromium.app",
        "/Applications/Microsoft Edge.app",
        "/Applications/Brave Browser.app",
        "/Applications/Arc.app",
    ]

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    var isRunning: Bool {
        if case .running = runState { return true }
        return false
    }

    var isLoading: Bool {
        if case .loading = loadState { return true }
        return false
    }

    // MARK: Startup

    func start() {
        chromeFound = Self.chromePaths.contains { FileManager.default.fileExists(atPath: $0) }
        recheckTools()
    }

    func recheckTools() {
        toolsMissing = !Self.commandLineToolsInstalled()
        if !toolsMissing {
            loadMailboxes()
        }
    }

    private static func commandLineToolsInstalled() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        p.arguments = ["-p"]
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        do {
            try p.run()
        } catch {
            return false
        }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// Opens Apple's own installer dialog for the Command Line Tools (which provide Python 3).
    func installCommandLineTools() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        p.arguments = ["--install"]
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        try? p.run()
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Mailbox list

    func loadMailboxes() {
        loadState = .loading
        let collector = LineCollector()
        let r = ScriptRunner()
        runner = r
        do {
            try r.run(arguments: ["--list-json"],
                      onLine: { line in collector.add(line) },
                      onFinish: { [weak self] status, err in
                          let output = collector.joined
                          Task { @MainActor in
                              self?.finishLoading(status: status, output: output, err: err)
                          }
                      })
        } catch {
            loadState = .failed(error.localizedDescription)
        }
    }

    private func finishLoading(status: Int32, output: String, err: String) {
        guard status == 0 else {
            let lastLine = err.split(separator: "\n").last.map(String.init) ?? "Unknown error"
            loadState = .failed(lastLine)
            return
        }
        guard let data = output.data(using: .utf8),
              let listing = try? JSONDecoder().decode(MailboxListing.self, from: data) else {
            loadState = .failed("Could not read the mailbox list.")
            return
        }
        if listing.mailboxes.isEmpty {
            loadState = .failed("No mail was found. This usually means the app does not have Full Disk Access yet.")
            return
        }
        tree = buildTree(listing)
        loadState = .loaded
    }

    func selectAll() {
        selected = Set(tree.map { $0.id })
    }

    func clearSelection() {
        selected.removeAll()
    }

    // MARK: Output folder

    func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose where the exported emails should be saved."
        if panel.runModal() == .OK {
            outputDir = panel.url
        }
    }

    // MARK: Export

    private func values(_ s: String) -> [String] {
        s.split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func sanitizedFolderName() -> String {
        let bad = CharacterSet(charactersIn: "/:\\")
        return exportFolderName
            .components(separatedBy: bad)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Where the export will be (or was) written: the chosen folder plus the new folder name.
    var destinationURL: URL? {
        guard let base = outputDir else { return nil }
        let folder = sanitizedFolderName()
        return folder.isEmpty ? base : base.appendingPathComponent(folder, isDirectory: true)
    }

    /// Shows the export folder in Finder, or the chosen parent folder if the export folder
    /// has not been created yet.
    func showInFinder() {
        guard let dest = destinationURL, let base = outputDir else { return }
        if FileManager.default.fileExists(atPath: dest.path) {
            NSWorkspace.shared.activateFileViewerSelecting([dest])
        } else if FileManager.default.fileExists(atPath: base.path) {
            NSWorkspace.shared.open(base)
        }
    }

    var validationMessage: String? {
        if outputDir == nil { return "Choose where to save the exported emails." }
        if useSince && useUntil && since > until { return "The start date is after the end date." }
        return nil
    }

    var summaryText: String {
        if total == 0 && isRunning { return "Looking through your mail…" }
        return "\(done) of \(total) checked  •  \(okCount) exported  •  \(skippedCount) skipped  •  \(errorCount) problems"
    }

    func startExport() {
        guard let dest = destinationURL, validationMessage == nil else { return }
        lastDestination = dest

        var args = ["-o", dest.path, "-f", format.rawValue, "--progress-json", "-j", String(parallel)]

        for key in selected.sorted() {
            args += ["--folder", key]
        }
        if !selected.isEmpty && !includeSubfolders {
            args.append("--no-subfolders")
        }
        if useSince { args += ["--since", Self.dayFormatter.string(from: since)] }
        if useUntil { args += ["--until", Self.dayFormatter.string(from: until)] }
        for v in values(fromText) { args += ["--from", v] }
        for v in values(toText) { args += ["--to", v] }
        for v in values(subjectText) { args += ["--subject", v] }
        for v in values(notSubjectText) { args += ["--not-subject", v] }
        for v in values(bodyText) { args += ["--text", v] }
        if saveAttachments { args.append("--attachments") }
        if remoteImages { args.append("--remote-images") }
        if overwrite { args.append("--overwrite") }

        done = 0
        total = 0
        okCount = 0
        skippedCount = 0
        errorCount = 0
        log = []
        cancelled = false
        fatalMessage = nil
        runState = .running

        let r = ScriptRunner()
        runner = r
        do {
            try r.run(arguments: args,
                      onLine: { [weak self] line in
                          Task { @MainActor in self?.handle(line: line) }
                      },
                      onFinish: { [weak self] status, err in
                          Task { @MainActor in self?.finishExport(status: status, err: err) }
                      })
        } catch {
            runState = .failed(error.localizedDescription)
        }
    }

    func cancelExport() {
        cancelled = true
        runner?.cancel()
    }

    private func handle(line: String) {
        guard let data = line.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let event = obj["event"] as? String else {
            if !line.isEmpty { appendLog(line) }
            return
        }
        switch event {
        case "start":
            total = obj["total"] as? Int ?? 0
        case "progress", "done":
            done = obj["done"] as? Int ?? (obj["total"] as? Int ?? done)
            total = obj["total"] as? Int ?? total
            okCount = obj["ok"] as? Int ?? okCount
            let skip = obj["skip"] as? Int ?? 0
            let exists = obj["exists"] as? Int ?? 0
            skippedCount = skip + exists
            errorCount = obj["error"] as? Int ?? errorCount
        case "error":
            let path = obj["path"] as? String ?? "?"
            let message = obj["message"] as? String ?? "error"
            appendLog("Problem with \((path as NSString).lastPathComponent): \(message)")
        case "fatal":
            fatalMessage = obj["message"] as? String
        default:
            break
        }
    }

    private func appendLog(_ s: String) {
        log.append(s)
        if log.count > 500 { log.removeFirst(log.count - 500) }
    }

    private func finishExport(status: Int32, err: String) {
        if cancelled {
            runState = .cancelled
        } else if let fatal = fatalMessage {
            runState = .failed(fatal)
        } else if status != 0 {
            let lastLine = err.split(separator: "\n").last.map(String.init) ?? "The export stopped unexpectedly."
            runState = .failed(lastLine)
        } else {
            runState = .finished
            if let dest = lastDestination, FileManager.default.fileExists(atPath: dest.path) {
                NSWorkspace.shared.activateFileViewerSelecting([dest])
            }
        }
    }
}

/// Thread-safe line collector used while listing mailboxes.
final class LineCollector {
    private var lines: [String] = []
    private let lock = NSLock()

    func add(_ s: String) {
        lock.lock()
        lines.append(s)
        lock.unlock()
    }

    var joined: String {
        lock.lock()
        defer { lock.unlock() }
        return lines.joined(separator: "\n")
    }
}

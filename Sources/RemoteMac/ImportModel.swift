import AppKit
import ConnectionKit
import Foundation
import UniformTypeIdentifiers

/// State of the Import sheet: choose file → unlock (only when needed) → review.
@MainActor
final class ImportModel: ObservableObject {
    enum Step { case choose, unlock, review }

    enum Source: Equatable {
        case mRemoteNG
        case rdpFiles
        case remoteMac

        var unlockPrompt: String {
            switch self {
            case .mRemoteNG: return "Master password"
            case .remoteMac: return "Team passphrase"
            case .rdpFiles: return ""
            }
        }
    }

    /// One row of the review tree.
    struct ReviewNode: Identifiable {
        let id: UUID
        let name: String
        let isFolder: Bool
        let isMac: Bool
        let detail: String
        let children: [ReviewNode]?
    }

    static let maxFileSize = 50 * 1024 * 1024
    static let allowedTypes: [UTType] = {
        var types: [UTType] = [.xml]
        if let rdp = UTType(filenameExtension: "rdp") { types.append(rdp) }
        if let rm = UTType(filenameExtension: "remotemac") { types.append(rm) }
        return types
    }()

    @Published private(set) var step: Step = .choose
    @Published private(set) var source: Source?
    @Published private(set) var files: [URL] = []
    @Published private(set) var fileSummary = ""
    @Published var secret = ""
    @Published private(set) var errorMessage: String?
    @Published private(set) var result: ImportResult?

    @Published var intoNewFolder = true
    @Published var newFolderName = ImportPlanner.defaultFolderName()
    @Published var duplicates: ImportPlanner.DuplicatePolicy = .skip
    @Published var excluded: Set<UUID> = []
    @Published var savePasswords = true

    private var data: [Data] = []
    private var usedSecret = false

    // MARK: Choosing

    func chooseFiles(in window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.title = "Import Connections"
        panel.message = "Choose an mRemoteNG confCons.xml, one or more .rdp files, or a .remotemac export."
        panel.allowedContentTypes = Self.allowedTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        load(panel.urls)
    }

    /// Reads the files and tries to import without a secret first (mRemoteNG's default master password, or
    /// an unencrypted export). Moves to Unlock only when a secret is needed.
    func load(_ urls: [URL]) {
        errorMessage = nil
        result = nil
        secret = ""
        excluded = []
        guard !urls.isEmpty else { return }
        let extensions = Set(urls.map { $0.pathExtension.lowercased() })
        let detected: Source
        if extensions == ["rdp"] {
            detected = .rdpFiles
        } else if urls.count == 1, extensions == ["xml"] {
            detected = .mRemoteNG
        } else if urls.count == 1, extensions == ["remotemac"] {
            detected = .remoteMac
        } else {
            fail("Choose one mRemoteNG .xml file, one .remotemac file, or any number of .rdp files.")
            return
        }
        do {
            data = try urls.map { url in
                let size = (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard size <= Self.maxFileSize else {
                    throw CocoaError(.fileReadTooLarge, userInfo: [NSFilePathErrorKey: url.path])
                }
                return try Data(contentsOf: url)
            }
        } catch {
            fail(error.localizedDescription)
            return
        }
        files = urls
        source = detected
        let totalSize = ByteCountFormatter.string(fromByteCount: Int64(data.reduce(0) { $0 + $1.count }), countStyle: .file)
        fileSummary = urls.count == 1 ? "\(urls[0].lastPathComponent) · \(totalSize)" : "\(urls.count) files · \(totalSize)"
        attempt(secret: nil)
    }

    func unlock() {
        guard !secret.isEmpty else {
            errorMessage = "Enter the \(source?.unlockPrompt.lowercased() ?? "password") to continue."
            return
        }
        attempt(secret: secret)
    }

    private func attempt(secret: String?) {
        guard let source else { return }
        do {
            switch source {
            case .mRemoteNG:
                result = try MRemoteNGImporter.load(data[0], masterPassword: secret)
            case .remoteMac:
                result = try RemoteMacExporter.load(data[0], passphrase: secret)
            case .rdpFiles:
                var merged = ImportResult(nodes: [])
                for (url, fileData) in zip(files, data) {
                    do {
                        let one = try RDPFileImporter.load(fileData, name: url.deletingPathExtension().lastPathComponent)
                        merged.nodes += one.nodes
                        merged.warnings += one.warnings
                    } catch {
                        merged.warnings.append("Skipped \(url.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                guard !merged.nodes.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                result = merged
            }
            errorMessage = nil
            step = .review
        } catch MRemoteNGImportError.masterPasswordRequired, RemoteMacExportError.passphraseRequired {
            step = .unlock
            errorMessage = nil
        } catch {
            // A wrong secret keeps the user on Unlock; any other failure is shown where they are.
            errorMessage = error.localizedDescription
            result = nil
        }
        usedSecret = secret != nil && step == .review
    }

    private func fail(_ message: String) {
        errorMessage = message
        step = .choose
        source = nil
        files = []
        fileSummary = ""
    }

    /// Review goes back to Unlock when a secret was needed, else to Choose; Unlock goes back to Choose.
    func back() {
        step = (step == .review && usedSecret) ? .unlock : .choose
        errorMessage = nil
    }

    // MARK: Review

    var reviewTree: [ReviewNode] {
        func build(_ nodes: [TreeNode]) -> [ReviewNode] {
            nodes.map { node in
                switch node {
                case .folder(let f, let children):
                    let all = TreeQueries.connections(in: children)
                    let macs = all.filter { $0.kind == .screenSharing }.count
                    let detail = macs > 0 ? "\(all.count - macs) Windows · \(macs) Mac" : "\(all.count)"
                    return ReviewNode(id: f.id, name: f.name, isFolder: true, isMac: false, detail: detail,
                                      children: build(children))
                case .connection(let c):
                    return ReviewNode(id: c.id, name: c.name, isFolder: false, isMac: c.kind == .screenSharing,
                                      detail: c.kind == .screenSharing ? "VNC → Mac (Screen Sharing)" : c.host, children: nil)
                }
            }
        }
        return build(result?.nodes ?? [])
    }

    var options: ImportPlanner.Options {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        return ImportPlanner.Options(
            destination: intoNewFolder ? .newFolder(name.isEmpty ? ImportPlanner.defaultFolderName() : name) : .topLevel,
            duplicates: duplicates, excluded: excluded)
    }

    func plan(existing: [TreeNode]) -> ImportPlanner.Plan? {
        result.map { ImportPlanner.plan($0, existing: existing, options: options) }
    }

    var macCount: Int {
        TreeQueries.connections(in: result?.nodes ?? []).filter { $0.kind == .screenSharing }.count
    }

    func toggle(_ id: UUID) {
        if excluded.contains(id) { excluded.remove(id) } else { excluded.insert(id) }
    }

    /// Applies the plan. `closeTabs` is called for connections about to be replaced.
    /// Returns the number of imported connections, saved passwords and password-save failures.
    func apply(to store: ConnectionStore, closeTabs: ([UUID]) -> Void) throws
        -> (imported: Int, passwordsSaved: Int, passwordFailures: Int) {
        guard let plan = plan(existing: store.root) else { return (0, 0, 0) }
        closeTabs(plan.deletions)
        var saved = 0, failures = 0
        for id in plan.deletions {
            do {
                try store.delete(id)
            } catch ConnectionStoreError.nodeNotFound {
                continue   // already gone: nothing to replace
            } catch {
                // The tree already lost the node; only removing its saved password failed (a denied
                // Keychain prompt, for example). Finishing the import keeps the tree and the file consistent.
                failures += 1
            }
        }
        for addition in plan.additions {
            try store.add(addition.node, to: addition.parent)
        }
        try store.save()
        if savePasswords {
            for (id, password) in plan.passwords {
                do { try store.credentials.setPassword(password, for: id); saved += 1 } catch { failures += 1 }
            }
        }
        return (plan.importedConnections, saved, failures)
    }
}

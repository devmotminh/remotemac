import ConnectionKit
import SwiftUI
import UniformTypeIdentifiers

/// State of the Export sheet.
@MainActor
final class ExportModel: ObservableObject {
    struct Scope: Identifiable, Hashable {
        /// nil = the whole tree.
        let id: UUID?
        let title: String
    }

    let scopes: [Scope]
    @Published var scope: UUID?
    @Published var encryptPasswords = true
    @Published var passphrase = ""
    @Published var confirmation = ""
    @Published private(set) var errorMessage: String?
    private let store: ConnectionStore

    init(store: ConnectionStore, preselectedFolder: UUID?) {
        self.store = store
        let all = TreeQueries.connections(in: store.root)
        var scopes = [Scope(id: nil, title: "All connections (\(Self.describe(all)))")]
        for entry in TreeQueries.folderPaths(in: store.root) {
            guard let node = TreeQueries.find(entry.folder.id, in: store.root) else { continue }
            let inside = TreeQueries.connections(in: [node])
            scopes.append(Scope(id: entry.folder.id, title: "Folder: \(TreeQueries.displayPath(entry.path)) (\(Self.describe(inside)))"))
        }
        self.scopes = scopes
        scope = preselectedFolder.flatMap { id in scopes.contains { $0.id == id } ? id : nil }
    }

    private static func describe(_ connections: [Connection]) -> String {
        let macs = connections.filter { $0.kind == .screenSharing }.count
        let windows = connections.count - macs
        return macs == 0 ? "\(windows) Windows" : "\(windows) Windows, \(macs) Mac"
    }

    var strength: PassphraseStrength { PassphraseStrength.evaluate(passphrase) }
    var passphrasesMatch: Bool { !confirmation.isEmpty && passphrase == confirmation }

    var canExport: Bool {
        guard !nodes.isEmpty else { return false }
        return !encryptPasswords || (strength.isAcceptable && passphrasesMatch)
    }

    private var nodes: [TreeNode] {
        guard let scope else { return store.root }
        return TreeQueries.find(scope, in: store.root).map { [$0] } ?? []
    }

    /// Builds the file contents. Passwords are read from the Keychain only when they will be encrypted.
    func makeData() throws -> Data {
        let nodes = self.nodes
        guard encryptPasswords else {
            return try RemoteMacExporter.export(nodes, passwords: nil, passphrase: nil)
        }
        var passwords: [UUID: String] = [:]
        for connection in TreeQueries.connections(in: nodes) where connection.kind == .rdp {
            if let password = try store.credentials.password(for: connection.id) { passwords[connection.id] = password }
        }
        return try RemoteMacExporter.export(nodes, passwords: passwords, passphrase: passphrase)
    }

    /// Asks where to save, then writes the file. Returns the URL written, or nil when cancelled.
    func export() -> URL? {
        errorMessage = nil
        let panel = NSSavePanel()
        panel.title = "Export Connections"
        panel.nameFieldStringValue = "RemoteMac Connections.remotemac"
        if let type = UTType(filenameExtension: "remotemac") { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            try makeData().write(to: url, options: .atomic)
            return url
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }
}

/// File ▸ Export…: the whole tree or one folder, with passwords encrypted under a team passphrase, or none.
struct ExportView: View {
    @ObservedObject var model: ExportModel
    let onDone: (URL?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Export Connections").font(.title3.weight(.semibold))
                Text("Share the connection list with your team").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                        GridRow {
                            Text("Export").foregroundStyle(.secondary)
                            Picker("Export", selection: $model.scope) {
                                ForEach(model.scopes) { Text($0.title).tag($0.id) }
                            }
                            .labelsHidden()
                        }
                        GridRow {
                            Text("Format").foregroundStyle(.secondary)
                            Text("RemoteMac file (.remotemac)")
                        }
                    }
                    passwordsSection
                    Notice(systemImage: "macmini", color: .purple,
                           text: "Mac entries are included with name, host, username and folder. They never carry a password.")
                    if model.encryptPasswords {
                        Notice(systemImage: "exclamationmark.triangle.fill", color: .orange,
                               text: "Share the passphrase out-of-band. Tell it in person or send it through a different channel than the file (never in the same chat or email). Anyone with both can read every password, and a lost passphrase can't be recovered.")
                        Text("Passwords and the whole list are encrypted with AES-256-GCM; the key is derived from the passphrase with PBKDF2-SHA256 (600,000 iterations).")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if let message = model.errorMessage {
                        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    }
                }
                .padding(20)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { onDone(nil) }.keyboardShortcut(.cancelAction)
                Button("Export…") {
                    if let url = model.export() { onDone(url) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canExport)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(width: 560, height: 600)
    }

    private var passwordsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Passwords").font(.headline)
            Picker("Passwords", selection: $model.encryptPasswords) {
                VStack(alignment: .leading) {
                    Text("Encrypt passwords with a team passphrase")
                    Text("Teammates enter the same passphrase when importing.").font(.caption).foregroundStyle(.secondary)
                }.tag(true)
                VStack(alignment: .leading) {
                    Text("Export without passwords")
                    Text("Teammates type each password once; it's then kept in their Keychain.").font(.caption).foregroundStyle(.secondary)
                }.tag(false)
            }
            .pickerStyle(.radioGroup).labelsHidden()

            if model.encryptPasswords {
                VStack(alignment: .leading, spacing: 8) {
                    SecureField("Team passphrase", text: $model.passphrase)
                    StrengthMeter(strength: model.strength)
                    SecureField("Confirm passphrase", text: $model.confirmation)
                    if !model.confirmation.isEmpty {
                        Label(model.passphrasesMatch ? "Passphrases match" : "Passphrases don't match",
                              systemImage: model.passphrasesMatch ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .font(.caption).foregroundStyle(model.passphrasesMatch ? .green : .red)
                    }
                }
                .padding(.leading, 20)
                .frame(maxWidth: 380)
            }
        }
    }
}

private struct StrengthMeter: View {
    let strength: PassphraseStrength

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 3) {
                ForEach(1...3, id: \.self) { level in
                    Capsule().fill(level <= strength.rawValue ? color : Color.secondary.opacity(0.2)).frame(height: 4)
                }
            }
            .frame(width: 120)
            Text(strength == .empty ? "Tip: 4+ random words beat one complex word." : "\(strength.label) · Tip: 4+ random words beat one complex word.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Passphrase strength \(strength.label)")
    }

    private var color: Color {
        switch strength {
        case .empty, .weak: return .red
        case .fair: return .orange
        case .strong: return .green
        }
    }
}

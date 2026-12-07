import ConnectionKit
import InputEngine
import SwiftUI

/// Connection editor sheet (create, edit) and folder defaults editor. Every inheritable field has an
/// Inherited / Custom toggle; inherited values show greyed with their source ("from Prod").
struct ConnectionEditorView: View {
    @ObservedObject var model: ConnectionEditorModel
    let onDone: (UUID?) -> Void
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    connectionSection
                    if model.isFolder || model.kind == .rdp {
                        credentialsSection
                        displaySection
                        inputSection
                        redirectionSection
                    } else {
                        macSection
                    }
                    Text("Inherited values resolve: \(model.resolutionOrder).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(20)
            }
            Divider()
            footer
        }
        .frame(width: 560, height: 640)
        .onChange(of: model.parentID) { model.seedInheritedValues() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(model.title).font(.title3.weight(.semibold))
            if let path = model.folderChoices.first(where: { $0.id == model.parentID })?.path {
                Text("\(model.name.isEmpty ? "Untitled" : model.name) · inherits from \(path)")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    private var footer: some View {
        HStack {
            if let message = errorMessage ?? model.validationError, !model.name.isEmpty || errorMessage != nil {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange).lineLimit(2)
            }
            Spacer()
            Button("Cancel") { onDone(nil) }.keyboardShortcut(.cancelAction)
            Button(model.isNew ? "Create" : "Save") { save() }
                .keyboardShortcut(.defaultAction)
                .disabled(model.validationError != nil)
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    private func save() {
        do {
            let id = try model.save()
            onDone(id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Sections

    private var connectionSection: some View {
        EditorSection(title: model.isFolder ? "Folder" : "Connection") {
            if !model.isFolder {
                FieldRow("Type") {
                    Picker("Type", selection: $model.kind) {
                        Text("Windows (RDP)").tag(ConnectionKind.rdp)
                        Text("Mac (Screen Sharing)").tag(ConnectionKind.screenSharing)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                }
            }
            FieldRow("Name") { TextField("Name", text: $model.name).labelsHidden() }
            FieldRow(model.isFolder ? "Parent" : "Folder") {
                Picker("Folder", selection: $model.parentID) {
                    Text("Top level").tag(UUID?.none)
                    ForEach(model.folderChoices, id: \.id) { choice in
                        Text(choice.path).tag(UUID?.some(choice.id))
                    }
                }
                .labelsHidden()
            }
            if !model.isFolder {
                FieldRow("Host") {
                    TextField(model.kind == .rdp ? "Host name or IP" : "Mac host name or IP", text: $model.host)
                        .labelsHidden()
                }
                if model.kind == .rdp {
                    InheritableRow("Port", field: $model.port, inherited: model.inheritedPort) {
                        TextField("3389", text: $model.port.value).labelsHidden().frame(width: 90)
                    } inheritedText: { $0 }
                    FieldRow("Tag") {
                        HStack {
                            TextField("None", text: $model.environmentTag).labelsHidden().frame(width: 110)
                            Text("Shown on the tab, e.g. PROD or TEST").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var credentialsSection: some View {
        EditorSection(title: "Credentials") {
            if model.isFolder {
                InheritableRow("Port", field: $model.port, inherited: model.inheritedPort) {
                    TextField("3389", text: $model.port.value).labelsHidden().frame(width: 90)
                } inheritedText: { $0 }
            }
            InheritableRow("Username", field: $model.username, inherited: model.inheritedUsername) {
                TextField("Username", text: $model.username.value).labelsHidden()
            } inheritedText: { $0.isEmpty ? "—" : $0 }
            InheritableRow("Domain", field: $model.domain, inherited: model.inheritedDomain) {
                TextField("Domain", text: $model.domain.value).labelsHidden()
            } inheritedText: { $0.isEmpty ? "—" : $0 }
            if !model.isFolder {
                FieldRow("Password") {
                    VStack(alignment: .leading, spacing: 4) {
                        SecureField(model.hasStoredPassword ? "Saved — type to replace" : "Password", text: $model.password)
                            .labelsHidden()
                            .onChange(of: model.password) { model.passwordDidChange() }
                        HStack {
                            Text("Saved in macOS Keychain — never written to the connections file")
                                .font(.caption).foregroundStyle(.secondary)
                            if model.hasStoredPassword {
                                Spacer()
                                Toggle("Forget saved password", isOn: $model.removeStoredPassword)
                                    .toggleStyle(.checkbox).font(.caption)
                            }
                        }
                    }
                }
            }
        }
    }

    private var displaySection: some View {
        EditorSection(title: "Display") {
            InheritableRow("Resolution", field: $model.dynamicResolution, inherited: model.inheritedDynamicResolution) {
                Picker("Resolution", selection: $model.dynamicResolution.value) {
                    Text("Fit window — dynamic").tag(true)
                    Text("Fixed at connect").tag(false)
                }
                .labelsHidden()
            } inheritedText: { $0 ? "Fit window — dynamic" : "Fixed at connect" }
            Text(model.dynamicResolution.value
                 ? "Resizing the window resizes the Windows desktop — no reconnect."
                 : "The desktop keeps the size of the window at connect time and is scaled to fit.")
                .font(.caption).foregroundStyle(.secondary).padding(.leading, 112)
        }
    }

    private var inputSection: some View {
        EditorSection(title: "Input") {
            InheritableRow("Keyboard", field: $model.inputMode, inherited: model.inheritedInputMode) {
                Picker("Keyboard mode", selection: $model.inputMode.value) {
                    Text("Auto (hybrid)").tag(KeyboardInputModeSetting.auto)
                    Text("Scancode").tag(KeyboardInputModeSetting.scancode)
                    Text("Unicode").tag(KeyboardInputModeSetting.unicode)
                }
                .pickerStyle(.segmented).labelsHidden()
            } inheritedText: { Self.modeName($0) }
            Text(Self.modeExplanation(model.inputMode.value))
                .font(.caption).foregroundStyle(.secondary).padding(.leading, 112)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var redirectionSection: some View {
        EditorSection(title: "Redirection") {
            InheritableRow("Clipboard", field: $model.clipboard, inherited: model.inheritedClipboard) {
                Toggle("Copy & paste text, images and files", isOn: $model.clipboard.value)
            } inheritedText: { $0 ? "On" : "Off" }
            InheritableRow("Audio", field: $model.audio, inherited: model.inheritedAudio) {
                Toggle("Play remote sound on this Mac", isOn: $model.audio.value)
            } inheritedText: { $0 ? "On" : "Off" }
            InheritableRow("UDP", field: $model.udp, inherited: model.inheritedUDP) {
                Toggle("Use UDP transport when the server allows it", isOn: $model.udp.value)
            } inheritedText: { $0 ? "On" : "Off" }
        }
    }

    private var macSection: some View {
        EditorSection(title: "Screen Sharing") {
            InheritableRow("Username", field: $model.username, inherited: model.inheritedUsername) {
                TextField("Username", text: $model.username.value).labelsHidden()
            } inheritedText: { $0.isEmpty ? "—" : $0 }
            let user = model.username.value.trimmingCharacters(in: .whitespaces)
            let url = ScreenSharingURL.make(host: model.host.isEmpty ? "host" : model.host, username: user.isEmpty ? nil : user)
            VStack(alignment: .leading, spacing: 6) {
                Text("Opens in Apple's Screen Sharing app, in its own window.")
                Text("RemoteMac launches \(url.absoluteString). Screen Sharing keeps the password in its own Keychain entry and offers High Performance mode when both Macs support it. Keyboard, clipboard and resolution are handled by Screen Sharing.")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private static func modeName(_ mode: KeyboardInputModeSetting) -> String {
        KeyboardInputMode(rawValue: mode.rawValue)?.displayName ?? mode.rawValue
    }

    private static func modeExplanation(_ mode: KeyboardInputModeSetting) -> String {
        KeyboardInputMode(rawValue: mode.rawValue)?.explanation ?? ""
    }
}

// MARK: Building blocks

struct EditorSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            VStack(alignment: .leading, spacing: 10) { content }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
        }
    }
}

struct FieldRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    init(_ label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).frame(width: 100, alignment: .trailing).foregroundStyle(.secondary)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A row with the Inherited / Custom toggle. Inherited shows the resolved value in grey italics with its source.
struct InheritableRow<Value: Equatable, Editor: View>: View {
    let label: String
    @Binding var field: Inheritable<Value>
    let inherited: InheritedValue<Value>
    @ViewBuilder let editor: Editor
    let inheritedText: (Value) -> String

    init(_ label: String, field: Binding<Inheritable<Value>>, inherited: InheritedValue<Value>,
         @ViewBuilder editor: () -> Editor, inheritedText: @escaping (Value) -> String) {
        self.label = label
        self._field = field
        self.inherited = inherited
        self.editor = editor()
        self.inheritedText = inheritedText
    }

    var body: some View {
        FieldRow(label) {
            HStack(spacing: 8) {
                if field.isCustom {
                    editor
                } else {
                    Text(inheritedText(inherited.value)).italic().foregroundStyle(.secondary)
                    Text(inherited.source.map { "from \($0)" } ?? "default")
                        .font(.caption).foregroundStyle(.tertiary)
                }
                Spacer(minLength: 4)
                Button {
                    if field.isCustom {
                        field.isCustom = false
                        field.value = inherited.value
                    } else {
                        field.value = inherited.value
                        field.isCustom = true
                    }
                } label: {
                    if field.isCustom {
                        Text("Custom")
                    } else {
                        Label("Inherited", systemImage: "link")
                    }
                }
                .controlSize(.small)
                .help(field.isCustom ? "Use the value from the folder instead" : "Set a value for this item only")
                .accessibilityLabel("\(label): \(field.isCustom ? "Custom" : "Inherited")")
            }
        }
    }
}

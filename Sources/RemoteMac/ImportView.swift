import ConnectionKit
import SwiftUI
import UniformTypeIdentifiers

/// File ▸ Import…: choose file → unlock → review, then import into the store and the Keychain.
struct ImportView: View {
    @ObservedObject var model: ImportModel
    let existingRoot: () -> [TreeNode]
    let window: () -> NSWindow?
    /// Called with nil on cancel, or after a successful import.
    let onImport: (ImportModel?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Import Connections").font(.title3.weight(.semibold))
                Text("From mRemoteNG, Remote Desktop (.rdp) files or a RemoteMac export").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 10)
            StepIndicator(step: model.step)
                .padding(.horizontal, 20).padding(.bottom, 12)
            Divider()
            Group {
                switch model.step {
                case .choose: chooseStep
                case .unlock: unlockStep
                case .review: reviewStep
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            footer.padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(width: 580, height: 600)
    }

    // MARK: Steps

    private var chooseStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            fileCard
            DropZone { urls in model.load(urls) }
            Text("Accepted: confCons.xml (mRemoteNG 1.7x), *.rdp (one or many), *.remotemac")
                .font(.caption).foregroundStyle(.secondary)
            errorLabel
        }
    }

    private var unlockStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            fileCard
            VStack(alignment: .leading, spacing: 6) {
                if model.source == .mRemoteNG {
                    Text("This file uses a custom master password.").font(.headline)
                    Text("The mRemoteNG default password didn't work, so enter the one your team set to decrypt the saved passwords.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("This export is encrypted.").font(.headline)
                    Text("Enter the team passphrase it was exported with. It was shared with you separately from the file.")
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            SecureField(model.source?.unlockPrompt ?? "Password", text: $model.secret)
                .onSubmit { model.unlock() }
                .frame(maxWidth: 320)
            errorLabel
        }
    }

    private var reviewStep: some View {
        let plan = model.plan(existing: existingRoot())
        return VStack(alignment: .leading, spacing: 12) {
            if model.result?.usedDefaultMasterPassword == true {
                Notice(systemImage: "exclamationmark.shield", color: .orange,
                       text: "This file was protected only by mRemoteNG's default master password, so anyone with the file can read its passwords. Store it safely or delete it after importing.")
            }
            if let warnings = model.result?.warnings, !warnings.isEmpty {
                DisclosureGroup("\(warnings.count) warning\(warnings.count == 1 ? "" : "s")") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(warnings.enumerated()), id: \.offset) { Text($0.element).font(.caption) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 70)
                }
                .foregroundStyle(.orange)
            }
            List {
                OutlineGroup(model.reviewTree, children: \.children) { node in
                    HStack(spacing: 8) {
                        Toggle("", isOn: Binding(get: { !model.excluded.contains(node.id) }, set: { _ in model.toggle(node.id) }))
                            .toggleStyle(.checkbox).labelsHidden()
                        Image(systemName: node.isFolder ? "folder" : node.isMac ? "macmini" : "pc")
                            .foregroundStyle(node.isMac ? Color.purple : node.isFolder ? Color.accentColor : Color.secondary)
                        Text(node.name)
                        Spacer()
                        Text(node.detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: false))
            .frame(minHeight: 150)

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Import into").foregroundStyle(.secondary)
                    HStack {
                        Picker("Import into", selection: $model.intoNewFolder) {
                            Text("New folder").tag(true)
                            Text("Top level (merge folders)").tag(false)
                        }
                        .labelsHidden().fixedSize()
                        if model.intoNewFolder {
                            TextField("Folder name", text: $model.newFolderName).frame(width: 170)
                        }
                    }
                }
                GridRow {
                    Text("If already exists").foregroundStyle(.secondary)
                    Picker("If already exists", selection: $model.duplicates) {
                        Text("Skip (same host + username)").tag(ImportPlanner.DuplicatePolicy.skip)
                        Text("Replace").tag(ImportPlanner.DuplicatePolicy.replace)
                        Text("Keep both").tag(ImportPlanner.DuplicatePolicy.keepBoth)
                    }
                    .labelsHidden().fixedSize()
                }
            }
            if let plan, !plan.passwords.isEmpty {
                Toggle("Save \(plan.passwords.count) Windows password\(plan.passwords.count == 1 ? "" : "s") to macOS Keychain",
                       isOn: $model.savePasswords)
            }
            if model.macCount > 0 {
                Text("\(model.macCount) Mac entr\(model.macCount == 1 ? "y keeps" : "ies keep") name, host, username and folder only; Screen Sharing asks for the password once and saves it itself.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let plan, plan.skippedDuplicates > 0 || !plan.deletions.isEmpty {
                Text(plan.skippedDuplicates > 0
                     ? "\(plan.skippedDuplicates) connection\(plan.skippedDuplicates == 1 ? "" : "s") already exist and will be skipped."
                     : "\(plan.deletions.count) existing connection\(plan.deletions.count == 1 ? "" : "s") will be replaced.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            errorLabel
        }
    }

    // MARK: Pieces

    @ViewBuilder private var fileCard: some View {
        HStack(spacing: 12) {
            Image(systemName: model.files.isEmpty ? "doc.badge.plus" : "doc.text")
                .font(.system(size: 26)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.files.isEmpty ? "No file chosen" : model.fileSummary).font(.headline)
                Text(sourceLabel).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(model.files.isEmpty ? "Choose File…" : "Change…") { model.chooseFiles(in: window()) }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
    }

    private var sourceLabel: String {
        switch model.source {
        case .mRemoteNG?: return "mRemoteNG connections file"
        case .rdpFiles?: return "Remote Desktop file\(model.files.count == 1 ? "" : "s")"
        case .remoteMac?: return "RemoteMac export"
        case nil: return "mRemoteNG .xml, .rdp or .remotemac"
        }
    }

    @ViewBuilder private var errorLabel: some View {
        if let message = model.errorMessage {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footer: some View {
        HStack {
            if model.step != .choose {
                Button("Back") { model.back() }
            }
            Spacer()
            Button("Cancel") { onImport(nil) }.keyboardShortcut(.cancelAction)
            switch model.step {
            case .choose:
                Button("Continue") {}.disabled(true)
            case .unlock:
                Button("Unlock") { model.unlock() }.keyboardShortcut(.defaultAction)
            case .review:
                let count = model.plan(existing: existingRoot())?.importedConnections ?? 0
                Button("Import \(count) Connection\(count == 1 ? "" : "s")") { onImport(model) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(count == 0)
            }
        }
    }
}

private struct StepIndicator: View {
    let step: ImportModel.Step

    var body: some View {
        HStack(spacing: 14) {
            item(1, "Choose file", done: step != .choose, current: step == .choose)
            item(2, "Unlock", done: step == .review, current: step == .unlock)
            item(3, "Review", done: false, current: step == .review)
        }
        .font(.caption)
    }

    private func item(_ number: Int, _ title: String, done: Bool, current: Bool) -> some View {
        HStack(spacing: 5) {
            ZStack {
                Circle().fill(current || done ? Color.accentColor : Color.secondary.opacity(0.25)).frame(width: 18, height: 18)
                if done { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white) }
                else { Text("\(number)").font(.system(size: 10, weight: .bold)).foregroundStyle(current ? .white : .secondary) }
            }
            Text(title).foregroundStyle(current ? .primary : .secondary)
        }
    }
}

private struct DropZone: View {
    let onDrop: ([URL]) -> Void
    @State private var targeted = false

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "tray.and.arrow.down").font(.system(size: 22))
            Text("Or drop a confCons.xml, a .remotemac file, or one or many .rdp files here")
                .font(.callout).multilineTextAlignment(.center)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, minHeight: 110)
        .background(RoundedRectangle(cornerRadius: 10).fill(targeted ? Color.accentColor.opacity(0.08) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6]))
            .foregroundStyle(targeted ? Color.accentColor : Color.secondary.opacity(0.5)))
        .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
            let group = DispatchGroup()
            var urls: [URL] = []
            let lock = NSLock()
            for provider in providers {
                group.enter()
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url { lock.lock(); urls.append(url); lock.unlock() }
                    group.leave()
                }
            }
            group.notify(queue: .main) { onDrop(urls.sorted { $0.path < $1.path }) }
            return true
        }
    }
}

struct Notice: View {
    let systemImage: String
    let color: Color
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage).foregroundStyle(color).font(.system(size: 16))
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(color.opacity(0.1)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(color.opacity(0.35)))
    }
}

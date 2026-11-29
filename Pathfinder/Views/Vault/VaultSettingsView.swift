import SwiftUI
import AppKit

/// Settings > Vault: connection, sync behaviour, sources.
struct VaultSettingsView: View {
    @Environment(VaultSettings.self) private var settings
    @Environment(VaultSyncManager.self) private var vault
    @State private var tokenInput = ""
    @State private var sshPassword = ""
    @State private var sshPassphrase = ""
    @State private var steps: [VaultTestStep] = []
    @State private var testing = false
    @State private var confirmDisconnect = false

    var body: some View {
        @Bindable var s = settings
        Form {
            Section {
                TextField("Name", text: $s.displayName, prompt: Text("My vault"))
                Picker("Connection", selection: $s.mode) {
                    ForEach(VaultConnectionMode.allCases) { Text($0.title).tag($0) }
                }
                if s.mode == .https { httpsFields } else { tunnelFields }
                tokenFields
                HStack {
                    Button { Task { await test() } } label: {
                        if testing { ProgressView().controlSize(.small) } else { Text("Test connection") }
                    }.disabled(testing || !s.isConfigured && !s.hasToken)
                    Spacer()
                    Button("Disconnect…", role: .destructive) { confirmDisconnect = true }.disabled(!s.hasToken)
                }
                ForEach(steps) { step in stepRow(step) }
            } header: {
                Text("Server")
            } footer: {
                Text(s.mode == .sshTunnel
                     ? "Pathfinder opens its own SSH tunnel (separate from the VPN) to the port vaultvid listens on at the server's own 127.0.0.1. Plain HTTP only ever goes to this Mac's loopback, inside that tunnel."
                     : "HTTPS only. For a server with its own certificate (--tls-self-signed), the certificate fingerprint is saved after you confirm it once, and any other certificate is refused.")
                    .font(.caption)
            }

            Section {
                Picker("Mode", selection: $s.syncMode) {
                    Text("Copy: keep originals").tag(VaultSyncMode.copy)
                    Text("Move: delete originals after upload").tag(VaultSyncMode.move)
                }
                if s.syncMode == .move {
                    Toggle("Delete the original after a verified upload", isOn: $s.deleteAfterUpload)
                    Picker("How", selection: $s.deleteMode) {
                        Text("Move to the Trash").tag(VaultDeleteMode.trash)
                        Text("Delete permanently").tag(VaultDeleteMode.permanent)
                    }.disabled(!s.deleteAfterUpload)
                    Picker("When", selection: $s.deleteDelayHours) {
                        Text("Right away").tag(0); Text("After 1 hour").tag(1); Text("After 24 hours").tag(24); Text("After 7 days").tag(168)
                    }.disabled(!s.deleteAfterUpload)
                    if s.deleteAfterUpload && s.deleteMode == .permanent {
                        Label("Permanent deletion cannot be undone, and on an SSD a deleted file is not securely erased.", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(Theme.warnText)
                    }
                }
                Stepper("Files at once: \(s.concurrency)", value: $s.concurrency, in: 1...3)
                HStack {
                    Text("Speed limit")
                    Spacer()
                    TextField("", value: $s.bandwidthKBps, format: .number).frame(width: 80).multilineTextAlignment(.trailing)
                    Text("KB/s (0 = no limit)").foregroundStyle(.secondary)
                }
                Toggle("Use the file name as the title in the vault", isOn: $s.titleFromName)
            } header: {
                Text("Syncing")
            } footer: {
                Text("A file is only deleted after the server confirmed it, the size and hash match, and the file did not change while it was sent. This is not a secure erase.").font(.caption)
            }

            Section {
                Toggle("Send to the vault after a download finishes", isOn: $s.sendAfterDownload)
                Toggle("Watch folders for new files", isOn: $s.watchEnabled)
                    .onChange(of: s.watchEnabled) { _, _ in applyWatch() }
                ForEach(s.watchFolders, id: \.self) { folder in
                    HStack {
                        Image(systemName: "folder"); Text(folder).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button { s.watchFolders.removeAll { $0 == folder }; applyWatch() } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain)
                    }
                }
                Button("Add a folder to watch…") { addWatchFolder() }
                Stepper("A new file waits until it stops growing for \(s.watchStableSeconds) s", value: $s.watchStableSeconds, in: 2...120)
                TextField("File types", text: $s.extensionsText, prompt: Text(VaultFilter.defaultExtensions.joined(separator: ", ")))
                TextField("Skip names matching", text: $s.excludeText, prompt: Text("*sample*, *.nfo"))
                HStack {
                    Text("Skip files smaller than"); Spacer()
                    TextField("", value: $s.minSizeMB, format: .number).frame(width: 60).multilineTextAlignment(.trailing); Text("MB")
                }
                Toggle("Ignore hidden and system files", isOn: $s.ignoreHidden)
            } header: {
                Text("Sources")
            } footer: {
                Text("Symbolic links are never followed, and only what you choose is read. Temporary files such as .part and .crdownload are always skipped.").font(.caption)
            }

            Section("Privacy") {
                Toggle("Notifications for finished batches and problems", isOn: $s.notify)
                Toggle("Hide file names in the log", isOn: $s.maskNamesInLog)
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Disconnect from this vault?", isPresented: $confirmDisconnect) {
            Button("Disconnect", role: .destructive) {
                settings.disconnect(); steps = []
                Task { await vault.credentialsChanged() }
            }
        } message: { Text("The token and the SSH secrets are removed from the Keychain. Nothing in the vault changes.") }
        .alert("Trust this certificate?", isPresented: Binding(get: { vault.certificateOffer != nil }, set: { if !$0 { vault.certificateOffer = nil } })) {
            Button("Trust and save") {
                if let fp = vault.certificateOffer, let hex = VaultAddress.normalizedFingerprint(fp) { settings.pinnedFingerprint = hex }
                vault.certificateOffer = nil
                Task { await test() }
            }
            Button("Cancel", role: .cancel) { vault.certificateOffer = nil }
        } message: {
            Text("The server presented a certificate your Mac does not know. Compare this SHA-256 fingerprint with the one the server prints at startup before trusting it:\n\n\(vault.certificateOffer ?? "")")
        }
    }

    // MARK: Fields

    @ViewBuilder private var httpsFields: some View {
        @Bindable var s = settings
        TextField("Address", text: $s.address, prompt: Text("https://vault.example.lan:8443"))
            .onChange(of: s.address) { _, _ in Task { await vault.credentialsChanged() } }
        if let problem = addressProblem { Text(problem).font(.caption).foregroundStyle(Theme.dangerText) }
        HStack {
            TextField("Pinned certificate (SHA-256)", text: $s.pinnedFingerprint, prompt: Text("empty = system trust only"))
                .font(.system(.body, design: .monospaced))
            if !s.pinnedFingerprint.isEmpty { Button("Clear") { s.pinnedFingerprint = "" } }
        }
    }

    @ViewBuilder private var tunnelFields: some View {
        @Bindable var t = settings.tunnel
        TextField("SSH server", text: $t.host, prompt: Text("vault.example.lan"))
        HStack {
            TextField("User", text: $t.username)
            TextField("SSH port", value: $t.sshPort, format: .number.grouping(.never)).frame(width: 80)
        }
        HStack {
            TextField("vaultvid port on the server", value: $t.remotePort, format: .number.grouping(.never))
            TextField("Local port", value: $t.localPort, format: .number.grouping(.never)).frame(width: 90)
        }
        Picker("Sign in with", selection: $t.authMethod) {
            Text("Key on this Mac").tag(VPNAuthMethod.localKey); Text("Password").tag(VPNAuthMethod.password)
        }
        if t.authMethod == .localKey {
            HStack {
                TextField("Key file", text: $t.localKeyPath)
                Menu("Choose") { ForEach(VPNSettings.discoverLocalKeys(), id: \.self) { p in Button((p as NSString).lastPathComponent) { t.localKeyPath = p } } }.fixedSize()
            }
            SecureField(t.hasLocalKeyPassphrase ? "Key passphrase (saved)" : "Key passphrase (if it has one)", text: $sshPassphrase)
                .onSubmit { t.saveLocalKeyPassphrase(sshPassphrase); sshPassphrase = "" }
            if !sshPassphrase.isEmpty { Button("Save passphrase") { t.saveLocalKeyPassphrase(sshPassphrase); sshPassphrase = "" } }
        } else {
            SecureField(t.hasPassword ? "Password (saved)" : "Password", text: $sshPassword).onSubmit { t.savePassword(sshPassword); sshPassword = "" }
            if !sshPassword.isEmpty { Button("Save password") { t.savePassword(sshPassword); sshPassword = "" } }
        }
        if let m = t.missingField { Text(m).font(.caption).foregroundStyle(.secondary) }
    }

    @ViewBuilder private var tokenFields: some View {
        HStack {
            SecureField(settings.hasToken ? "Token saved in the Keychain" : "Token (role: uploader)", text: $tokenInput, prompt: Text(settings.hasToken ? "Paste a new token to replace it" : "vvt_…"))
                .onSubmit { saveToken() }
            if !tokenInput.isEmpty { Button("Save token") { saveToken() } }
        }
    }

    private func stepRow(_ step: VaultTestStep) -> some View {
        HStack(alignment: .top) {
            switch step.result {
            case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success)
            case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.danger)
            case .skipped: Image(systemName: "minus.circle").foregroundStyle(.secondary)
            }
            VStack(alignment: .leading) {
                Text(step.title).fontWeight(.semibold)
                switch step.result {
                case .ok(let d): Text(d).foregroundStyle(.secondary)
                case .failed(let m): Text(m).foregroundStyle(Theme.dangerText)
                case .skipped: EmptyView()
                }
            }.font(.callout)
        }
    }

    private var addressProblem: String? {
        guard !settings.address.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        do { let url = try VaultAddress.validate(settings.address); return url.scheme == "https" ? nil : "Direct connections must use https://." }
        catch { return (error as? VaultError)?.localizedDescription }
    }

    // MARK: Actions

    private func saveToken() {
        settings.saveToken(tokenInput)
        tokenInput = ""
        Task { await vault.credentialsChanged() }
    }

    private func test() async {
        testing = true
        defer { testing = false }
        await vault.credentialsChanged()
        steps = await vault.testConnection(tunnelNeeded: settings.mode == .sshTunnel)
    }

    private func addWatchFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = true
        panel.prompt = "Watch"
        if panel.runModal() == .OK {
            for u in panel.urls where !settings.watchFolders.contains(u.path) { settings.watchFolders.append(u.path) }
            applyWatch()
        }
    }

    private func applyWatch() { vault.configureWatch(folders: settings.watchFolders, enabled: settings.watchEnabled && settings.isConfigured) }
}

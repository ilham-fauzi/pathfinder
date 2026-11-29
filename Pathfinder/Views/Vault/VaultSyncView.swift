import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The Vault Sync tab: queue, progress, history and files waiting to be deleted.
struct VaultSyncView: View {
    @Environment(VaultSyncManager.self) private var vault
    @Environment(VaultSettings.self) private var settings
    @State private var tab: Panel = .queue
    @State private var pending: PreviewRequest?
    @State private var dropping = false

    enum Panel: String, CaseIterable, Identifiable {
        case queue = "Queue", history = "History", deletions = "Waiting to delete"
        var id: String { rawValue }
    }

    struct PreviewRequest: Identifiable { let id = UUID(); let roots: [URL] }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if !settings.isConfigured {
                setupPrompt
            } else {
                summaryBar
                Divider()
                Group {
                    switch tab {
                    case .queue: queue
                    case .history: VaultHistoryList()
                    case .deletions: VaultDeletionList()
                    }
                }
            }
        }
        .background(Theme.bg)
        .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
            Task {
                var urls: [URL] = []
                for p in providers {
                    if let item = try? await p.loadItem(forTypeIdentifier: UTType.fileURL.identifier), let data = item as? Data,
                       let url = URL(dataRepresentation: data, relativeTo: nil) { urls.append(url) }
                }
                if !urls.isEmpty { pending = PreviewRequest(roots: urls) }
            }
            return true
        }
        .overlay { if dropping { RoundedRectangle(cornerRadius: 10).stroke(Theme.accent, style: StrokeStyle(lineWidth: 2, dash: [6])).padding(6).allowsHitTesting(false) } }
        .sheet(item: $pending) { VaultPreviewSheet(roots: $0.roots) { pending = nil } }
        .task(id: settings.isConfigured) {
            // Keep the status light honest while this tab is on screen.
            while !Task.isCancelled && settings.isConfigured {
                await vault.refreshConnection()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            VaultStatusLight()
            Text(settings.displayName.isEmpty ? "Vault" : settings.displayName).font(.system(size: 15, weight: .semibold))
            Spacer()
            Button { choose() } label: { Label("Add files…", systemImage: "plus") }
                .buttonStyle(PrimaryButtonStyle(height: 30))
                .disabled(!settings.isConfigured)
            if vault.isPaused {
                Button { vault.resumeAll() } label: { Label("Resume", systemImage: "play.fill") }.buttonStyle(SecondaryButtonStyle(height: 30))
            } else {
                Button { vault.pauseAll() } label: { Label("Pause", systemImage: "pause.fill") }.buttonStyle(SecondaryButtonStyle(height: 30))
                    .disabled(vault.items.allSatisfy { !$0.status.isActive })
            }
            Button { SettingsTab.open(.vault) } label: { Image(systemName: "gearshape") }
                .buttonStyle(IconButtonStyle()).accessibilityLabel("Vault settings")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Theme.surface)
    }

    private var setupPrompt: some View {
        VStack(spacing: 12) {
            Image(systemName: "externaldrive.badge.icloud").font(.system(size: 40)).foregroundStyle(Theme.text3)
            Text("Connect a vaultvid server").font(.system(size: 15, weight: .semibold))
            Text("Send videos from this Mac to your encrypted vault. Set the server address and an uploader token first.")
                .font(.system(size: 13)).foregroundStyle(Theme.text2).multilineTextAlignment(.center).frame(maxWidth: 380)
            Button("Open Vault settings") { SettingsTab.open(.vault) }.buttonStyle(PrimaryButtonStyle())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var summaryBar: some View {
        let s = vault.summary
        return VStack(spacing: 6) {
            if let blocked = vault.blocked {
                Label(blocked, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12.5)).foregroundStyle(Theme.warnText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8).background(Theme.warnSoft, in: RoundedRectangle(cornerRadius: 8))
            }
            HStack(spacing: 16) {
                Picker("", selection: $tab) {
                    ForEach(Panel.allCases) { p in
                        Text(p == .deletions && !vault.pendingDeletions.isEmpty ? "\(p.rawValue) (\(vault.pendingDeletions.count))" : p.rawValue).tag(p)
                    }
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 360)
                Spacer()
                stat("\(s.active + s.waiting)", "waiting")
                stat("\(s.done)", "done")
                stat("\(s.failed)", "failed", warn: s.failed > 0)
                stat(VaultFormat.bytes(s.sentBytes), "sent")
                if s.averageSpeed > 1 { stat(VaultFormat.speed(s.averageSpeed), "average") }
                Button("Clear finished") { vault.clearFinished() }.buttonStyle(.plain).font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Theme.accentText)
                if s.failed > 0 {
                    Button("Retry failed") { vault.retryFailed() }.buttonStyle(.plain).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.accentText)
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(Theme.surface)
    }

    private func stat(_ value: String, _ label: String, warn: Bool = false) -> some View {
        VStack(spacing: 0) {
            Text(value).font(.system(size: 13, weight: .semibold)).foregroundStyle(warn ? Theme.dangerText : Theme.text)
            Text(label).font(.system(size: 10.5)).foregroundStyle(Theme.text3)
        }
    }

    // MARK: Queue

    private var queue: some View {
        Group {
            if vault.items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray").font(.system(size: 32)).foregroundStyle(Theme.text3)
                    Text("Nothing in the queue").font(.system(size: 14, weight: .semibold))
                    Text("Choose files or a folder, or drop them here. Preview shows what will be sent before anything starts.")
                        .font(.system(size: 12.5)).foregroundStyle(Theme.text2).multilineTextAlignment(.center).frame(maxWidth: 360)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(vault.items) { VaultItemRow(item: $0) }
                    .listStyle(.plain)
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Preview"
        panel.message = "Choose files or folders to send to the vault"
        if panel.runModal() == .OK { pending = PreviewRequest(roots: panel.urls) }
    }
}

// MARK: - Status light

struct VaultStatusLight: View {
    @Environment(VaultSyncManager.self) private var vault

    var body: some View {
        let (color, text) = describe
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 9, height: 9)
            Text(text).font(.system(size: 12.5)).foregroundStyle(Theme.text2)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Vault status: \(text)")
    }

    private var describe: (Color, String) {
        switch vault.connection {
        case .online(let v): return (Theme.success, v.isEmpty ? "Online" : "Online · vaultvid \(v)")
        case .offline(let m): return (Theme.danger, "Offline · \(m)")
        case .locked: return (Theme.warn, "Server locked or busy")
        case .uploadsOff: return (Theme.warn, "Uploads are off on the server")
        case .authFailed: return (Theme.danger, "Token problem")
        case .certificate: return (Theme.danger, "Certificate problem")
        case .checking: return (Theme.text3, "Checking…")
        case .notConfigured: return (Theme.text3, "Not set up")
        case .unknown: return (Theme.text3, "Not checked yet")
        }
    }
}

// MARK: - Rows

struct VaultItemRow: View {
    let item: VaultItem
    @Environment(VaultSyncManager.self) private var vault

    var body: some View {
        HStack(spacing: 12) {
            icon.frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(item.name).font(.system(size: 13.5, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    Text(VaultFormat.bytes(item.size)).font(.system(size: 12)).foregroundStyle(Theme.text3)
                    Spacer(minLength: 0)
                }
                if item.status == .uploading {
                    TrayProgressBar(value: item.fraction)
                    HStack(spacing: 8) {
                        Text(phaseText).font(.system(size: 12)).foregroundStyle(Theme.accentText)
                        if item.speed > 1 { Text(VaultFormat.speed(item.speed)).font(.system(size: 12)).foregroundStyle(Theme.text2) }
                        if let eta = item.eta { Text("\(VaultFormat.duration(eta)) left").font(.system(size: 12)).foregroundStyle(Theme.text2) }
                    }
                } else {
                    Text(statusText).font(.system(size: 12)).foregroundStyle(statusColor).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            controls
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private var phaseText: String {
        switch item.phase {
        case .hashing: return "Checking file \(Int(item.fraction * 100))%"
        case .finishing: return "Finishing on the server…"
        default: return "Sending \(Int(item.fraction * 100))%"
        }
    }

    private var statusText: String {
        switch item.status {
        case .pending: return item.waitingNote ?? (item.retryAt != nil ? "Will try again shortly" : "Waiting")
        case .paused: return "Paused"
        case .done: return item.error ?? "Sent" + (item.mode == .move ? " · original kept" : "")
        case .duplicate: return "The vault already had this file" + (item.error.map { " · \($0)" } ?? "")
        case .deleted: return "Sent · original moved off this Mac"
        case .failed: return item.error ?? "Failed"
        case .changed: return item.error ?? "Changed on disk, send again"
        case .uploading: return ""
        }
    }

    private var statusColor: Color {
        switch item.status {
        case .failed, .changed: return Theme.dangerText
        case .pending where item.waitingNote != nil: return Theme.warnText
        case .done, .duplicate, .deleted: return Theme.successText
        default: return Theme.text2
        }
    }

    @ViewBuilder private var icon: some View {
        switch item.status {
        case .uploading: ProgressView().controlSize(.small)
        case .pending: Image(systemName: "clock").foregroundStyle(Theme.text3)
        case .paused: Image(systemName: "pause.circle.fill").foregroundStyle(Theme.text3)
        case .done, .duplicate, .deleted: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success)
        case .failed, .changed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
        }
    }

    @ViewBuilder private var controls: some View {
        HStack(spacing: 2) {
            switch item.status {
            case .uploading, .pending:
                Button { vault.pause(item.id) } label: { Image(systemName: "pause") }.accessibilityLabel("Pause")
                if item.status == .pending { Button { vault.prioritize(item.id) } label: { Image(systemName: "arrow.up.to.line") }.accessibilityLabel("Send first") }
            case .paused:
                Button { vault.resume(item.id) } label: { Image(systemName: "play.fill") }.accessibilityLabel("Resume")
            case .failed, .changed:
                Button { vault.retry(item.id) } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("Try again")
            default: EmptyView()
            }
            if item.status.isActive || item.status == .failed || item.status == .changed {
                Button { vault.cancel(item.id) } label: { Image(systemName: "xmark") }.accessibilityLabel("Cancel")
            }
        }
        .buttonStyle(IconButtonStyle())
    }
}

struct VaultHistoryList: View {
    @Environment(VaultSyncManager.self) private var vault
    @State private var confirmForget = false

    var body: some View {
        let rows = vault.history()
        VStack(spacing: 0) {
            if rows.isEmpty {
                Text("No history yet").foregroundStyle(Theme.text3).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(rows) { e in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(e.name).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                            Text("\(label(e)) · \(VaultFormat.bytes(e.size)) · \(e.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.system(size: 12)).foregroundStyle(Theme.text2)
                            if let err = e.error { Text(err).font(.system(size: 12)).foregroundStyle(Theme.warnText) }
                        }
                        Spacer()
                    }
                }.listStyle(.plain)
            }
            Divider()
            HStack {
                Text("History stays on this Mac. Forgetting it does not touch the vault.").font(.system(size: 12)).foregroundStyle(Theme.text3)
                Spacer()
                Button("Forget history…") { confirmForget = true }.buttonStyle(SecondaryButtonStyle(height: 28))
            }.padding(10)
        }
        .confirmationDialog("Forget the sync history?", isPresented: $confirmForget) {
            Button("Forget history", role: .destructive) { vault.forgetHistory() }
        } message: {
            Text("Files will not be recognised as already sent, and files waiting to be deleted will no longer be tracked. Nothing in the vault or on disk is removed.")
        }
    }

    private func label(_ e: VaultLedgerEntry) -> String {
        switch e.status {
        case .done: return "Sent"
        case .duplicate: return "Already in vault"
        case .deleted: return "Sent, original removed (\(e.deleteHow ?? "?"))"
        case .failed: return "Failed"
        case .changed: return "Changed, not sent"
        default: return e.status.rawValue
        }
    }
}

struct VaultDeletionList: View {
    @Environment(VaultSyncManager.self) private var vault

    var body: some View {
        let rows = vault.pendingDeletions
        if rows.isEmpty {
            Text("No files are waiting to be deleted").foregroundStyle(Theme.text3).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(rows) { e in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(e.name).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                        Text("Sent. Will be removed \(e.deleteAfter.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "") (\(e.deleteHow == "permanent" ? "deleted for good" : "to the Trash")).")
                            .font(.system(size: 12)).foregroundStyle(Theme.text2)
                    }
                    Spacer()
                    Button("Keep file") { vault.cancelDeletion(e.id) }.buttonStyle(SecondaryButtonStyle(height: 28))
                }
            }.listStyle(.plain)
        }
    }
}

// MARK: - Preview (dry run)

struct VaultPreviewSheet: View {
    let roots: [URL]
    let close: () -> Void
    @Environment(VaultSyncManager.self) private var vault
    @Environment(VaultSettings.self) private var settings
    @State private var result: VaultScanResult?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Preview").font(.system(size: 17, weight: .semibold))
            if let r = result {
                Text("\(r.candidates.count) file\(r.candidates.count == 1 ? "" : "s") to send · \(VaultFormat.bytes(r.totalBytes))")
                    .font(.system(size: 14, weight: .semibold))
                Label(settings.syncMode == .copy ? "Copy: originals stay on this Mac." :
                        (settings.deleteAfterUpload ? "Move: originals go to \(settings.deleteMode == .trash ? "the Trash" : "nowhere (deleted for good)") after a verified upload." : "Move mode, but deleting is off: originals stay."),
                      systemImage: settings.syncMode == .move && settings.deleteAfterUpload ? "exclamationmark.triangle.fill" : "doc.on.doc")
                    .font(.system(size: 12.5)).foregroundStyle(settings.syncMode == .move && settings.deleteAfterUpload ? Theme.warnText : Theme.text2)
                if r.skippedCount > 0 {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Skipped (\(r.skippedCount))").font(.system(size: 12.5, weight: .semibold))
                        ForEach(r.skipped.sorted { $0.value > $1.value }, id: \.key) { reason, n in
                            Text("\(n) · \(reason.rawValue)").font(.system(size: 12)).foregroundStyle(Theme.text2)
                        }
                    }
                }
                List(r.candidates.prefix(200), id: \.path) { c in
                    HStack { Text(c.name).lineLimit(1).truncationMode(.middle); Spacer(); Text(VaultFormat.bytes(c.size)).foregroundStyle(Theme.text3) }
                        .font(.system(size: 12))
                }.frame(minHeight: 120, maxHeight: 220)
                if r.candidates.count > 200 { Text("…and \(r.candidates.count - 200) more").font(.system(size: 12)).foregroundStyle(Theme.text3) }
            } else {
                HStack { ProgressView().controlSize(.small); Text("Scanning…").foregroundStyle(Theme.text2) }
            }
            HStack {
                Spacer()
                Button("Cancel", action: close).buttonStyle(SecondaryButtonStyle(height: 32)).keyboardShortcut(.cancelAction)
                Button("Send \(result?.candidates.count ?? 0) file\(result?.candidates.count == 1 ? "" : "s")") {
                    if let r = result { vault.enqueue(r.candidates, source: .manual) }
                    close()
                }
                .buttonStyle(PrimaryButtonStyle(height: 32))
                .keyboardShortcut(.defaultAction)
                .disabled((result?.candidates.isEmpty ?? true))
            }
        }
        .padding(20).frame(width: 520)
        .task { result = await vault.preview(roots: roots) }
    }
}

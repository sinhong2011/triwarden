import AppKit
import AuthenticationServices
import OSLog
import SwiftUI
import TriCrypto
import UniformTypeIdentifiers
import VaultwardenAPI

// File › Import… / Export Vault…, in the formats of Bitwarden's official clients.

/// Which account a transfer works on: a picker when more than one is unlocked.
private struct AccountPicker: View {
    @Environment(AppModel.self) private var model
    @Binding var accountId: String
    var allowedIDs: [String]? = nil
    var allowEmpty = false
    private var sessions: [AccountSession] { model.sessions.filter { allowedIDs?.contains($0.id) ?? true } }

    var body: some View {
        if sessions.count > 1 || (allowEmpty && accountId.isEmpty && !sessions.isEmpty) {
            let accounts = sessions
            let names = accounts.map { session in
                let sameEmail = accounts.filter { $0.account.email == session.account.email }.count > 1
                let label = sameEmail ? session.account.email + " · " + session.account.serverSummary : session.account.email
                return (session.id, label)
            }
            VStack(alignment: .leading, spacing: 6) {
                SheetLabel("Account")
                SoftMenu(options: (allowEmpty ? [("", String(localized: "Choose an account…"))] : []) + names, selection: $accountId,
                         accessibilityLabel: "Account")
            }
        }
    }
}

/// Personal or an organization: where an export reads from or an import goes to.
private struct VaultPicker: View {
    let vaults: [(id: String?, name: String)]
    @Binding var selection: String?
    let label: LocalizedStringKey

    var body: some View {
        if vaults.count > 1 || selection != nil {
            VStack(alignment: .leading, spacing: 6) {
                SheetLabel(label)
                SoftMenu(options: vaults.map { ($0.id, $0.name) }, selection: $selection, accessibilityLabel: label)
            }
        }
    }
}

private struct SheetLabel: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }
    var body: some View { Text(text).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary) }
}

/// Title row shared by both sheets: the app's form header.
private struct SheetHeader: View {
    let symbol: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey

    var body: some View { FormHeader(symbol: symbol, title: title, subtitle: subtitle).padding(.horizontal, -4) }
}

// MARK: - Export

struct ExportSheet: View {
    var initialAccount: String?
    #if DEBUG
    var previewCSV: BackupCheck.Report?
    #endif
    @Environment(AppModel.self) private var model
    @State private var vaultId: String?
    @Environment(\.dismiss) private var dismiss
    @AppStorage("exportFormat") private var formatRaw = VaultExport.Format.encryptedJSON.rawValue
    @AppStorage("exportDestination") private var destinationRaw = Destination.file.rawValue
    @State private var accountId = ""
    @State private var filePassword = ""
    @State private var confirmPassword = ""
    @State private var masterPassword = ""
    @State private var error: String?
    @State private var working = false
    @State private var confirmingCSV = false
    @State private var review: BackupCheck.Review?
    @State private var forecast: (key: ForecastKey, report: BackupCheck.Report)?

    private struct ForecastKey: Equatable {
        let scope: BackupCheck.Scope
        let format: VaultExport.Format
    }

    private var scope: BackupCheck.Scope? { session?.backupScope(organizationID: vaultId) }
    private var forecastKey: ForecastKey? {
        guard destination == .file, let scope else { return nil }
        return ForecastKey(scope: scope, format: format)
    }
    private var currentReport: BackupCheck.Report? {
        guard let forecast, forecast.key == forecastKey else { return nil }
        return forecast.report
    }

    /// A file to keep, or straight into another password manager on this Mac (Credential Exchange).
    enum Destination: String { case file, app }

    private var format: VaultExport.Format {
        #if DEBUG
        if previewCSV != nil { return .csv }
        #endif
        return VaultExport.Format(rawValue: formatRaw) ?? .encryptedJSON
    }
    private var destination: Destination {
        #if DEBUG
        if previewCSV != nil { return .file }
        #endif
        return Destination(rawValue: destinationRaw) ?? .file
    }
    private var session: AccountSession? { model.session(for: accountId) }

    /// Password-protected JSON and KeePass files are encrypted with a file password; JSON and CSV aren't.
    private var encrypted: Bool { destination == .file && (format == .encryptedJSON || format == .kdbx) }

    private var ready: Bool {
        guard !masterPassword.isEmpty, scope != nil, !working, review == nil else { return false }
        if destination == .file, currentReport?.allowsExport(format) != true { return false }
        return !encrypted || (!filePassword.isEmpty && filePassword == confirmPassword)
    }

    var body: some View {
        Group {
            if let binding = Binding($review), let session, binding.wrappedValue.scope == scope {
                BackupReviewPane(review: binding, savedPassword: $filePassword, session: session, format: format,
                                 back: backToExport, done: { dismiss() }, choose: chooseBackup, useJSON: {
                    formatRaw = VaultExport.Format.encryptedJSON.rawValue
                    backToExport()
                })
                .id(binding.wrappedValue.id)
            } else {
                exportForm
            }
        }
        .frame(width: 536, height: review == nil ? 606 : nil)
        .background { WindowBackdrop() }
        .onAppear {
            if accountId.isEmpty { accountId = initialAccount ?? model.sessions.first?.id ?? "" }
            if !accountId.isEmpty && session == nil { dismiss() }
        }
        .onChange(of: accountId) { resetCredentials() }
        .onChange(of: vaultId) { resetCredentials() }
        .onChange(of: scope) { previous, next in
            guard let next else {
                resetCredentials()
                if !accountId.isEmpty { dismiss() }
                return
            }
            if let previous, previous.account == next.account, previous.session != next.session {
                resetCredentials()
                dismiss()
                return
            }
            if let review, review.scope != next {
                resetCredentials()
                error = String(localized: "The vault changed. Check the file again.")
            }
        }
        .onChange(of: model.isUnlocked) { _, open in
            if !open { resetCredentials(); dismiss() }
        }
        .task(id: forecastKey) {
            guard let key = forecastKey, let source = session?.backupSource(key.scope) else { forecast = nil; return }
            let result = await Task.detached(priority: .userInitiated) {
                BackupCheck.forecast(source, format: key.format)
            }.value
            guard !Task.isCancelled, key == forecastKey else { return }
            forecast = (key, result)
        }
    }

    private var exportForm: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SheetHeader(symbol: "square.and.arrow.up", title: "Export Vault",
                                subtitle: "Your items and folders, in a file Bitwarden, KeePassXC or another password manager can open.")
                    if model.sessions.count > 1 || (session?.transferVaults().count ?? 0) > 1 {
                        HStack(alignment: .top, spacing: 12) {
                            AccountPicker(accountId: Binding(get: { accountId }, set: { selected in
                                vaultId = nil
                                accountId = selected
                            }))
                            VaultPicker(vaults: session?.transferVaults() ?? [], selection: $vaultId, label: "Vault")
                        }
                    }
                    destinationFields
                    FormField(label: "Master password") {
                        PasswordField(title: "Master password", text: $masterPassword, prompt: "Confirm it's you", onSubmit: start)
                    }
                    if let error {
                        Label(error, systemImage: "exclamationmark.circle.fill").font(.system(size: 12)).foregroundStyle(.red)
                    }
                }
                .padding(.horizontal, 22).padding(.top, 20).padding(.bottom, 14)
            }
            .thinScroller()
            .scrollBounceBehavior(.basedOnSize)
            FormFooter(action: destination == .app ? "Choose App…" : "Export…", disabled: !ready,
                       cancel: { dismiss() }, submit: start) {
                if destination == .file {
                    Button("Check Backup…", action: chooseBackup)
                        .buttonStyle(.appSecondarySmall)
                        .disabled(scope == nil || working)
                        .help(Text("Compare with the selected vault on this Mac."))
                        .accessibilityIdentifier("checkExistingBackup")
                } else {
                    Text("Attachments, password history and items in Trash are not sent.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
        }
        .alert("Export as CSV?", isPresented: $confirmingCSV) {
            Button("Use Encrypted JSON") {
                formatRaw = VaultExport.Format.encryptedJSON.rawValue
                error = nil
            }
            Button("Export CSV") {
                guard destination == .file, format == .csv else { return }
                export()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("CSV can lose hidden field types, shared folder assignments, passkeys and password history. It skips items other than logins and notes. Choose encrypted JSON to keep these details.")
        }
    }

    @ViewBuilder private var destinationFields: some View {
            VStack(alignment: .leading, spacing: 8) {
                SheetLabel("Export to")
                AppSegmented(options: [(Destination.file, LocalizedStringKey("A File")), (.app, LocalizedStringKey("Another App"))],
                             selection: Binding(get: { destination }, set: { destinationRaw = $0.rawValue; error = nil }))
                    .accessibilityLabel(Text("Export to"))
            }

            // Both destinations share one space, so switching never changes the sheet's height.
            ZStack(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                SheetLabel("Format")
                AppSegmented(options: [(VaultExport.Format.encryptedJSON, LocalizedStringKey("Bitwarden")),
                                       (.kdbx, LocalizedStringKey("KeePass")),
                                       (.json, LocalizedStringKey("JSON")), (.csv, LocalizedStringKey("CSV"))],
                             selection: Binding(get: { format }, set: { formatRaw = $0.rawValue; error = nil }))
                    .accessibilityLabel(Text("Format"))
                // Every format's line laid over the others, so switching never changes the sheet's height (a height
                // change mid-switch broke the segment's sliding thumb).
                ZStack(alignment: .topLeading) {
                    ForEach([VaultExport.Format.encryptedJSON, .kdbx, .json, .csv], id: \.self) { option in
                        Text(Self.description(option)).font(.system(size: 12)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .opacity(option == format ? 1 : 0)
                            .accessibilityHidden(option != format)
                    }
                }
                // The text fades; the segment keeps its own spring (an animation set here would override it).
                .animation(.easeInOut(duration: 0.2), value: format)
                forecastRow
            }

            // The file password for an encrypted file; for a plain one, the same space warns that it isn't.
            VStack(alignment: .leading, spacing: 8) {
                SheetLabel("File password")
                PasswordField(title: "File password", text: $filePassword)
                PasswordField(title: "Confirm file password", text: $confirmPassword, prompt: "Confirm file password")
                Text("The passwords don't match.").font(.system(size: 12)).foregroundStyle(.red)
                    .opacity(!confirmPassword.isEmpty && filePassword != confirmPassword ? 1 : 0)
            }
            .opacity(encrypted ? 1 : 0)
            .disabled(!encrypted)
            .accessibilityHidden(!encrypted)
            .overlay {
                if !encrypted {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Not encrypted", systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(.orange)
                        Text("Anyone who gets this file can read every password in it. Keep it off shared and synced folders, and delete it when you're done. To keep a backup, choose Bitwarden or KeePass: both are encrypted.")
                            .font(.system(size: 12)).foregroundStyle(.primary.opacity(0.85))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(Color.orange.opacity(0.1), in: .rect(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.orange.opacity(0.22)))
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: format)
            }
            .opacity(destination == .file ? 1 : 0)
            .disabled(destination != .file)
            .accessibilityHidden(destination != .file)

            if destination == .app {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Move items to another app", systemImage: "arrow.left.arrow.right")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Sends your items straight into another password manager on this Mac, such as Apple Passwords, without creating a file. Passkeys, one-time codes, cards, identities and SSH keys come along.")
                        .font(.system(size: 12)).foregroundStyle(.primary.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                    Text("After you confirm your master password, macOS asks which app should receive them. Your items stay in Triwarden too.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.primary.opacity(0.04), in: .rect(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
                .transition(.opacity)
            }
            }
            .animation(.easeInOut(duration: 0.2), value: destination)

    }

    @ViewBuilder private var forecastRow: some View {
        if let currentReport, let scope {
            BackupSummary(report: currentReport, format: format) {
                review = .init(scope: scope, forecast: currentReport)
            }
        } else if scope != nil {
            Text("Checking…").font(.system(size: 12)).foregroundStyle(.secondary).frame(height: 52)
        } else {
            #if DEBUG
            if let previewCSV { BackupSummary(report: previewCSV, format: .csv, open: {}) }
            #endif
        }
    }

    private func backToExport() {
        review = nil
        error = nil
    }

    private func resetCredentials() {
        masterPassword = ""
        filePassword = ""
        confirmPassword = ""
        confirmingCSV = false
        backToExport()
    }

    private func chooseBackup() {
        guard let session, let scope else { return }
        let panel = NSOpenPanel()
        panel.title = String(localized: "Check Backup…")
        panel.message = String(localized: "Compare with the selected vault on this Mac.")
        panel.allowedContentTypes = [.json, .commaSeparatedText, .plainText, .xml] +
            ["1pux", "kdbx"].compactMap { UTType(filenameExtension: $0, conformingTo: .data) }
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              self.session === session, self.scope == scope, let source = session.backupSource(scope) else { return }
        backToExport()
        review = .init(scope: scope, file: url, saved: false, protected: source.hasProtectedItems)
    }

    private static func description(_ format: VaultExport.Format) -> LocalizedStringKey {
        switch format {
        case .encryptedJSON: "Encrypted with a password you choose. Recommended: Bitwarden and Triwarden can import it on any device."
        case .kdbx: "A KeePass database, encrypted with a password you choose. Opens directly in KeePassXC, KeePassium and Strongbox, with folders, one-time codes and passkeys."
        case .json: "Plain text. Includes logins, notes, cards, identities, SSH keys and passkeys."
        case .csv: "Logins and secure notes only, for spreadsheets and other password managers."
        }
    }

    private func start() {
        switch destination {
        case .file:
            guard ready else { return }
            if format == .csv { confirmingCSV = true } else { export() }
        case .app: sendToApp()
        }
    }

    /// Credential Exchange: macOS shows the apps that can receive items, then hands them the payload directly.
    private func sendToApp() {
        guard ready, let session else { return }
        guard model.verifyMasterPassword(masterPassword, accountId: session.id) else {
            error = String(localized: "That master password isn't right.")
            return
        }
        let result: CredentialExchangeExport.Result
        do {
            result = try session.credentialExchangeExport(organizationId: vaultId)
        } catch is CipherEditor.CompatibilityError {
            self.error = String(localized: "This vault contains an unsupported item type. Export it with an updated Bitwarden client to preserve all data.")
            return
        } catch {
            self.error = String(localized: "Couldn't read the vault. Sync, then try again.")
            return
        }
        guard result.itemCount > 0 else {
            error = String(localized: "There are no items to send in this vault.")
            return
        }
        // Show the picker on the vault window itself. Hosted on this sheet, macOS tears the picker down when the
        // sheet closes and never opens the receiving app, leaving the items unclaimed.
        guard let anchor = NSApp.keyWindow?.sheetParent ?? NSApp.mainWindow ?? NSApp.keyWindow else {
            error = String(localized: "Couldn't show the list of apps. Try again.")
            return
        }
        error = nil
        let model = model
        dismiss()
        Task { @MainActor in
            // Let the sheet finish closing so the picker attaches to the window that stays open.
            try? await Task.sleep(for: .milliseconds(400))
            let manager = ASCredentialExportManager(presentationAnchor: anchor)
            do {
                let options = try await manager.requestExport()
                exportLog.info("Credential Exchange: destination chosen, format \(String(describing: options.formatVersion), privacy: .public)")
                try await manager.exportCredentials(result.data)
                exportLog.info("Credential Exchange: handed \(result.itemCount, privacy: .public) items to the system")
            } catch {
                let ns = error as NSError
                exportLog.error("Credential Exchange export ended: \(ns.domain, privacy: .public) \(ns.code, privacy: .public)")
                // Closing the app picker is a choice, not a failure.
                if error is CancellationError || (ns.domain == ASAuthorizationError.errorDomain && ns.code == ASAuthorizationError.canceled.rawValue) {
                    return
                }
                model.flash(String(localized: "Couldn't send the items: \(error.localizedDescription)"))
                return
            }
            let count = result.itemCount, skipped = result.skipped.count
            // macOS gives no receipt from the receiving app, so say what we know: the items were handed over.
            model.flash(skipped > 0
                        ? String(localized: "Handed \(count) items to the other app — finish the import there · \(skipped) couldn't be converted")
                        : String(localized: "Handed \(count) items to the other app — finish the import there"))
        }
    }

    private func export() {
        guard ready, let session, let scope else { return }
        guard model.verifyMasterPassword(masterPassword, accountId: session.id) else {
            error = String(localized: "That master password isn't right.")
            return
        }
        working = true
        defer { working = false }
        let result: (data: Data, skipped: Int, count: Int)
        do {
            result = try session.export(format, filePassword: filePassword, organizationId: vaultId)
        } catch is CipherEditor.CompatibilityError {
            self.error = String(localized: "This vault contains an unsupported item type. Export it with an updated Bitwarden client to preserve all data.")
            return
        } catch {
            self.error = String(localized: "Couldn't read the vault. Sync, then try again.")
            return
        }
        let panel = NSSavePanel()
        let stamp = Date.now.formatted(.iso8601.year().month().day().dateSeparator(.omitted).time(includingFractionalSeconds: false).timeSeparator(.omitted))
            .replacingOccurrences(of: "T", with: "")
        let (ext, type): (String, UTType) = switch format {
        case .csv: ("csv", .commaSeparatedText)
        case .kdbx: ("kdbx", UTType(filenameExtension: "kdbx", conformingTo: .data) ?? .data)
        case .json, .encryptedJSON: ("json", .json)
        }
        panel.nameFieldStringValue = "triwarden_export_\(stamp).\(ext)"
        panel.allowedContentTypes = [type]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard self.session === session, self.scope == scope, model.isUnlocked else {
            error = String(localized: "The vault changed. Check the file again.")
            return
        }
        do { try VaultExport.save(result.data, to: url) }
        catch {
            self.error = String(localized: "Couldn't save the file there.")
            return
        }
        masterPassword = ""
        confirmPassword = ""
        if !encrypted { filePassword = "" }
        review = .init(scope: scope, file: url, saved: true, protected: false)
    }
}

// MARK: - Import

struct ImportSheet: View {
    var initialFile: URL?
    var initialPreview: ImportPreview? = nil
    var sourceName: String? = nil
    @Environment(AppModel.self) private var model
    @State private var vaultId: String?
    @Environment(\.dismiss) private var dismiss
    @State private var accountId = ""
    @State private var file: URL?
    @State private var fileData: Data?
    @State private var filePassword = ""
    @State private var needsPassword = false
    @State private var preview: ImportPreview?
    @State private var review: ImportReview?
    @State private var showingProblems = false
    @State private var acceptedChanges: ImportReview.Changes?
    @State private var reviewedSession: ObjectIdentifier?
    @State private var didLoad = false
    @State private var error: String?
    @State private var phase = Phase.choose
    @State private var dropTargeted = false

    enum Phase { case choose, preview, importing, done(added: Int, updated: Int), interrupted }
    @State private var syncingImport = false
    @State private var deliveryReport: String?

    private var session: AccountSession? {
        guard model.importAccountIDs?.contains(accountId) != false else { return nil }
        return model.session(for: accountId)
    }

    private var isPreview: Bool { if case .preview = phase { true } else { false } }
    private var importing: Bool { if case .importing = phase { true } else { false } }

    var body: some View {
        let included = isPreview ? preview.map { review?.included(in: $0) ?? $0.items } ?? [] : []
        let hasReview = isPreview && destinationReady && review?.groups.isEmpty == false
        let changes = isPreview ? preview.flatMap { review?.changes(in: $0) } : nil
        return VStack(alignment: .leading, spacing: 16) {
            if isPreview, let preview {
                let name = sourceName ?? file?.lastPathComponent
                if hasReview {
                    ImportReviewHeader(file: name, format: formatName(preview.format),
                                       added: included.count, updated: review?.updateCount ?? 0)
                } else {
                    FormHeader(symbol: "square.and.arrow.down", title: "Import",
                               subtitle: name.map { "\($0) · \(Text(formatName(preview.format)))" } ?? formatName(preview.format))
                        .lineLimit(2).truncationMode(.middle)
                }
            } else {
                FormHeader(symbol: "square.and.arrow.down", title: "Import", subtitle: chooserHint)
            }
            switch phase {
            case .choose: chooser
            case .preview: previewBody(included, hasReview: hasReview, changes: changes)
            case .importing:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Encrypting and importing…").font(.system(size: 13)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 120)
            case .interrupted:
                Text("Import stopped. Sync and inspect your vault before importing again.")
                    .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            case .done(let added, let updated):
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 30)).foregroundStyle(.green)
                    if updated > 0 {
                        Text("Added \(added) · Updated \(updated)").font(.system(size: 15, weight: .semibold))
                    } else {
                        Text("Imported \(added) items").font(.system(size: 15, weight: .semibold))
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 120)
            }
            if let deliveryReport {
                Text(deliveryReport).font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle.fill").font(.system(size: 12)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            footer(included, changes: changes)
        }
        .padding(.horizontal, 20).padding(.top, 20)
        .padding(.bottom, isPreview ? 0 : 16)
        .frame(width: hasReview ? min(review?.needsList == true ? 986 : 772,
                                       (NSScreen.main?.visibleFrame.width ?? 1060) - 40) : 520)
        .interactiveDismissDisabled(importing)
        .background { WindowBackdrop() }
        .onAppear {
            guard !didLoad else { return }
            didLoad = true
            if accountId.isEmpty {
                let ids = model.sessions.map(\.id).filter { model.importAccountIDs?.contains($0) != false }
                accountId = ids.count == 1 ? ids[0] : (model.importAccountIDs == nil ? model.defaultAccountId ?? "" : "")
            }
            if let initialPreview {
                preview = initialPreview
                phase = .preview
                compare()
            } else if let initialFile {
                load(initialFile)
            }
        }
        .onChange(of: accountId) {
            vaultId = nil
            if isPreview { error = nil; compare() }
            else if case .choose = phase, fileData != nil, !needsPassword { read() }
        }
        .onChange(of: vaultId) { if isPreview { error = nil; compare() } }
        .onChange(of: session?.comparisonGeneration) {
            if isPreview, let session, reviewedSession == ObjectIdentifier(session) { compare(afterSync: true) }
        }
        .onChange(of: changes) { acceptedChanges = nil }
        .onChange(of: model.sessions.map(ObjectIdentifier.init)) {
            if !model.isUnlocked || (!accountId.isEmpty && session == nil) ||
                (reviewedSession != nil && session.map(ObjectIdentifier.init) != reviewedSession) {
                review = nil; preview = nil; fileData = nil; filePassword = ""
                dismiss()
            }
        }
    }

    // MARK: Choose

    private var chooserHint: LocalizedStringKey? {
        guard case .choose = phase, !needsPassword else { return nil }
        return "From Bitwarden, 1Password, LastPass, KeePass, Proton Pass, Dashlane, Apple Passwords or your browser."
    }

    private var chooser: some View {
        VStack(alignment: .leading, spacing: 14) {
            AccountPicker(accountId: $accountId, allowedIDs: model.importAccountIDs, allowEmpty: true)
            if needsPassword, let file {
                VStack(alignment: .leading, spacing: 8) {
                    SheetLabel("“\(file.lastPathComponent)” is password-protected")
                    PasswordField(title: "File password", text: $filePassword, onSubmit: read)
                }
            } else {
                Button(action: choose) {
                    VStack(spacing: 8) {
                        Image(systemName: "doc.badge.arrow.up").font(.system(size: 26)).foregroundStyle(.secondary)
                        Text("Choose a file, or drop it here").font(.system(size: 13, weight: .medium))
                        Text("JSON, CSV, KeePass XML or 1Password .1pux").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 140)
                    .background(Color.primary.opacity(dropTargeted ? 0.08 : 0.04), in: .rect(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.primary.opacity(dropTargeted ? 0.25 : 0.12), style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .dropDestination(for: URL.self) { urls, _ in
                    guard let url = urls.first else { return false }
                    load(url)
                    return true
                } isTargeted: { dropTargeted = $0 }

                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "person.badge.key")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.top, 1)
                    Text("To import passkeys from Apple Passwords, choose Export in Passwords and select Triwarden.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: Preview

    private func compare(afterSync: Bool = false) {
        guard let preview, let session else { review = nil; reviewedSession = nil; return }
        let previous = afterSync && reviewedSession == ObjectIdentifier(session) ? review : nil
        let next = ImportReview(preview: preview, existing: session.items, accountID: accountId,
                                organizationID: vaultId, generation: session.comparisonGeneration, previous: previous)
        if let previous, previous.comparison != next.comparison || previous.hasDrafts {
            error = String(localized: "The vault changed. Review your choices before importing.")
        }
        reviewedSession = ObjectIdentifier(session)
        review = next
    }

    private var destinationReady: Bool {
        guard let session, reviewedSession == ObjectIdentifier(session), let review,
              review.accountID == accountId, review.organizationID == vaultId else { return false }
        return session.transferVaults().contains { $0.id == vaultId }
    }

    private func previewBody(_ included: [ImportedItem], hasReview: Bool, changes: ImportReview.Changes?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let preview {
                let accounts = model.sessions.filter { model.importAccountIDs?.contains($0.id) != false }
                let vaults = session?.transferVaults() ?? []
                if !preview.items.isEmpty, accounts.count > 1 || accountId.isEmpty || vaults.count > 1 || vaultId != nil {
                    HStack(alignment: .top, spacing: 12) {
                        AccountPicker(accountId: $accountId, allowedIDs: model.importAccountIDs, allowEmpty: true)
                        VaultPicker(vaults: vaults, selection: $vaultId, label: "Import into")
                    }
                }
                if hasReview, let binding = Binding($review) {
                    ImportReviewList(review: binding, preview: preview,
                                     extraHeight: (changes == nil ? 0 : 148) + (error == nil ? 0 : 38)
                                        + (accounts.count > 1 || vaults.count > 1 || vaultId != nil ? 72 : 0))
                        .id(binding.wrappedValue.id)
                } else if !preview.items.isEmpty {
                    importSummary(included).padding(.horizontal, 4)
                }
                if let changes { changeReview(changes, preview: preview) }
                if preview.items.isEmpty, !preview.problems.isEmpty {
                    problemList(preview).padding(.horizontal, 4)
                }
            }
        }
    }

    private func problemCount(_ preview: ImportPreview) -> some View {
        Label("\(preview.problems.count) entries can't be imported", systemImage: "exclamationmark.triangle")
            .font(.system(size: 12, weight: .medium))
    }

    private func problemList(_ preview: ImportPreview) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            problemCount(preview).accessibilityAddTraits(.isHeader)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    ForEach(preview.problems.indices, id: \.self) { index in
                        Text(describe(preview.problems[index]))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("importProblem-\(index)")
                    }
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .padding(.trailing, 10)
            }
            .thinScroller()
            .frame(maxHeight: 220)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func changeReview(_ changes: ImportReview.Changes, preview: ImportPreview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Review these items before importing.").fontWeight(.medium)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(changes.items) { change in
                        let item = preview.items[change.id]
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text("Item \(change.id + 1)").foregroundStyle(.secondary)
                                Text(verbatim: item.name).fontWeight(.medium)
                            }
                            if change.hideFields { Text("CSV has no field types. Custom fields will be hidden.") }
                            if change.firstFolderOnly {
                                Text("Only the first folder will be kept.")
                                Text(verbatim: item.folderIndices.map { preview.folders[$0] }.joined(separator: " · "))
                                    .foregroundStyle(.secondary)
                            }
                            if change.missingFolders { Text("Some shared folders are missing from the file.") }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .thinScroller()
            .frame(height: 76)
            Toggle("I understand these import changes.", isOn: Binding(
                get: { acceptedChanges == changes },
                set: { acceptedChanges = $0 ? changes : nil }
            )).toggleStyle(.checkbox)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 4)
    }

    @ViewBuilder private func importSummary(_ included: [ImportedItem]) -> some View {
        if included.isEmpty {
            Text("No items selected for import.").font(.callout).foregroundStyle(.secondary)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("To import").foregroundStyle(.secondary).fixedSize()
                Text(verbatim: summary(included)).fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 12, weight: .medium))
        }
    }

    private func summary(_ included: [ImportedItem]) -> String {
        let counts = Dictionary(grouping: included, by: \.type).mapValues(\.count)
        var parts: [String] = []
        if let n = counts[1] { parts.append(String(localized: "\(n) logins")) }
        if let n = counts[2] { parts.append(String(localized: "\(n) notes")) }
        if let n = counts[3] { parts.append(String(localized: "\(n) cards")) }
        if let n = counts[4] { parts.append(String(localized: "\(n) identities")) }
        if let n = counts[5] { parts.append(String(localized: "\(n) SSH keys")) }
        let passkeys = included.reduce(0) { $0 + $1.passkeyCount }
        if passkeys > 0 { parts.append(String(localized: "\(passkeys) passkeys")) }
        let folders = vaultId == nil ? Set(included.compactMap(\.folder)).count : Set(included.flatMap(\.folderIndices)).count
        if folders > 0 {
            parts.append(vaultId == nil ? String(localized: "\(folders) folders") : String(localized: "\(folders) shared folders"))
        }
        return parts.joined(separator: "  ·  ")
    }

    private func formatName(_ format: ImportPreview.Format) -> LocalizedStringKey {
        switch format {
        case .bitwardenJSON: "Bitwarden JSON"
        case .bitwardenPasswordProtected: "Bitwarden JSON, password-protected"
        case .bitwardenAccountEncrypted: "Bitwarden JSON, encrypted with your account"
        case .bitwardenCSV: "Bitwarden CSV"
        case .chromeCSV: "Chrome, Edge, Brave or Arc CSV"
        case .safariCSV: "Safari or Apple Passwords CSV"
        case .firefoxCSV: "Firefox CSV"
        case .onePassword1pux: "1Password (.1pux)"
        case .onePasswordCSV: "1Password CSV"
        case .lastPassCSV: "LastPass CSV"
        case .keePassXCCSV: "KeePassXC CSV"
        case .keePassXML: "KeePass 2 XML"
        case .protonPassCSV: "Proton Pass CSV"
        case .dashlaneCSV: "Dashlane CSV"
        case .credentialExchange: "Credential Exchange"
        }
    }

    private func describe(_ problem: ImportProblem) -> String {
        switch problem {
        case .unknownType(let item): String(localized: "Item \(item): unknown item type")
        case .unsupportedRow(let row, let type): String(localized: "Row \(row): “\(type)” items can't be imported from CSV")
        case .unsupportedPasskeyAlgorithm(let item): String(localized: "“\(item)”: passkey uses an unsupported algorithm (only ES256 / P-256 is supported)")
        case .unsupportedCredential(let item, let kind): String(localized: "“\(item)”: \(kind) items can't be imported")
        }
    }

    // MARK: Footer

    @ViewBuilder private func footer(_ included: [ImportedItem], changes: ImportReview.Changes?) -> some View {
        if isPreview {
            let updates = review?.updateCount ?? 0
            let pending = review?.pending.isEmpty == false
            let action: LocalizedStringKey = updates > 0 || pending ? "Apply Changes" :
                (included.isEmpty ? "Import" : "Import \(included.count) Items")
            FormFooter(action: action,
                       cancelTitle: initialPreview == nil ? "Back" : "Cancel",
                       defaultAction: updates == 0,
                       disabled: pending || (included.isEmpty && updates == 0) || !destinationReady
                            || (changes != nil && acceptedChanges != changes),
                       cancel: { if initialPreview == nil { reset() } else { dismiss() } },
                       submit: runImport) {
                VStack(alignment: .leading, spacing: 4) {
                    if let preview, !preview.items.isEmpty, !preview.problems.isEmpty {
                        Button { showingProblems = true } label: {
                            HStack(spacing: 5) {
                                problemCount(preview)
                                Image(systemName: "chevron.up").font(.system(size: 10, weight: .medium))
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("showImportProblems")
                        .popover(isPresented: $showingProblems, arrowEdge: .top) {
                            problemList(preview).padding(16).frame(width: 380)
                        }
                    }
                    if review?.groups.isEmpty != false { encryptionNote }
                }
            }
            .padding(.horizontal, -20)
        } else {
            HStack {
                encryptionNote
                Spacer()
                switch phase {
                case .choose:
                    Button("Cancel") { dismiss() }.buttonStyle(.appSecondary).keyboardShortcut(.cancelAction)
                    if needsPassword {
                        Button("Continue", action: read).buttonStyle(.appPrimary).keyboardShortcut(.defaultAction).disabled(filePassword.isEmpty)
                    }
                case .preview, .importing:
                    EmptyView()
                case .done, .interrupted:
                    if error != nil || deliveryReport != nil {
                        Button("Sync Now") {
                            syncingImport = true
                            Task {
                                defer { syncingImport = false }
                                do {
                                    guard let session else { throw AccountSession.WriteError.offline }
                                    try await session.refresh(); error = nil
                                }
                                catch { self.error = String(localized: "Couldn't sync. The vault on this Mac is unchanged.") }
                            }
                        }.buttonStyle(.appSecondary).disabled(syncingImport)
                    }
                    Button("Done") { dismiss() }.buttonStyle(.appPrimary).keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    private var encryptionNote: some View {
        Label("Encrypted on this Mac before anything is sent.", systemImage: "lock")
            .font(.system(size: 11)).foregroundStyle(.secondary)
    }

    // MARK: Actions

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json, .commaSeparatedText, .plainText, .xml] + [UTType(filenameExtension: "1pux")].compactMap { $0 }
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { load(url) }
    }

    private func load(_ url: URL) {
        error = nil
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            error = String(localized: "Couldn't open that file.")
            return
        }
        file = url
        fileData = data
        filePassword = ""
        needsPassword = false
        read()
    }

    private func read() {
        guard let fileData, let session else { return }
        do {
            preview = try session.previewImport(fileData, password: needsPassword ? filePassword : nil)
            error = nil
            filePassword = ""
            self.fileData = nil
            compare()
            withAnimation(.snappy) { phase = .preview }
        } catch .passwordRequired {
            withAnimation(.snappy) { needsPassword = true }
        } catch .wrongPassword {
            error = String(localized: "That file password isn't right.")
        } catch .otherAccount {
            error = String(localized: "This file is encrypted with another account's key. Import it into that account, or export it again as password-protected.")
        } catch .empty {
            error = String(localized: "There's nothing to import in this file.")
        } catch {
            self.error = String(localized: "This file isn't in a format Triwarden can import.")
        }
    }

    private func reset() {
        review = nil; reviewedSession = nil; error = nil; filePassword = ""
        withAnimation(.snappy) { phase = .choose; preview = nil; needsPassword = false; file = nil; fileData = nil }
    }

    private func runImport() {
        guard isPreview, destinationReady, let preview, let session, let review else { return }
        // A sync may land between rendering the button and pressing Return.
        let destination = vaultId
        let current = ImportComparison(preview: preview, existing: session.items,
                                       accountID: session.id, organizationID: destination)
        guard current == review.comparison, review.generation == session.comparisonGeneration,
              let updates = review.updates(in: preview, existing: session.items, folders: session.folders,
                                           generation: session.comparisonGeneration) else {
            compare(afterSync: true)
            return
        }
        guard let items = review.readyItems(in: preview, accepting: acceptedChanges),
              !items.isEmpty || !updates.isEmpty else { return }
        deliveryReport = nil
        error = nil
        phase = .importing
        Task { @MainActor in
            @MainActor func isCurrent() -> Bool {
                model.isUnlocked && self.session === session && destinationReady &&
                    vaultId == destination && self.review?.id == review.id
            }
            guard isCurrent() else { dismiss(); return }
            do {
                let add = try items.isEmpty ? nil : session.prepareImport(items, folders: preview.folders, organizationId: destination)
                let result = try await ImportReview.deliver(updates: updates.count, additions: items.count, isCurrent: isCurrent) {
                    await ImportMergeSave.run(updates, in: session, organizationID: destination, isCurrent: isCurrent)
                } add: {
                    guard let add else { return true }
                    return try await add()
                }
                guard model.isUnlocked, self.session === session else { return }
                switch result {
                case .done(let synced):
                    if !synced { error = String(localized: "Import saved. Sync failed; do not import the file again.") }
                    phase = .done(added: items.count, updated: updates.count)
                case .interrupted(let confirmed, let uncertain, let notSent):
                    deliveryReport = String(localized: "Confirmed: \(confirmed). Unconfirmed: \(uncertain). Not sent: \(notSent).")
                    phase = .interrupted
                case .changed, .unavailable:
                    phase = .preview
                    compare(afterSync: true)
                    error = result == .changed ? String(localized: "The vault changed. Review your choices before importing.")
                        : String(localized: "Check edit permissions and sync before merging.")
                }
            } catch {
                guard isCurrent() else { return }
                self.error = String(localized: "The import didn't go through: \(error.localizedDescription)")
                phase = .preview
            }
        }
    }
}

private let exportLog = Logger(subsystem: "io.github.sinhong2011.triwarden", category: "CredentialExchange")

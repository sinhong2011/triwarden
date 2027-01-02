import SwiftUI
import VaultwardenAPI

extension BackupCheck.Issue {
    func label(forecast: Bool) -> String {
        switch self {
        case .trash: String(localized: "Trash")
        case .unsupported: String(localized: "Unsupported item")
        case .skipped: String(localized: "Excluded from export")
        case .attachments: String(localized: "Attachments")
        case .archived: String(localized: "Archived")
        case .collections: String(localized: "Collections")
        case .folder: String(localized: "Folder")
        case .websites: forecast ? String(localized: "Websites and matching rules") : String(localized: "Websites")
        case .customFields: forecast ? String(localized: "Custom field types") : String(localized: "Custom fields")
        case .apiKey: String(localized: "API Key")
        case .passkey: String(localized: "Passkeys")
        case .history: String(localized: "Password history")
        case .reprompt: String(localized: "Ask for master password")
        case .favorite: String(localized: "Favorite")
        case .details: String(localized: "Other details")
        case .totp: String(localized: "One-time code")
        case .password: String(localized: "Password")
        case .notes: String(localized: "Notes")
        case .username: String(localized: "Username")
        case .name: String(localized: "Name")
        case .missing: String(localized: "Missing from file")
        case .unverified: String(localized: "Couldn’t verify everything")
        }
    }

    static func summary(_ issues: Set<Self>, forecast: Bool) -> String {
        allCases.filter(issues.contains).map { $0.label(forecast: forecast) }.joined(separator: " · ")
    }
}

/// Always visible directly under the selected format. Show the reason for
/// opening the detailed list without putting any item names in the form.
struct BackupSummary: View {
    let report: BackupCheck.Report
    let format: VaultExport.Format
    let open: () -> Void

    var body: some View {
        let issues = report.rows.reduce(into: Set<BackupCheck.Issue>()) { $0.formUnion($1.issues) }
        return Button(action: open) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("\(report.fileCount) of \(report.itemCount) items included").fontWeight(.medium)
                        if !report.rows.isEmpty {
                            Text("\(report.rows.count) affected items").foregroundStyle(.secondary)
                        }
                    }
                    Group {
                        if report.blocked { Text("Unsupported item") }
                        else if report.incomplete { Text("Couldn’t verify everything") }
                        else if !issues.isEmpty { Text(verbatim: BackupCheck.Issue.summary(issues, forecast: true)) }
                        else if report.unusedGroupCount > 0 { Text("\(report.unusedGroupCount) unused folders or collections won't be restored") }
                        else if report.itemCount == 0 { Text("No items to restore") }
                        else if format == .kdbx { Text("Not checked yet") }
                        else { Text("No known losses") }
                    }
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            }
            .font(.system(size: 13))
            .padding(.horizontal, 12).frame(height: 52)
            .background(Color.panelStrong, in: .rect(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.panelEdge))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(Text("Details…"))
        .accessibilityIdentifier("backupForecast")
    }
}

struct BackupReportView: View {
    let report: BackupCheck.Report
    let forecast: Bool
    let format: VaultExport.Format
    let names: () -> [String]
    @State private var showNames = false
    @State private var expanded = Set<Set<BackupCheck.Issue>>()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if forecast {
                Text("\(report.fileCount) of \(report.itemCount) items included")
                    .font(.system(size: 15, weight: .semibold))
                if format == .csv && report.fileCount == 0 && report.itemCount > 0 && !report.blocked {
                    Text("No items can be exported as CSV. Choose encrypted JSON to include them.")
                } else if report.hasDifferences { Text("These details may change or be left out when you restore.") }
                else if report.matches { Text("No known losses") }
                if format == .kdbx { Text("KeePass files can’t be checked here. Open the file in KeePassXC or export as encrypted JSON.") }
                if report.blocked {
                    Text("This vault contains an unsupported item type. Export it with an updated Bitwarden client to preserve all data.")
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    statusLine("File is readable", symbol: "doc.text",
                               detail: "\(report.itemCount) items in vault · \(report.fileCount) in file")
                    let outcome: LocalizedStringKey = report.matches ? "Contents match" :
                        (report.hasDifferences ? "Differences found" : "Couldn’t verify everything")
                    statusLine(outcome, symbol: report.matches ? "checkmark.circle" : "arrow.left.arrow.right",
                               detail: "\(report.matchedCount) of \(report.itemCount) items match")
                }
                if report.extraCount > 0 {
                    DisclosureGroup("\(report.extraCount) only in file") {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(report.extraIndices, id: \.self) { index in
                                Text("Readable item \(index + 1)").foregroundStyle(.secondary)
                            }
                        }
                        .padding(.leading, 18)
                    }
                }
                if report.problemCount > 0 {
                    if report.problemPositions.isEmpty {
                        Text("\(report.problemCount) entries can't be imported")
                    } else {
                        DisclosureGroup("\(report.problemCount) entries can't be imported") {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(report.problemPositions, id: \.self) { position in
                                    if report.csvProblems { Text("Row \(position)") }
                                    else { Text("File item \(position)") }
                                }
                            }
                            .padding(.leading, 18)
                        }
                    }
                }
            }
            if report.itemCount == 0 && report.fileCount == 0 { Text("No items to restore") }
            if report.incomplete { Text("Some vault data is unavailable. Sync and check again.") }
            if report.rows.contains(where: { $0.issues.contains(.attachments) }) {
                Text("Save attachments separately. They aren’t included in vault exports.")
            }
            if report.unusedGroupCount > 0 {
                Text("\(report.unusedGroupCount) unused folders or collections won't be restored")
            }
            if !report.rows.isEmpty {
                HStack {
                    Text("\(report.rows.count) affected items").fontWeight(.medium).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Toggle("Show item names", isOn: $showNames).toggleStyle(.checkbox)
                        .accessibilityIdentifier("backupShowNames")
                }
                .padding(.top, 4)
                affectedItems
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.system(size: 13))
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: scenePhase) { _, phase in if phase != .active { showNames = false } }
        .task(id: showNames) {
            guard showNames else { return }
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled { showNames = false }
        }
    }

    private func statusLine(_ title: LocalizedStringKey, symbol: String, detail: LocalizedStringKey) -> some View {
        HStack(spacing: 12) {
            Label(title, systemImage: symbol).fontWeight(.medium)
            Spacer(minLength: 0)
            Text(detail).foregroundStyle(.secondary).monospacedDigit().multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }

    private var affectedItems: some View {
        let groups = report.groups
        let titles = showNames ? names() : []
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(groups) { group in
                if group.id != groups.first?.id { Divider().opacity(0.5) }
                let open = expanded.contains(group.id)
                Button {
                    if open { expanded.remove(group.id) } else { expanded.insert(group.id) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .medium))
                            .rotationEffect(.degrees(open ? 90 : 0))
                            .foregroundStyle(.secondary)
                        Text(verbatim: BackupCheck.Issue.summary(group.issues, forecast: forecast))
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 6)
                        Text(group.indices.count, format: .number).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 38)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint(open ? Text("Hide") : Text("Show All"))
                if open {
                    ForEach(group.indices, id: \.self) { index in
                        HStack(spacing: 10) {
                            Text("Item \(index + 1)").foregroundStyle(.secondary).monospacedDigit()
                            if titles.indices.contains(index) {
                                Text(verbatim: titles[index]).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        .font(.system(size: 12))
                        .frame(minHeight: 26)
                        .padding(.leading, 18)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("backupAffected-\(index)")
                    }
                    Color.clear.frame(height: 6)
                }
            }
        }
        .padding(.horizontal, 14)
        .background(Color.panelStrong, in: shape)
        .overlay(shape.strokeBorder(Color.panelEdge))
        .onChange(of: showNames) { _, show in
            if show, expanded.isEmpty, let first = groups.first { expanded.insert(first.id) }
        }
    }
}

/// Local inspection shares the export sheet's vault selection. No import
/// action or collection creation is available from this screen.
struct BackupReviewPane: View {
    @Environment(AppModel.self) private var model
    @Binding var review: BackupCheck.Review
    @Binding var savedPassword: String
    let session: AccountSession
    let format: VaultExport.Format
    let back: () -> Void
    let done: () -> Void
    let choose: () -> Void
    let useJSON: () -> Void
    @State private var password = ""

    private var forecast: Bool { review.file == nil }
    private var context: String {
        let vault = session.transferVaults().first { $0.id == review.scope.organization }?.name
        return [review.file?.lastPathComponent, session.account.email, session.account.serverSummary, vault]
            .compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FormHeader(symbol: forecast ? "square.and.arrow.up" : "doc.text.magnifyingglass",
                       title: forecast ? "Before Export" : (review.saved ? "Backup saved" : "Backup Check"),
                       subtitle: "\(context)")
                .lineLimit(2).truncationMode(.middle).padding(20)
            ScrollView {
                content.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22).padding(.bottom, 18)
            }
            .thinScroller()
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 430)
            .fixedSize(horizontal: false, vertical: true)
            footer
        }
        .task(id: review.request) { await readIfNeeded() }
        .onDisappear { password = "" }
    }

    @ViewBuilder private var content: some View {
        switch review.stage {
        case .forecast(let report), .finished(.readable(let report)):
            BackupReportView(report: report, forecast: forecast, format: format) {
                session.backupSource(review.scope)?.items.map(\.name) ?? []
            }
        case .reading:
            HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Checking…") }
        case .protectedItems(let wrong):
            VStack(alignment: .leading, spacing: 12) {
                Text("Verify your master password to compare protected items.")
                PasswordField(title: "Master password", text: $password, onSubmit: retry)
                if wrong { Text("That master password isn't right.").foregroundStyle(.red) }
            }
        case .finished(.filePassword(let wrong)):
            VStack(alignment: .leading, spacing: 10) {
                Text("File password").fontWeight(.medium)
                PasswordField(title: "File password", text: $password, onSubmit: retry)
                if wrong { Text("That file password isn't right.").foregroundStyle(.red) }
            }
        case .finished(let result):
            VStack(alignment: .leading, spacing: 10) {
                Label(result == .keepass ? "Not checked yet" : "File could not be read",
                      systemImage: "exclamationmark.triangle").fontWeight(.medium)
                switch result {
                case .keepass:
                    Text("KeePass files can’t be checked here. Open the file in KeePassXC or export as encrypted JSON.")
                case .empty: Text("No items to restore")
                case .otherAccount:
                    Text("This file is encrypted with another account's key. Import it into that account, or export it again as password-protected.")
                case .inaccessible: Text("Couldn't open that file.")
                default: Text("This file isn't in a format Triwarden can import.")
                }
            }
            .font(.system(size: 13))
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if !forecast {
                Button("Check another file…", action: choose)
                    .buttonStyle(.appSecondarySmall)
                    .disabled(review.stage == .reading)
            }
            Spacer(minLength: 0)
            Button("Back", action: back).buttonStyle(.appSecondary).keyboardShortcut(.cancelAction)
            switch review.stage {
            case .protectedItems, .finished(.filePassword):
                Button("Verify", action: retry).buttonStyle(.appPrimary)
                    .keyboardShortcut(.defaultAction).disabled(password.isEmpty)
            case .forecast(let report):
                if BackupCheck.recommendsJSON(report, format: format) {
                    Button("Use Encrypted JSON", action: useJSON).buttonStyle(.appPrimary)
                }
            case .finished(.keepass):
                Button("Use Encrypted JSON", action: useJSON).buttonStyle(.appPrimary)
            case .finished:
                Button("Done", action: done).buttonStyle(.appPrimary).keyboardShortcut(.defaultAction)
            case .reading: EmptyView()
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .background(alignment: .top) { Divider().opacity(0.5) }
    }

    private func retry() {
        guard !password.isEmpty else { return }
        if case .protectedItems = review.stage {
            guard session.backupScope(organizationID: review.scope.organization) == review.scope else { return }
            let verified = model.verifyMasterPassword(password, accountId: session.id)
            password = ""
            review.retry(verified: verified)
        } else if case .finished(.filePassword) = review.stage {
            review.retry()
        }
    }

    private func readIfNeeded() async {
        guard case .reading = review.stage, let file = review.file else { return }
        let request = review.request, scope = review.scope
        let input = review.saved && !savedPassword.isEmpty ? savedPassword : password
        if review.saved { savedPassword = "" }
        password = ""
        do {
            let result = try await session.checkBackup(file, password: input.isEmpty ? nil : input, scope: scope)
            guard !Task.isCancelled, model.session(for: scope.account) === session else { return }
            review.finish(result, request: request, current: session.backupScope(organizationID: scope.organization))
        } catch {
            // The sheet was closed or the comparison's vault is no longer current.
            if !Task.isCancelled && review.request == request { back() }
        }
    }
}

#if DEBUG
import TriCrypto

extension Snapshot {
    /// The export form, its warning list and a trial read use the same
    /// synthetic records. No user defaults, saved credentials or files.
    static func backupViews(model: AppModel) -> [(String, AnyView, CGSize)] {
        guard let account = model.accounts.first,
              let key = try? SymmetricKeyPair(combined: Data(repeating: 7, count: 64)) else { return [] }
        let session = AccountSession(account: account, userKey: key,
                                     makeClient: { _ in preconditionFailure("Offline preview") }, makeSession: { .shared })
        guard let scope = session.backupScope(organizationID: nil) else { return [] }
        var sample = VaultItem(id: "card", accountId: account.id, kind: .card, name: "Sample", username: nil,
                               host: nil, password: nil, totp: nil, notes: nil, favorite: false)
        sample.attachments = [.init(id: "file", fileName: "sample", size: 10, sizeName: "10 B", fileKey: key)]
        let source = BackupCheck.Source(items: model.items + [sample], accountID: account.id, organizationID: nil)
        let report = BackupCheck.forecast(source, format: .csv)
        let before = BackupCheck.Review(scope: scope, forecast: report)
        var checked = BackupCheck.Review(scope: scope, file: URL(fileURLWithPath: "/example.csv"), saved: true, protected: false)
        let data = Data("name,type,login_uri\nExample,login,https://example.org\n".utf8)
        if let preview = try? VaultImport.preview(data) {
            checked.finish(.readable(BackupCheck.compare(preview, to: source)), request: checked.request, current: scope)
        }
        func pane(_ value: BackupCheck.Review) -> AnyView {
            AnyView(BackupReviewPane(review: .constant(value), savedPassword: .constant(""), session: session,
                                     format: .csv, back: {}, done: {}, choose: {}, useJSON: {}))
        }
        let size = CGSize(width: 536, height: 606)
        return [("backup-export", AnyView(ExportSheet(previewCSV: report)), size),
                ("backup-before", pane(before), size), ("backup-read", pane(checked), size)]
    }
}
#endif

import SwiftUI
import VaultwardenAPI

struct ImportReviewHeader: View {
    let file: String?
    let format: LocalizedStringKey
    let added: Int
    let updated: Int

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Import").font(.system(size: 18, weight: .bold))
                HStack(spacing: 6) {
                    if let file {
                        Image(systemName: "doc.text")
                        Text(verbatim: file).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: "·")
                    }
                    Text(format).lineLimit(1).truncationMode(.tail)
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Text("Add \(added) · Update \(updated)")
                .font(.system(size: 13, weight: .medium)).monospacedDigit().fixedSize()
        }
    }
}

/// The selected file row controls a single comparison. Clicking a transfer
/// arrow explicitly switches this row from creating a copy to editing in place.
struct ImportReviewList: View {
    typealias Row = ImportReview.Row
    typealias Field = ImportComparison.Field
    typealias Pick = DuplicateReview.Pick
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Binding var review: ImportReview
    let preview: ImportPreview
    var extraHeight: CGFloat = 0
    @State private var selection = ImportReview.Selection()
    @State private var prompt: AppModel.RepromptRequest?
    @State private var verifiedRow: Int?
    @State private var showList = false
    @State private var access: Access?
    private struct Access {
        let row: Int
        let canEdit: Bool
    }

    private var session: AccountSession? { model.session(for: review.accountID) }
    private var narrow: Bool { (NSScreen.main?.visibleFrame.width ?? 1024) < 918 }
    private var listBeside: Bool { review.needsList && !narrow }
    private var height: CGFloat {
        min(400, max(184, (NSScreen.main?.visibleFrame.height ?? 820) - 242 - extraHeight))
    }

    private func savedItem(_ row: Row) -> VaultItem? {
        guard model.isUnlocked else { return nil }
        #if DEBUG
        if model.previewUnlocked && model.sessions.isEmpty { return review.existingItem(for: row, in: model.items) }
        #endif
        guard let session, session.comparisonGeneration == review.generation else { return nil }
        return review.existingItem(for: row, in: session.items)
    }

    private func checkAccess(_ row: Row?) {
        access = nil
        guard let row, case .changed = row.match, !review.comparison.ambiguous.contains(row.id),
              let saved = savedItem(row) else { return }
        #if DEBUG
        if model.previewUnlocked && model.sessions.isEmpty {
            access = .init(row: row.id, canEdit: true)
            return
        }
        #endif
        guard let session, session.canCompareImport(saved) else { return }
        access = .init(row: row.id, canEdit: session.canMergeImport(saved))
    }

    private var reveal: ImportReview.Reveal? {
        get { selection.reveal }
        nonmutating set { selection.reveal = newValue }
    }

    var body: some View {
        let selected = selection.row(in: review)
        let outline = RoundedRectangle(cornerRadius: 14, style: .continuous)
        HStack(spacing: 0) {
            if listBeside {
                ScrollViewReader { proxy in
                    itemList(selected: selected).frame(width: 224)
                        .onChange(of: selected?.id) { _, id in
                            if let id { proxy.scrollTo(id) }
                        }
                }
                Divider()
            }
            Group {
                if let selected {
                    detail(selected).id(selected.id)
                } else {
                    Text("No Item Selected").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Color.panel)
        }
        .frame(height: review.needsList ? height : nil)
        .frame(minHeight: 146, maxHeight: height)
        .fixedSize(horizontal: false, vertical: !review.needsList)
        .background(Color.panel)
        .clipShape(outline)
        .overlay(outline.strokeBorder(Color.panelEdge).allowsHitTesting(false))
        .sheet(item: $prompt) { request in
            RepromptSheet(item: request.item) {
                guard prompt?.id == request.id else { return }
                prompt = nil
                request.action()
            }
        }
        .onChange(of: selected?.id, initial: true) { _, _ in
            reveal = nil
            verifiedRow = nil
            checkAccess(selected)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { reveal = nil; verifiedRow = nil }
        }
        .onDisappear { reveal = nil; prompt = nil; verifiedRow = nil }
        .task(id: reveal) {
            guard let shown = reveal else { return }
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled, reveal == shown { reveal = nil }
        }
    }

    private func itemList(selected: ImportReview.Row?) -> some View {
        return ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(ImportReview.Group.allCases, id: \.self) { group in
                    if let rows = review.groups[group] {
                        header(group, rows)
                        if !selection.collapsed.contains(group) {
                            ForEach(rows) { row in
                                entry(row, selected: row.id == selected?.id)
                            }
                        }
                    }
                }
            }
            .padding(6)
        }
        .thinScroller()
    }

    private func header(_ group: ImportReview.Group, _ rows: [ImportReview.Row]) -> some View {
        let title: LocalizedStringKey = switch group {
        case .changed: "Changed items"
        case .identical: "Identical items"
        case .likelyDuplicate: "Likely duplicates"
        }
        let open = !selection.collapsed.contains(group)
        let included = rows.count { review.choice(for: $0) != .keepExisting }
        return HStack(spacing: 6) {
            Button {
                selection.toggle(group, in: review)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                    Text(title).font(.system(size: 12, weight: .semibold))
                    Text(rows.count, format: .number).font(.system(size: 11)).monospacedDigit()
                    Spacer(minLength: 0)
                    if !open {
                        Text(included == 0 ? "Skipped" : "\(included) selected").font(.system(size: 11))
                    }
                }
                .foregroundStyle(.secondary)
                .frame(minHeight: 32)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            if open, group != .changed, rows.count > 1 {
                let allIncluded = included == rows.count
                Button(allIncluded ? "Skip All" : "Import All") {
                    review.choose(allIncluded ? .keepExisting : .keepBoth, for: group)
                    reveal = nil
                }
                .buttonStyle(.plain).font(.system(size: 11, weight: .medium)).foregroundStyle(Color.brand)
                .fixedSize().accessibilityHint(Text(title))
            }
        }
        .padding(.horizontal, 10)
    }

    private func entry(_ row: ImportReview.Row, selected: Bool) -> some View {
        let incoming = preview.items[row.id]
        let number = String(localized: "Item \(row.id + 1)")
        let description = [incoming.name, incoming.username, incoming.host, number].compactMap { $0 }.joined(separator: " · ")
        let choice = review.choice(for: row)
        let status: LocalizedStringKey = switch choice {
        case .keepExisting: "Keep Existing"
        case .keepBoth: "Add as a copy"
        case .merge: review.isPending(row) ? "Unresolved" : "Merge"
        }
        return Button {
            showList = false
            guard !selected else { return }
            selection.select(row)
        } label: {
            HStack(spacing: 5) {
                // Show one useful identifier in the list. The heading has both.
                // Do not send hosts from an unimported file to an icon service.
                LoginIdentityLabel(name: incoming.name,
                                   username: incoming.username?.isEmpty == false ? incoming.username : incoming.host,
                                   host: nil, itemNumber: review.numberedRows.contains(row.id) ? row.id + 1 : nil,
                                   compact: true)
                Spacer(minLength: 0)
                if choice != .keepBoth {
                    let icon = choice == .keepExisting ? "minus" : (review.isPending(row) ? "circle.dotted" : "arrow.triangle.merge")
                    Image(systemName: icon).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(review.isPending(row) ? Color.brand : .secondary).help(Text(status))
                }
            }
            .padding(10)
            .background { VaultRowBackground(isSelected: selected, hovered: false) }
            .contentShape(.rect)
        }
        .buttonStyle(.hover(cornerRadius: 13))
        .accessibilityIdentifier("compareImport-\(row.id)")
        .accessibilityLabel(Text(verbatim: description))
        .accessibilityValue(Text(status))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(description)
        .id(row.id)
    }

    private func detail(_ row: Row) -> some View {
        let item = preview.items[row.id]
        let saved = access?.row == row.id ? savedItem(row) : nil
        let locked = saved?.reprompt == true && verifiedRow != row.id
        let claimed = review.claimedByAnotherRow(row)
        let plan = saved.flatMap {
            review.proposal(for: row, in: preview, saved: $0, folders: session?.folders ?? [],
                            picks: review.picks(for: row))
        }
        let editable = !claimed && plan != nil && access?.canEdit == true
        let merged = review.choice(for: row) == .merge
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if review.needsList && narrow {
                    Button { showList = true } label: { Image(systemName: "sidebar.left") }
                        .buttonStyle(.borderless).help("Review conflicts")
                        .popover(isPresented: $showList) {
                            itemList(selected: row).frame(width: 272, height: 320)
                        }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.name).font(.system(size: 15, weight: .semibold))
                    let detail = [item.username, item.host].compactMap { $0 }.joined(separator: " · ")
                    if !detail.isEmpty { Text(verbatim: detail).font(.callout).foregroundStyle(.secondary) }
                }
                .lineLimit(1).truncationMode(.middle)
                .help([item.name, item.username, item.host].compactMap { $0 }.joined(separator: "\n"))
                Spacer(minLength: 0)
                if merged, !locked, !review.picks(for: row).isEmpty {
                    Button {
                        reveal = nil
                        apply(row, picks: [:])
                    } label: {
                        Image(systemName: "arrow.counterclockwise").frame(width: 24, height: 24)
                    }
                    .buttonStyle(.hover).help("Reset Changes").accessibilityLabel("Reset Changes")
                }
                options(row, editable: editable, locked: locked)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            Divider()
            switch row.match {
            case .changed(let fields):
                if review.comparison.ambiguous.contains(row.id) {
                    Text("Multiple saved items match this row. Keep them or import a separate copy.")
                        .foregroundStyle(.secondary).padding(18).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if locked {
                    Button("Confirm it's you") { authorize(row) {} }
                        .buttonStyle(.appSecondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if saved != nil {
                    table(row, fields: fields, plan: plan, editable: editable)
                    if !editable {
                        message(claimed ? "Another row is already updating this item."
                                : "Merge unavailable. Keep the saved item or import a separate copy.")
                    } else if merged, let plan, plan.ready && !plan.hasChanges {
                        message("No changes")
                    }
                } else {
                    Text("Check edit permissions and sync before merging.")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .likelyDuplicate:
                Text("These items match by passkey or by name and item type. Review them before importing.")
                    .foregroundStyle(.secondary).padding(18).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .identical:
                Label("Identical items", systemImage: "equal.circle")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .new: EmptyView()
            }
            if let next = review.pending.first(where: { $0 != row.id }) {
                Divider()
                Button {
                    selection.select(review.comparison.rows[next])
                } label: {
                    HStack(spacing: 5) {
                        Text("Review conflicts")
                        Text(verbatim: preview.items[next].name).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "arrow.right")
                    }
                    .foregroundStyle(Color.brand)
                }
                .buttonStyle(.plain).font(.callout).padding(.horizontal, 14).padding(.vertical, 9)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func message(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func options(_ row: Row, editable: Bool, locked: Bool) -> some View {
        let options: [(ImportReview.Choice, LocalizedStringKey)] = editable
            ? [(.keepExisting, "Keep Existing"), (.merge, "Merge"), (.keepBoth, "Add as a copy")]
            : [(.keepExisting, "Keep Existing"), (.keepBoth, "Add as a copy")]
        let choice = Binding<ImportReview.Choice>(get: { review.choice(for: row) }) { next in
            guard next != review.choice(for: row) else {
                if locked && next == .merge { authorize(row) {} }
                return
            }
            reveal = nil
            if next == .merge { authorize(row) { apply(row, picks: [:]) } }
            else { review.choose(next, for: row) }
        }
        return AppSegmented(options: options, selection: choice, compact: true)
            .lineLimit(1).minimumScaleFactor(0.8)
            .frame(width: editable ? 354 : 246)
            .accessibilityLabel(Text(verbatim: preview.items[row.id].name))
    }

    private func table(_ row: Row, fields: [Field], plan: ImportMerge?, editable: Bool) -> some View {
        let mode = review.choice(for: row)
        let middle: LocalizedStringKey = switch mode {
        case .keepBoth: "Add as a copy"
        case .merge: "Merge Result"
        case .keepExisting: "Keep Existing"
        }
        let rows = fields.map { field -> MergeTable.Row in
            if field == .details {
                return .init(field: field, left: String(localized: "Saved"),
                             result: mode == .merge ? String(localized: "Keep Existing") : nil,
                             right: String(localized: "Unavailable"))
            }
            guard let plan else {
                // Even when updating is unsafe, existing read-only comparisons
                // remain available once visibility and reprompt are checked.
                let pair = review.values(for: row, field: field, reveal: reveal, in: preview,
                                         existing: session?.items ?? model.items)
                return .init(field: field, left: pair?.saved, result: nil, right: pair?.incoming,
                             revealable: field.comparable)
            }
            let shown = reveal?.field
            let left = plan.source(.left, for: field, revealing: shown)
            let right = plan.source(.right, for: field, revealing: shown)
            let result = switch mode {
            case .merge: plan.result(for: field, revealing: shown)
            case .keepBoth: right
            case .keepExisting: left
            }
            let active = mode == .merge
            let interactive = editable && plan.canChoose(field)
            let sensitive = switch field {
            case .password, .apiKey, .property, .websites, .notes: true
            default: false
            }
            return .init(field: field, left: left, result: result, right: right,
                         pick: active ? plan.picks[field] : nil,
                         editable: interactive, combine: interactive && plan.canCombine(field),
                         pending: active && plan.unresolved.contains(field),
                         resettable: interactive && review.picks(for: row)[field] != nil,
                         revealable: sensitive, note: active ? note(field, plan: plan) : nil)
        }
        return MergeTable(left: .init(title: String(localized: "In the vault")),
                          middle: editable ? middle : nil, right: .init(title: String(localized: "In file")),
                          rows: rows, fromFile: true, revealed: reveal?.field) { field in
            reveal = nil
            if let field {
                authorize(row) {
                    reveal = .init(reviewID: review.id, rowID: row.id, field: field, verified: verifiedRow == row.id)
                }
            }
        } select: { field, pick in
            guard editable else { return }
            var picks = review.picks(for: row)
            picks[field] = pick
            apply(row, picks: picks)
        }
    }

    private func note(_ field: Field, plan: ImportMerge) -> LocalizedStringKey? {
        switch field {
        case .websites where plan.unresolved.contains(field): "Choose one set of website rules."
        case .websites where plan.expandsAutoFill: "AutoFill may suggest this login on additional websites."
        case .password where plan.replacesPassword:
            plan.saved.passwordHistory.count >= 5 ? "Password history keeps the last five passwords."
                : "The previous password will be saved in password history."
        case .folder where !plan.canChoose(field): "Stay in the current folder"
        case .apiKey, .customFields, .details, .property:
            plan.canChoose(field) ? nil : "This field stays unchanged."
        default: nil
        }
    }

    private func apply(_ row: Row, picks: [Field: Pick]) {
        guard selection.row(in: review) == row, access?.row == row.id, access?.canEdit == true,
              let saved = savedItem(row) else { return }
        review.merge(row, picks: picks, in: preview, saved: saved, folders: session?.folders ?? [],
                     verified: verifiedRow == row.id)
    }

    private func authorize(_ row: Row, action: @escaping () -> Void) {
        guard let saved = savedItem(row), let session, access?.row == row.id else { return }
        guard saved.reprompt && verifiedRow != row.id else { action(); return }
        let reviewID = review.id
        prompt = .init(item: saved) {
            guard self.session === session, review.id == reviewID, selection.row(in: review) == row,
                  let current = savedItem(row), current.reprompt, session.canCompareImport(current) else { return }
            verifiedRow = row.id
            action()
        }
    }
}

/// Shared by the import comparison and duplicate merge. Only the caller
/// can authorize and supply actual values. Nil is hidden, "" is empty.
struct ComparisonValue: View {
    let value: String?
    var monospaced = true

    var body: some View {
        Group {
            if let value {
                if value.isEmpty {
                    Text("Empty").font(.callout).foregroundStyle(.secondary)
                } else {
                    Text(verbatim: value).font(.system(size: 12, design: monospaced ? .monospaced : .default))
                        .fixedSize(horizontal: false, vertical: true).privacySensitive()
                }
            } else {
                Text(verbatim: "••••••••").accessibilityLabel(Text("Hidden"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ComparisonRevealButton: View {
    let field: ImportComparison.Field
    let shown: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            Image(systemName: shown ? "eye.slash" : "eye")
                .font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: 24, height: 24).contentShape(.circle)
        }
        .buttonStyle(.hover)
        .help(shown ? Text("Hide") : Text("Show"))
        .accessibilityLabel(Text(verbatim: [shown ? String(localized: "Hide") : String(localized: "Show"),
                                            field.label].joined(separator: " ")))
    }
}

extension ImportComparison.Field {
    var comparable: Bool {
        switch self {
        case .apiKey, .property, .password, .notes, .name, .username, .folder, .websites: true
        case .totp, .customFields, .passkey, .favorite, .reprompt, .history, .details: false
        }
    }

    var label: String {
        switch self {
        case .details: String(localized: "Item details")
        case .apiKey: String(localized: "API key")
        case .property(let name): Self.propertyLabel(name)
        case .password: String(localized: "Password")
        case .notes: String(localized: "Notes")
        case .totp: String(localized: "One-time code")
        case .websites: String(localized: "Websites")
        case .customFields: String(localized: "Custom fields")
        case .name: String(localized: "Name")
        case .username: String(localized: "Username")
        case .folder: String(localized: "Folder")
        case .favorite: String(localized: "Favorite")
        case .history: String(localized: "Password history")
        case .reprompt: String(localized: "Ask for master password")
        case .passkey: String(localized: "Passkey")
        }
    }

    private static func propertyLabel(_ name: String) -> String {
        switch name {
        case "number": String(localized: "Card number")
        case "code": String(localized: "Security code")
        case "privateKey": String(localized: "Private key")
        case "publicKey": String(localized: "Public key")
        case "keyFingerprint": String(localized: "Fingerprint")
        case "username": String(localized: "Username")
        case "email": String(localized: "Email")
        default: DocumentField.readableName(name)
        }
    }
}

#if DEBUG
extension Snapshot {
    static func importMergeViews() -> [(String, AnyView, CGSize)] {
        let vault = AppModel()
        vault.previewUnlocked = true
        vault.phase = .vault
        let names = ["Pine", "Northwind", "Atlas", "Studio"]
        let user = "alex@example.org"
        vault.items = names.enumerated().map { index, name in
            let host = name.lowercased() + ".example.org"
            return VaultItem(id: String(index), accountId: "demo", name: name, username: user, host: host,
                             password: "sample", totp: nil, notes: index == 0 ? "Personal" : nil,
                             uri: "https://" + host, favorite: false)
        }
        let rows: [[String: Any]] = vault.items.enumerated().map { index, item in
            var sites = [["uri": item.uri!]]
            if index == 0 { sites.append(["uri": item.uri! + "/account"]) }
            let login: [String: Any] = ["username": user, "password": index < 2 ? "revised" : "sample", "uris": sites]
            var row: [String: Any] = ["type": 1, "name": index == 0 ? "Pine Studio" : item.name, "login": login]
            if index == 0 { row["notes"] = "Team workspace"; row["favorite"] = true }
            return row
        }
        guard let data = try? JSONSerialization.data(withJSONObject: ["items": rows]),
              let preview = try? VaultImport.preview(data) else { return [] }
        return ["draft", "ready", "single"].compactMap { stage in
            var file = preview
            if stage == "single" { file.items = [file.items[0]] }
            var review = ImportReview(preview: file, existing: vault.items, accountID: "demo", organizationID: nil)
            let row = review.comparison.rows[0]
            let picks: [ImportReview.Field: ImportReview.Pick] = stage == "ready" ? [.password: .right] : [:]
            guard review.merge(row, picks: picks, in: file, saved: vault.items[0], folders: [], verified: false)
            else { return nil }
            let size = CGSize(width: review.needsList ? 986 : 772, height: 554)
            let view = VStack(alignment: .leading, spacing: 16) {
                ImportReviewHeader(file: "vault.json", format: "Bitwarden JSON", added: review.included(in: file).count,
                                   updated: review.updateCount)
                ImportReviewList(review: .constant(review), preview: file)
                FormFooter(action: "Apply Changes", cancelTitle: "Back", defaultAction: false,
                           disabled: !review.pending.isEmpty, cancel: {}, submit: {}) { EmptyView() }
                    .padding(.horizontal, -20)
            }
            .padding(.horizontal, 20).padding(.top, 20).frame(width: size.width)
            .environment(vault)
            return ("merge-import-" + stage, AnyView(view), size)
        }
    }
}
#endif

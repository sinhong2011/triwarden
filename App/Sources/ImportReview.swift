import Foundation
import VaultwardenAPI

/// Decisions belong to positions in one file, not to login names or to vault
/// item IDs. Two rows can legitimately refer to the same saved login.
struct ImportReview {
    typealias Row = ImportComparison.Row
    enum Choice: Hashable { case keepExisting, merge, keepBoth }
    enum Group: CaseIterable, Hashable { case changed, identical, likelyDuplicate }

    /// Only comparisons need a place in the sidebar. New items in the file
    /// are included automatically and do not affect the width of the sheet.
    var needsList: Bool { groups.count > 1 || (groups.values.first?.count ?? 0) > 1 }

    struct Selection {
        private var itemID: Int?
        private(set) var collapsed = Set<Group>()
        var reveal: Reveal?

        func row(in review: ImportReview) -> Row? {
            if let itemID, review.comparison.rows.indices.contains(itemID) {
                return review.comparison.rows[itemID]
            }
            for group in Group.allCases where !collapsed.contains(group) {
                if let first = review.groups[group]?.first { return first }
            }
            return nil
        }

        mutating func select(_ row: Row) {
            reveal = nil
            itemID = row.id
            if case .changed = row.match { collapsed.remove(.changed) }
        }

        mutating func toggle(_ group: Group, in review: ImportReview) {
            guard let rows = review.groups[group] else { return }
            reveal = nil
            if collapsed.remove(group) != nil {
                itemID = rows.first?.id
            } else {
                collapsed.insert(group)
                if rows.contains(where: { $0.id == itemID }) { itemID = nil }
            }
        }
    }

    let id = UUID()
    let accountID: String
    let organizationID: String?
    let generation: Int
    let comparison: ImportComparison
    let groups: [Group: [Row]]
    /// The file position is only useful when two visible identities coincide.
    let numberedRows: Set<Int>
    private var choices: [Int: Choice] = [:]
    private var drafts: [Int: Draft] = [:]
    private var targets: [String: Int] = [:]

    init(preview: ImportPreview, existing: [VaultItem], accountID: String, organizationID: String?,
         generation: Int = 0, previous: ImportReview? = nil) {
        self.accountID = accountID
        self.organizationID = organizationID
        self.generation = generation
        comparison = ImportComparison(preview: preview, existing: existing, accountID: accountID, organizationID: organizationID)
        var groups = [Group: [Row]]()
        var first = [[String]: Int]()
        var numbered = Set<Int>()
        for row in comparison.rows {
            switch row.match {
            case .new: continue
            case .changed: groups[.changed, default: []].append(row)
            case .identical: groups[.identical, default: []].append(row)
            case .likelyDuplicate: groups[.likelyDuplicate, default: []].append(row)
            }
            let item = preview.items[row.id]
            let label = [item.name, item.username ?? "", item.host ?? ""]
            if let other = first.updateValue(row.id, forKey: label) {
                numbered.insert(other)
                numbered.insert(row.id)
            }
        }
        self.groups = groups
        numberedRows = numbered

        // A sync may change the match while the user is reviewing the file.
        // Retain choices only for the same unchanged pair in the same vault.
        if let previous, previous.accountID == accountID, previous.organizationID == organizationID {
            for (index, choice) in previous.choices where comparison.rows.indices.contains(index) {
                if comparison.rows[index] == previous.comparison.rows[index] { choices[index] = choice }
            }
            // A sync can change the bytes without changing a revision or the list
            // of differing fields. Never turn an invalidated edit into a new copy.
            for index in previous.drafts.keys where comparison.rows.indices.contains(index) {
                if comparison.rows[index].match != .new { choices[index] = .keepExisting }
            }
        }
    }

    func choice(for row: Row) -> Choice {
        if drafts[row.id] != nil { return .merge }
        if let choice = choices[row.id] { return choice }
        switch row.match {
        case .identical: return .keepExisting
        case .new, .changed, .likelyDuplicate: return .keepBoth
        }
    }

    mutating func choose(_ choice: Choice, for row: Row) {
        guard choice != .merge, comparison.rows.indices.contains(row.id),
              comparison.rows[row.id] == row, row.match != .new else { return }
        if drafts.removeValue(forKey: row.id) != nil, let id = row.existingID { targets[id] = nil }
        choices[row.id] = choice
    }

    mutating func choose(_ choice: Choice, for group: Group) {
        for row in groups[group] ?? [] { choose(choice, for: row) }
    }

    /// Counts and delivery always use this same selection. Keep original folder
    /// indices so the encrypted import can remap the used folders per batch.
    func included(in preview: ImportPreview) -> [ImportedItem] {
        guard preview.items.count == comparison.rows.count else { return [] }
        return comparison.rows.compactMap { choice(for: $0) == .keepBoth ? preview.items[$0.id] : nil }
    }

    /// Acknowledgement applies to these file positions in one review only.
    /// No plaintext field values or item names need to live in selection state.
    struct Changes: Equatable {
        struct Item: Identifiable, Equatable {
            let id: Int
            let hideFields: Bool
            let firstFolderOnly: Bool
            let missingFolders: Bool
        }
        let reviewID: UUID
        let items: [Item]
    }

    func changes(in preview: ImportPreview) -> Changes? {
        guard preview.items.count == comparison.rows.count else { return nil }
        let items = comparison.rows.compactMap { row -> Changes.Item? in
            guard choice(for: row) == .keepBoth else { return nil }
            let item = preview.items[row.id]
            let hide = preview.format == .bitwardenCSV && (item.json["fields"] as? [Any])?.isEmpty == false
            guard hide || item.requiresFolderReview(organization: organizationID != nil) else { return nil }
            return .init(id: row.id, hideFields: hide, firstFolderOnly: organizationID == nil && !item.additionalFolders.isEmpty,
                         missingFolders: item.missingFolders)
        }
        return items.isEmpty ? nil : Changes(reviewID: id, items: items)
    }

    func readyItems(in preview: ImportPreview, accepting accepted: Changes?) -> [ImportedItem]? {
        guard pending.isEmpty else { return nil }
        let required = changes(in: preview)
        guard let required else { return included(in: preview) }
        guard required == accepted else { return nil }
        return included(in: preview).map { $0.acceptingFolderChanges(organization: organizationID != nil) }
    }

    func existingItem(for row: Row, in items: [VaultItem]) -> VaultItem? {
        guard comparison.rows.indices.contains(row.id), comparison.rows[row.id] == row,
              let id = row.existingID else { return nil }
        let matches = items.filter { $0.accountId == accountID && $0.organizationId == organizationID && $0.id == id }
        guard matches.count == 1, let item = matches.first, !item.isDeleted, item.revised == row.revision else { return nil }
        return item
    }

    /// A reveal lasts for just one field on one row of this specific review.
    /// Never put the passwords or notes in selection state or in a hidden Text.
    struct Reveal: Equatable {
        let reviewID: UUID
        let rowID: Int
        let field: ImportComparison.Field
        let verified: Bool
    }

    func values(for row: Row, field: ImportComparison.Field, reveal: Reveal?,
                in preview: ImportPreview, existing: [VaultItem]) -> (saved: String, incoming: String)? {
        guard let reveal, reveal.reviewID == id, reveal.rowID == row.id, reveal.field == field,
              case .changed(let fields) = row.match, fields.contains(field), preview.items.indices.contains(row.id),
              let saved = existingItem(for: row, in: existing), !saved.reprompt || reveal.verified else { return nil }
        let incoming = preview.items[row.id]
        let json = incoming.json
        switch field {
        case .apiKey:
            let before = saved.customFields.filter { $0.name == APIKeyTemplate.keyField }.map(\.value)
            let fields = json["fields"] as? [[String: Any]] ?? []
            let after = fields.filter { $0["name"] as? String == APIKeyTemplate.keyField }.compactMap { $0["value"] as? String }
            return (before.joined(separator: "\n"), after.joined(separator: "\n"))
        case .property(let name):
            guard let object = CipherEditor.Kind(rawValue: incoming.type)?.propertyObject else { return nil }
            return (saved.properties[name] ?? "", (json[object] as? [String: Any])?[name] as? String ?? "")
        case .password: return (saved.password ?? "", (json["login"] as? [String: Any])?["password"] as? String ?? "")
        case .notes: return (saved.notes ?? "", json["notes"] as? String ?? "")
        case .name: return (saved.name, incoming.name)
        case .username: return (saved.username ?? "", incoming.username ?? "")
        case .folder:
            let folders = incoming.folderIndices.compactMap { preview.folders.indices.contains($0) ? preview.folders[$0] : nil }
            return (saved.folderName ?? "", folders.joined(separator: "\n"))
        case .websites:
            let before = ImportComparison.Site.saved(saved)
            let after = ImportComparison.Site.incoming(incoming)
            return (before.map(\.description).joined(separator: "\n"), after.map(\.description).joined(separator: "\n"))
        case .totp, .customFields, .passkey, .favorite, .reprompt, .history, .details: return nil
        }
    }
}

extension ImportReview {
    typealias Field = ImportComparison.Field
    typealias Pick = DuplicateReview.Pick

    // The preview and the vault own their data. Keep only decisions, never
    // secrets, reconstructed edits or authorizations from another comparison.
    private struct Draft {
        let picks: [Field: Pick]
        let ready: Bool
        let changes: Bool
    }

    var hasDrafts: Bool { !drafts.isEmpty }
    var updateCount: Int { drafts.values.count { $0.ready && $0.changes } }
    var pending: [Int] { drafts.compactMap { $1.ready ? nil : $0 }.sorted() }
    func isPending(_ row: Row) -> Bool { drafts[row.id]?.ready == false }
    func picks(for row: Row) -> [Field: Pick] { drafts[row.id]?.picks ?? [:] }

    func claimedByAnotherRow(_ row: Row) -> Bool {
        guard let id = row.existingID, let owner = targets[id] else { return false }
        return owner != row.id
    }

    func proposal(for row: Row, in preview: ImportPreview, saved: VaultItem,
                  folders: [Grouping], picks: [Field: Pick]) -> ImportMerge? {
        guard !comparison.ambiguous.contains(row.id),
              comparison.rows.indices.contains(row.id), comparison.rows[row.id] == row,
              case .changed(let fields) = row.match, saved.id == row.existingID, saved.revised == row.revision,
              saved.accountId == accountID, saved.organizationId == organizationID,
              preview.items.indices.contains(row.id) else { return nil }
        return ImportMerge(saved: saved, incoming: preview.items[row.id], fields: fields,
                           folders: preview.folders, availableFolders: folders, choices: picks)
    }

    /// Only an explicit action on one row may switch it from a copy to an update.
    @discardableResult
    mutating func merge(_ row: Row, picks: [Field: Pick], in preview: ImportPreview, saved: VaultItem,
                        folders: [Grouping], verified: Bool) -> Bool {
        guard !claimedByAnotherRow(row), !saved.reprompt || verified,
              let plan = proposal(for: row, in: preview, saved: saved, folders: folders, picks: picks)
        else { return false }
        choices[row.id] = nil
        drafts[row.id] = Draft(picks: picks, ready: plan.ready, changes: plan.hasChanges)
        targets[saved.id] = row.id
        return true
    }

    /// Build edits only at submission, using the same immutable preview and
    /// unlocked session. Re-check every destination before the first write.
    func updates(in preview: ImportPreview, existing: [VaultItem], folders: [Grouping],
                 generation: Int) -> [ImportMerge]? {
        guard !drafts.isEmpty else { return [] }
        guard generation == self.generation, pending.isEmpty, preview.items.count == comparison.rows.count,
              targets.count == drafts.count else { return nil }
        let matches = Dictionary(grouping: existing.filter {
            $0.accountId == accountID && $0.organizationId == organizationID && targets[$0.id] != nil
        }, by: \.id)
        var changes = [ImportMerge]()
        for index in drafts.keys.sorted() {
            let row = comparison.rows[index]
            guard let id = row.existingID, targets[id] == index, let items = matches[id], items.count == 1,
                  let plan = proposal(for: row, in: preview, saved: items[0], folders: folders, picks: picks(for: row)),
                  plan.ready, plan.hasChanges == drafts[index]?.changes else { return nil }
            if plan.hasChanges { changes.append(plan) }
        }
        return changes
    }

    /// Once any update has landed, a subsequent failure cannot safely reopen
    /// the original preview. Count both paths together and never replay a PUT.
    enum Outcome: Equatable {
        case done(synced: Bool), changed, unavailable
        case interrupted(confirmed: Int, uncertain: Int, notSent: Int)
    }

    @MainActor
    static func deliver(updates: Int, additions: Int, isCurrent: () -> Bool,
                        update: () async -> ImportMergeSave.Result,
                        add: () async throws -> Bool) async throws -> Outcome {
        guard isCurrent() else { return .changed }
        if updates > 0 {
            switch await update() {
            case .changed: return .changed
            case .unavailable: return .unavailable
            case .interrupted(let confirmed, let uncertain):
                return .interrupted(confirmed: confirmed, uncertain: uncertain,
                                    notSent: updates + additions - confirmed - uncertain)
            case .completed: break
            }
        }
        guard additions > 0 else { return .done(synced: true) }
        guard isCurrent() else {
            return .interrupted(confirmed: updates, uncertain: 0, notSent: additions)
        }
        do { return .done(synced: try await add()) }
        catch let failure as ImportDeliveryError {
            return .interrupted(confirmed: updates + failure.confirmed, uncertain: failure.uncertain, notSent: failure.notSent)
        } catch {
            guard updates > 0 else { throw error }
            return .interrupted(confirmed: updates, uncertain: 0, notSent: additions)
        }
    }
}

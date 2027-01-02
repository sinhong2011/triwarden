import Foundation
import TriCrypto
import VaultwardenAPI

/// The source lives only for the duration of a calculation. Results contain
/// counts, positions and field categories, never names, IDs or field values.
enum BackupCheck {
    struct Source: Sendable {
        let items: [VaultItem]
        let groups: [Grouping]
        let organization: Bool
        let incomplete: Bool

        // The decoder may omit an attachment whose file key is unavailable.
        var unavailableAttachments = Set<String>()

        var hasProtectedItems: Bool { items.contains { !$0.isDeleted && $0.reprompt } }
    }

    enum Issue: String, CaseIterable, Hashable, Sendable {
        case trash, unsupported, skipped, attachments, archived, collections, folder, websites, customFields
        case apiKey, passkey, history, reprompt, favorite, details, totp, password, notes, username, name, missing, unverified
    }

    struct Row: Identifiable, Equatable, Sendable {
        /// Position in Source.items, including Trash. Never reuse across vault revisions.
        let id: Int
        let issues: Set<Issue>
    }

    struct Report: Equatable, Sendable {
        let itemCount: Int
        let fileCount: Int
        let extraCount: Int
        let problemCount: Int
        let incomplete: Bool
        let rows: [Row]
        var unusedGroupCount = 0
        var extraIndices: [Int] = []
        var problemPositions: [Int] = []
        var csvProblems = false

        /// Each affected vault item has a single row even if it has several
        /// differences. Trash is outside the reference total.
        var matchedCount: Int { max(0, itemCount - rows.count { !$0.issues.contains(.trash) }) }

        struct Group: Identifiable, Equatable {
            var id: Set<Issue> { issues }
            let issues: Set<Issue>
            let indices: [Int]
        }

        var groups: [Group] {
            var grouped = [Set<Issue>: [Int]]()
            var order = [Set<Issue>]()
            for row in rows {
                if grouped[row.issues] == nil { order.append(row.issues) }
                grouped[row.issues, default: []].append(row.id)
            }
            return order.map { Group(issues: $0, indices: grouped[$0] ?? []) }
        }

        func allowsExport(_ format: VaultExport.Format) -> Bool {
            !blocked && (format != .csv || fileCount > 0)
        }

        var blocked: Bool { rows.contains { $0.issues.contains(.unsupported) } }
        var hasDifferences: Bool {
            !rows.isEmpty || extraCount != 0 || problemCount != 0 || fileCount != itemCount || unusedGroupCount != 0
        }
        /// Readable is a property of the file. Matching also requires a
        /// complete reference vault, no skipped rows and actual items.
        var matches: Bool { !incomplete && !hasDifferences && itemCount > 0 }
    }

    /// Bind every report (and outstanding read) to an exact unlocked session.
    struct Scope: Equatable {
        let session: ObjectIdentifier
        let account: String
        let organization: String?
        let generation: Int
        let incomplete: Bool
    }

    enum Result: Equatable, Sendable {
        case readable(Report)
        case filePassword(wrong: Bool)
        case otherAccount, empty, unsupported, keepass, inaccessible
    }

    /// Read the selected file again, including immediately after an atomic save.
    /// The only operation available here is the import preview reader.
    static func read(_ file: URL, password: String?, accountKey: SymmetricKeyPair?, source: Source) async throws -> Result {
        let work = Task.detached(priority: .userInitiated) { () throws -> Result in
            try Task.checkCancellation()
            guard file.isFileURL else { return .inaccessible }
            let scoped = file.startAccessingSecurityScopedResource()
            defer { if scoped { file.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: file) else { return .inaccessible }
            try Task.checkCancellation()
            // A KDBX writer exists, but the KeePass reader takes XML or CSV.
            if data.starts(with: [0x03, 0xd9, 0xa2, 0x9a, 0x67, 0xfb, 0x4b, 0xb5]) { return .keepass }
            let preview: ImportPreview
            do {
                preview = try VaultImport.preview(data, password: password, accountKey: accountKey, includeProblemOnlyFiles: true)
            } catch ImportError.passwordRequired { return .filePassword(wrong: false) }
            catch ImportError.wrongPassword { return .filePassword(wrong: true) }
            catch ImportError.otherAccount { return .otherAccount }
            catch ImportError.empty { return .empty }
            catch { return .unsupported }
            try Task.checkCancellation()
            var report = compare(preview, to: source)
            // A type name or label in a problem can be arbitrary untrusted text.
            report.csvProblems = preview.format == .bitwardenCSV
            report.problemPositions = preview.problems.compactMap {
                switch $0 {
                case .unknownType(let item): item
                case .unsupportedRow(let row, _): row
                case .unsupportedPasskeyAlgorithm, .unsupportedCredential: nil
                }
            }
            return .readable(report)
        }
        return try await withTaskCancellationHandler {
            let result = try await work.value
            try Task.checkCancellation()
            return result
        } onCancel: { work.cancel() }
    }
}

extension BackupCheck {
    /// Any change of file, vault or session invalidates both the previous
    /// answer and its authorization. A retry gets a fresh request identity.
    struct Review {
        enum Stage: Equatable {
            case forecast(Report)
            case protectedItems(wrong: Bool)
            case reading
            case finished(Result)
        }

        let id = UUID()
        let scope: Scope
        let file: URL?
        let saved: Bool
        private(set) var stage: Stage
        private(set) var request = UUID()

        init(scope: Scope, forecast: Report) {
            self.scope = scope
            file = nil
            saved = false
            stage = .forecast(forecast)
        }

        init(scope: Scope, file: URL, saved: Bool, protected: Bool) {
            self.scope = scope
            self.file = file
            self.saved = saved
            // Fresh exports have already passed the master-password check.
            stage = !saved && protected ? .protectedItems(wrong: false) : .reading
        }

        mutating func retry(verified: Bool = false) {
            switch stage {
            case .protectedItems where !verified:
                stage = .protectedItems(wrong: true)
                return
            case .protectedItems, .finished(.filePassword): break
            default: return
            }
            request = UUID()
            stage = .reading
        }

        mutating func finish(_ result: Result, request: UUID, current: Scope?) {
            guard stage == .reading, current == scope, self.request == request else { return }
            stage = .finished(result)
        }
    }
}

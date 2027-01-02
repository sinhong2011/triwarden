import SwiftUI
import VaultwardenAPI

/// Local password health checks; breach lookups only on request (k-anonymity, see `PwnedPasswords`).
struct WatchtowerReport {
    enum Issue: CaseIterable, Hashable {
        case breached, reused, weak, insecure, twoFactor, cardExpiring, duplicate, oldPassword

        /// Advice, not a problem: doesn't count against the score.
        var isAdvisory: Bool { [.twoFactor, .cardExpiring, .duplicate, .oldPassword].contains(self) }

        var title: LocalizedStringKey {
            switch self {
            case .breached: "Exposed in data breaches"
            case .reused: "Reused passwords"
            case .weak: "Weak passwords"
            case .insecure: "Unsecured websites"
            case .twoFactor: "Two-step login available"
            case .cardExpiring: "Cards expiring"
            case .duplicate: "Duplicate logins"
            case .oldPassword: "Passwords not changed in years"
            }
        }
        var symbol: String {
            switch self {
            case .breached: "exclamationmark.shield"
            case .reused: "arrow.triangle.2.circlepath"
            case .weak: "lock.open"
            case .insecure: "network.slash"
            case .twoFactor: "person.badge.shield.checkmark"
            case .cardExpiring: "creditcard"
            case .duplicate: "square.on.square"
            case .oldPassword: "calendar.badge.clock"
            }
        }
        var tint: Color {
            switch self {
            case .breached: .red
            case .reused, .weak: .orange
            case .insecure: .yellow
            case .twoFactor: .blue
            case .cardExpiring: .orange
            case .duplicate, .oldPassword: .secondary
            }
        }
        /// The mark at the end of an item's row.
        var rowSymbol: String {
            switch self {
            case .breached: "exclamationmark.shield.fill"
            case .reused: "arrow.triangle.2.circlepath"
            case .weak: "exclamationmark.triangle.fill"
            case .insecure: "lock.open.fill"
            default: symbol
            }
        }
        /// The word on the list's chip.
        var shortLabel: LocalizedStringKey {
            switch self {
            case .breached: "Breached"
            case .reused: "Reused"
            case .weak: "Weak"
            case .insecure: "Unencrypted"
            default: title
            }
        }
        /// What that mark says, for its tooltip.
        var rowLabel: LocalizedStringKey {
            switch self {
            case .breached: "Password found in a data breach"
            case .reused: "Password used on other items too"
            case .weak: "Weak password"
            case .insecure: "Saved for an http:// site, sent unencrypted"
            default: title
            }
        }
        var advice: LocalizedStringKey {
            switch self {
            case .breached: "These passwords appear in known breaches. Change them on each site."
            case .reused: "One leak exposes every site that shares a password. Give each its own."
            case .weak: "Short or simple passwords are easy to guess. Generate a longer one."
            case .insecure: "These sites are saved with http://, so the password travels unencrypted."
            case .twoFactor: "These sites offer one-time codes. Turn two-step login on there, then save the code here."
            case .cardExpiring: "Expired, or expiring in the next two months. Put the new card's dates in once it arrives."
            case .duplicate: "Compare logins with the same username and website before removing a copy."
            case .oldPassword: "Unchanged for three years or more. No need to change a strong, unique one; worth it for an account that matters."
            }
        }
    }

    let logins: [VaultItem]
    let issues: [Issue: [VaultItem]]
    /// Logins that share a password, grouped; `issues[.reused]` lists the same items in this order.
    let reuseGroups: [ReuseGroup]
    let duplicateGroups: [[VaultItem]]

    /// Logins in one vault account with the same password. The password itself stays out of it: the group is known
    /// by an opaque, stable ID (its lowest item ID), and nothing here is shown or kept beyond the report.
    struct ReuseGroup: Identifiable, Equatable {
        let id: String
        let items: [VaultItem]
        static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.items.map(\.watchtowerID) == b.items.map(\.watchtowerID) }
    }

    /// `twoFactor`: sites that offer one-time codes (2fa.directory), by domain, with their setup guide.
    init(items: [VaultItem], breaches: [String: Int]?, twoFactor: [String: URL] = [:]) {
        logins = items.filter(\.isWatchtowerLogin)
        var issues: [Issue: [VaultItem]] = [:]
        for item in logins {
            guard let pw = item.password else { continue }
            if let n = breaches?[item.watchtowerID], n > 0 { issues[.breached, default: []].append(item) }
            if Self.isWeak(pw) { issues[.weak, default: []].append(item) }
            if item.websites.contains(where: Self.isInsecure) { issues[.insecure, default: []].append(item) }
            if item.totp == nil, !item.hasPasskey, let host = item.host, Self.guide(for: host, in: twoFactor) != nil {
                issues[.twoFactor, default: []].append(item)
            }
        }
        let cards = items.filter { !$0.isDeleted && !$0.isArchived && $0.kind == .card }
        let expiring = cards.filter { $0.cardExpiry.map { $0 < Self.expiryHorizon } ?? false }
            .sorted { ($0.cardExpiry ?? .distantPast) < ($1.cardExpiry ?? .distantPast) }
        if !expiring.isEmpty { issues[.cardExpiring] = expiring }
        let old = logins.filter { $0.passwordSince.map { $0 < Self.oldPasswordDate } ?? false }
            .sorted { ($0.passwordSince ?? .distantPast) < ($1.passwordSince ?? .distantPast) }
        if !old.isEmpty { issues[.oldPassword] = old }
        duplicateGroups = Self.duplicateGroups(items)
        let duplicates = duplicateGroups.flatMap { $0 }
        if !duplicates.isEmpty { issues[.duplicate] = duplicates }
        reuseGroups = Self.reuseGroups(logins)
        let reused = reuseGroups.flatMap(\.items)
        if !reused.isEmpty { issues[.reused] = reused }
        self.issues = issues
    }

    /// Groups the logins that share a password within one account (as the sync counts reuse), biggest group first,
    /// each in name order. A group that is only copies of one login is left to Duplicate logins. One pass over the
    /// logins; the passwords are only dictionary keys here.
    static func reuseGroups(_ logins: [VaultItem]) -> [ReuseGroup] {
        var byPassword: [String: [VaultItem]] = [:]
        for item in logins {
            guard let pw = item.password, !pw.isEmpty else { continue }
            byPassword[item.accountId + "\u{1F}" + pw, default: []].append(item)
        }
        return byPassword.values.compactMap { group -> ReuseGroup? in
            guard group.count > 1 else { return nil }
            // One login saved more than once isn't reuse to fix here: Duplicate logins keeps one and trashes the rest.
            if let key = duplicateKey(group[0]), group.allSatisfy({ duplicateKey($0) == key }) { return nil }
            let sorted = group.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return ReuseGroup(id: group.map(\.watchtowerID).min()!, items: sorted)
        }
        .sorted { a, b in
            a.items.count != b.items.count ? a.items.count > b.items.count
                : a.items[0].name.localizedStandardCompare(b.items[0].name) == .orderedAscending
        }
    }

    /// Cards that expire before this are worth a word.
    static var expiryHorizon: Date { Calendar.current.date(byAdding: .day, value: 60, to: .now) ?? .now }
    static var oldPasswordDate: Date { Calendar.current.date(byAdding: .year, value: -3, to: .now) ?? .distantPast }

    /// Logins saved more than once: the same site and username in the same vault, newest first in each group.
    static func duplicateGroups(_ logins: [VaultItem]) -> [[VaultItem]] {
        let keyed = Dictionary(grouping: logins.filter(\.isDuplicateCandidate), by: duplicateKey)
        return keyed.compactMap { key, group in
            key == nil || group.count < 2 ? nil
                : group.sorted { a, b in
                    if a.revised == b.revised { return a.id < b.id }
                    return (a.revised ?? .distantPast) > (b.revised ?? .distantPast)
                }
        }
        .sorted { $0[0].name.localizedStandardCompare($1[0].name) == .orderedAscending }
    }

    /// The same login, in the same vault: its site (without www.) and username. Nil without both.
    static func duplicateKey(_ item: VaultItem) -> [String?]? {
        guard let host = item.host?.lowercased(), let user = item.username?.lowercased(), !user.isEmpty else { return nil }
        let site = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        guard !site.isEmpty else { return nil }
        return [item.accountId, item.organizationId, site, user]
    }

    var problemCount: Int { Set(issues.filter { !$0.key.isAdvisory }.values.flatMap { $0.map(\.watchtowerID) }).count }

    /// The same count as a report's `problemCount`, without building the report (its lists, cards, duplicate groups
    /// and password ages): the sidebar's badge asks for it on every redraw. The problems are the issues that aren't
    /// advisory (breached, reused, weak, insecure), counted once per item.
    static func countProblems(in items: [VaultItem], breaches: [String: Int]?) -> Int {
        var ids = Set<String>()
        var sharing: [VaultItem] = []
        for item in items where item.isWatchtowerLogin {
            guard let pw = item.password else { continue }
            if (breaches?[item.watchtowerID] ?? 0) > 0 || Self.isWeak(pw) || item.websites.contains(where: Self.isInsecure) {
                ids.insert(item.watchtowerID)
            }
            if item.reuseCount > 0 { sharing.append(item) } // all of them: a weak one's partner still counts
        }
        // Reuse as the report groups it (copies of one login don't count), over only the logins that share a password.
        for group in reuseGroups(sharing) { ids.formUnion(group.items.map(\.watchtowerID)) }
        return ids.count
    }

    /// The setup guide for a host or the domain it falls under.
    static func guide(for host: String, in directory: [String: URL]) -> URL? {
        var parts = host.lowercased().split(separator: ".")
        while parts.count >= 2 {
            if let url = directory[parts.joined(separator: ".")] { return url }
            parts.removeFirst()
        }
        return nil
    }

    /// Share of logins with no issues, 0…1.
    var score: Double { logins.isEmpty ? 1 : 1 - Double(problemCount) / Double(logins.count) }

    static func isWeak(_ pw: String) -> Bool {
        let classes = [pw.contains(where: \.isLowercase), pw.contains(where: \.isUppercase),
                       pw.contains(where: \.isNumber), pw.contains { !$0.isLetter && !$0.isNumber }].filter { $0 }.count
        return pw.count < 10 || (pw.count < 14 && classes < 3)
    }

    /// http:// on a public host (local and private-network addresses are fine).
    static func isInsecure(_ uri: String) -> Bool {
        guard let url = URL(string: uri), url.scheme?.lowercased() == "http", let host = url.host()?.lowercased() else { return false }
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".lan") || host.hasSuffix(".home.arpa")
            || host.hasSuffix(".internal") || !host.contains(".") { return false }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4 {
            switch (octets[0], octets[1]) {
            case (10, _), (127, _), (192, 168), (169, 254): return false
            case (172, 16...31): return false
            default: return true
            }
        }
        return true
    }
}

extension VaultItem {
    // Cipher IDs can repeat on different servers. Use the same identity in every report and lookup.
    var watchtowerID: String { accountId + "\u{1F}" + id }
    var isWatchtowerLogin: Bool { !isDeleted && kind == .login && password?.isEmpty == false }

    /// A code saved separately can be the very thing missing from a password
    /// login. Include it in comparisons without scoring it as a password.
    var isDuplicateCandidate: Bool {
        !isDeleted && !isArchived && kind == .login &&
            (password?.isEmpty == false || hasTOTP || totpSecret?.isEmpty == false ||
             hasUnreadableTOTP || hasPasskey || !passkeys.isEmpty)
    }

    /// The last day a card works (the end of its expiry month), if it has a month and year.
    var cardExpiry: Date? {
        guard kind == .card, let m = properties["expMonth"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }),
              var y = properties["expYear"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), (1...12).contains(m) else { return nil }
        if y < 100 { y += 2000 }
        let calendar = Calendar.current
        guard let first = calendar.date(from: DateComponents(year: y, month: m, day: 1)),
              let next = calendar.date(byAdding: .month, value: 1, to: first) else { return nil }
        return next.addingTimeInterval(-1)
    }

    var isCardExpired: Bool { cardExpiry.map { $0 < .now } ?? false }

    /// "Expired 03/2025" or "Expires 11/2026".
    var cardExpiryText: String? {
        guard let expiry = cardExpiry else { return nil }
        let date = expiry.formatted(.dateTime.month(.twoDigits).year())
        return expiry < .now ? String(localized: "Expired \(date)") : String(localized: "Expires \(date)")
    }

    /// When the current password was set: the server's record, else when the one before it was replaced, else
    /// when the item was made.
    var passwordSince: Date? {
        guard password != nil else { return nil }
        return passwordRevised ?? passwordHistory.compactMap(\.date).max() ?? created
    }

    /// The worst thing Watchtower would say about this login's password, for a mark in the item list.
    func passwordIssue(breaches: [String: Int]?) -> WatchtowerReport.Issue? {
        guard kind == .login, !isDeleted, let pw = password, !pw.isEmpty else { return nil }
        if let n = breaches?[watchtowerID], n > 0 { return .breached }
        if reuseCount > 0 { return .reused }
        if WatchtowerReport.isWeak(pw) { return .weak }
        if let uri, WatchtowerReport.isInsecure(uri) { return .insecure }
        return nil
    }
}

/// One check for the currently displayed vault selection. Only counts and a date survive completion.
@MainActor @Observable
final class WatchtowerBreachCheck {
    private(set) var counts: [String: Int]?
    private(set) var checkedAt: Date?
    private var current: Task<Void, Never>?
    var isChecking: Bool { current != nil }

    func reset() {
        current?.cancel()
        current = nil
        counts = nil
        checkedAt = nil
    }

    /// Keep completed results across unrelated syncs, but never mark new or edited logins as checked.
    func itemsChanged(from previous: [VaultItem], to updated: [VaultItem]) {
        guard isChecking || counts != nil else { return }
        if Self.passwords(in: previous) != Self.passwords(in: updated) { reset() }
    }

    private static func passwords(in items: [VaultItem]) -> [String: String] {
        var result = [String: String]()
        for item in items where item.isWatchtowerLogin { result[item.watchtowerID] = item.password }
        return result
    }

    /// Take the selection synchronously at the click. A late reply must not replace a newer check.
    @discardableResult
    func start(in items: [VaultItem], lookup: @escaping (Set<String>) async throws -> [String: Int],
               onFailure: @escaping () -> Void) -> Task<Void, Never>? {
        guard current == nil else { return nil }
        let passwords = Self.passwords(in: items)
        guard !passwords.isEmpty else { return nil }
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                let hits = try await lookup(Set(passwords.values))
                guard !Task.isCancelled, let self else { return }
                counts = passwords.mapValues { hits[$0] ?? 0 }
                checkedAt = .now
                current = nil
            } catch {
                guard !Task.isCancelled, let self else { return }
                current = nil
                onFailure()
            }
        }
        current = task
        return task
    }

    #if DEBUG
    func preview(_ values: [String: Int]) {
        reset()
        counts = values
    }
    #endif
}

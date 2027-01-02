import Foundation
import SSHAgent

/// Per-unlock picker IDs and a single, short-lived approval. Neither stores decrypted card fields.
@MainActor
final class BrowserCards {
    private struct Reference: Hashable {
        let account: String
        let item: String
        let revision: Date?
        let propertiesHash: Int

        init(_ item: VaultItem) {
            account = item.accountId
            self.item = item.id
            revision = item.revised
            // Also invalidate when a sync changes fields without a revision date.
            propertiesHash = item.properties.hashValue
        }
    }

    private struct Checkout: Equatable {
        let browser: String
        let origin: String
        let tab: Int
        let nonce: UUID

        init?(_ request: CLIRequest, browser: String) {
            guard let raw = request.url, let url = URL(string: raw, encodingInvalidCharacters: false),
                  url.scheme == "https", let host = url.host(), !host.isEmpty,
                  (1...65535).contains(url.port ?? 443),
                  raw == "https://" + host + (url.port.map { ":\($0)" } ?? ""),
                  let parts = request.checkout?.split(separator: ":", maxSplits: 1),
                  parts.count == 2, let tab = Int(parts[0]), let nonce = UUID(uuidString: String(parts[1])) else { return nil }
            self.browser = browser
            origin = raw
            self.tab = tab
            self.nonce = nonce
        }
    }

    /// The instance also identifies an in-flight approval. A new choice supersedes an older prompt.
    private final class Selection {
        let page: Checkout
        let id: String
        var codeUntil: ContinuousClock.Instant?

        init(page: Checkout, id: String) {
            self.page = page
            self.id = id
        }
    }

    private var ids: [Reference: String] = [:]
    private var selection: Selection?
    private let now: () -> ContinuousClock.Instant

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) { self.now = now }

    func reset(account: String? = nil) {
        guard let account else {
            ids.removeAll()
            selection = nil
            return
        }
        ids = ids.filter { $0.key.account != account }
        if let selection, !ids.values.contains(selection.id) { self.selection = nil }
    }

    private static let unavailable = CLIResponse.failure("Choose a card again.", code: "card_unavailable")
    private static let changed = CLIResponse.failure("The checkout changed.", code: "card_changed")

    /// The bridge supplies the current unlocked items and performs the actual one-off owner authentication.
    func handle(_ request: CLIRequest, browser: String, items: () -> [VaultItem],
                approve: (String) async -> Bool, copy: (String, String) -> Void) async -> CLIResponse {
        guard let page = Checkout(request, browser: browser) else {
            return .failure("Cards require an HTTPS checkout.", code: "card_https")
        }
        if let old = selection?.page, old.browser == browser, old.tab == page.tab, old != page {
            selection = nil
        }
        if request.command == .cards {
            var current: [Reference: String] = [:]
            var reply = CLIResponse(ok: true)
            reply.cards = items().compactMap { item in
                guard let card = PaymentCard(item) else { return nil }
                let ref = Reference(item)
                let id = ids[ref] ?? UUID().uuidString
                current[ref] = id
                return card.summary(id)
            }
            ids = current
            return reply
        }

        let previous = selection
        selection = nil
        guard let id = request.query else { return Self.unavailable }
        func selectedItem() -> VaultItem? {
            items().first { $0.kind == .card && !$0.isDeleted && !$0.isArchived && ids[Reference($0)] == id }
        }
        guard let selected = selectedItem(), let summary = PaymentCard(selected)?.summary(id) else { return Self.unavailable }
        guard !selected.reprompt else {
            return .failure("Verify your master password in Triwarden to use this card.", code: "card_reprompt")
        }
        let name = (summary.brand.nilIfEmpty ?? String(localized: "Card")) + " •••• " + summary.last4
        let action: String
        let label: String
        switch request.command {
        case .fillCard:
            label = ""
            action = summary.hasCode
                ? String(localized: "fill \(name) on \(page.origin) and let you fill or copy its security code once in the next 60 seconds")
                : String(localized: "fill “\(name)” on \(page.origin)")
        case .fillCardCode where summary.hasCode:
            label = ""
            action = String(localized: "fill the security code for \(name) on \(page.origin)")
        case .copyCard:
            switch request.field {
            case "number": label = String(localized: "Card number")
            case "expiry" where summary.hasExpiry: label = String(localized: "Expiry date")
            case "cvv" where summary.hasCode: label = String(localized: "Security code")
            default: return Self.unavailable
            }
            let source = name + " · " + page.origin
            action = String(localized: "copy \(label) of “\(source)”")
        default: return Self.unavailable
        }

        let choice = Selection(page: page, id: id)
        selection = choice
        defer { if selection === choice, choice.codeUntil == nil { selection = nil } }
        let wantsCode = request.command == .fillCardCode || (request.command == .copyCard && request.field == "cvv")
        let covered = wantsCode && previous?.page == page && previous?.id == id
            && previous?.codeUntil.map { now() < $0 } == true
        if !covered {
            guard await approve(action) else { return .failure("Not approved.", code: "card_denied") }
        }
        // An account may lock, sync, or disappear while the system sheet is up.
        guard selection === choice else { return Self.changed }
        guard let fresh = selectedItem(), !fresh.reprompt, let card = PaymentCard(fresh) else { return Self.unavailable }
        if request.command == .fillCard {
            if summary.hasCode { choice.codeUntil = now().advanced(by: .seconds(60)) }
            var reply = CLIResponse(ok: true)
            reply.card = card.data
            return reply
        }
        if request.command == .fillCardCode, let code = card.code { return .success(code) }
        guard request.command == .copyCard else { return Self.unavailable }
        switch request.field {
        case "number": copy(card.data.number, label)
        case "expiry":
            guard let expiry = card.expiry else { return Self.unavailable }
            copy(expiry, label)
        case "cvv":
            guard let code = card.code else { return Self.unavailable }
            copy(code, label)
        default: return Self.unavailable
        }
        return CLIResponse(ok: true)
    }
}

/// A temporary view of the Bitwarden card properties. Keep the code out of the fill payload by construction.
private struct PaymentCard {
    let data: CLIResponse.CardData
    let code: String?
    let brand: String
    let expired: Bool
    var expiry: String? {
        guard let month = data.expMonth, let year = data.expYear else { return nil }
        return month + "/" + year.suffix(2)
    }

    init?(_ item: VaultItem) {
        guard item.kind == .card, !item.isDeleted, !item.isArchived else { return nil }
        func field(_ key: String) -> String? { item.properties[key]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
        func digits(_ s: String) -> Bool { s.utf8.allSatisfy { (48...57).contains($0) } }
        guard let number = field("number")?.filter({ !$0.isWhitespace && $0 != "-" }),
              (12...19).contains(number.count), digits(number) else { return nil }
        let month = field("expMonth").flatMap(Int.init).flatMap { (1...12).contains($0) ? String(format: "%02d", $0) : nil }
        let year = field("expYear").flatMap { raw -> String? in
            guard digits(raw), raw.count == 2 || raw.count == 4 else { return nil }
            return raw.count == 2 ? "20" + raw : raw
        }
        data = .init(number: number, cardholderName: field("cardholderName"), expMonth: month, expYear: year)
        code = field("code").flatMap { (3...4).contains($0.count) && digits($0) ? $0 : nil }
        brand = Self.brand(field("brand"), number: number)
        if let month = month.flatMap(Int.init), let year = year.flatMap(Int.init) {
            let calendar = Calendar(identifier: .gregorian)
            let now = Date.now
            expired = (year, month) < (calendar.component(.year, from: now), calendar.component(.month, from: now))
        } else {
            expired = false
        }
    }

    func summary(_ id: String) -> CLIResponse.CardSummary {
        .init(id: id, brand: brand, last4: String(data.number.suffix(4)), expired: expired,
              hasCode: code != nil, hasExpiry: expiry != nil)
    }

    /// Never echo a free-form brand from an import. Prefer a recognized saved network, then infer locally.
    private static func brand(_ saved: String?, number: String) -> String {
        let known = ["Visa", "Mastercard", "Amex", "Discover", "JCB", "UnionPay", "Diners Club", "Maestro"]
        if let saved, let network = known.first(where: { $0.caseInsensitiveCompare(saved) == .orderedSame }) { return network }
        switch Int(number.prefix(4)) ?? 0 {
        case 4000...4999: return "Visa"
        case 5100...5599, 2221...2720: return "Mastercard"
        case 3400...3499, 3700...3799: return "Amex"
        case 6011, 6440...6499, 6500...6599: return "Discover"
        case 3528...3589: return "JCB"
        case 6200...6299: return "UnionPay"
        case 3000...3059, 3600...3699, 3800...3999: return "Diners Club"
        case 5018, 5020, 5038, 5893, 6304, 6759, 6761...6763: return "Maestro"
        default: return ""
        }
    }
}

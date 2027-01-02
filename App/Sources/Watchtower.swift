import SwiftUI
import VaultwardenAPI

struct WatchtowerView: View {
    @Environment(AppModel.self) private var model
    var onOpen: (VaultItem) -> Void
    @State private var directory: [String: URL] = [:]
    @State private var allClear = 0
    /// The row pointed out by an item's "Show in Watchtower".
    @State private var highlighted: String?
    /// Every reused-password group, not just the first few.
    @State private var showAllReuse = false
    /// The reused-password group picking logins to move to Trash, and what's picked in it.
    @State private var selectingGroup: String?
    @State private var selection: Set<VaultItem.Reference> = []
    @State private var reportCache = WatchtowerReportCache()
    @State private var review: DuplicateReview?

    var body: some View {
        let report = reportCache.report(items: model.vaultItems, breaches: model.breachCounts, twoFactor: directory)
        let pieces = pieces(report)
        ScrollViewReader { proxy in
        ScrollView {
            // One lazy column of rows, drawn as cards: a large vault lists hundreds of logins here, and only the rows
            // on screen are built. (Cards as nested stacks built every row up front, and redrew them all on any change.)
            LazyVStack(alignment: .leading, spacing: 0) {
                WatchtowerHeader(score: report.score, problems: report.problemCount, logins: report.logins.count)
                ForEach(pieces) { piece in
                    pieceView(piece)
                        .watchtowerCardPart(piece.part, highlighted: highlighted == piece.id)
                        .padding(.top, piece.part.opensCard ? 20 : 0)
                        .id(piece.id)
                }
                if let filter = model.watchtowerIssueFilter {
                    HStack {
                        Text(filter.title).font(.headline)
                        Spacer()
                        Button("Show All") { model.watchtowerIssueFilter = nil }
                    }
                    .padding(.top, 20)
                    if report.issues[filter, default: []].isEmpty {
                        Text(filter == .breached && model.breachCounts == nil ? "Run Checks to check for breached passwords."
                             : filter == .reused ? "No reused passwords. Every login has its own." : "No issues found.")
                            .foregroundStyle(.secondary)
                            .padding(.top, 20)
                    }
                }
                if report.issues.isEmpty && model.watchtowerIssueFilter == nil {
                    ContentUnavailableView {
                        Label("Looking good", systemImage: "checkmark.shield")
                            .symbolEffect(.bounce.up, options: .speed(0.9), value: allClear)
                    } description: {
                        Text(model.breachCounts == nil
                                               ? "No weak, reused or unsecured passwords. Check for breaches to be sure."
                                               : "No issues found.")
                    }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                        .onAppear { allClear += 1 }
                }
            }
            .padding(.horizontal, 24).padding(.bottom, 24) // from the top, like the vault page's search row
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
            .animation(.spring(duration: 0.45, bounce: 0.2), value: report.problemCount)
            .animation(.snappy(duration: 0.3), value: report.reuseGroups)
            .animation(.snappy(duration: 0.3), value: model.reuseKeepers)
        }
        .thinScroller() // the app's slim scroller, not the system's wide track
        .sheet(item: $review) { pair in
            DuplicateReviewSheet(review: pair)
        }
        .onChange(of: model.vaultGeneration) { review = nil }
        .task { directory = await TwoFactorDirectory.load() }
        // Opened from an item's Watchtower row: to its issue, highlighted for a moment.
        .onChange(of: model.watchtowerFocus, initial: true) { _, id in
            guard let id, let item = model.vaultItems.first(where: { $0.watchtowerID == id }) else { return }
            model.watchtowerFocus = nil
            let listed = { (issue: WatchtowerReport.Issue) in report.issues[issue]?.contains(where: { $0.watchtowerID == id }) == true }
            let issue = item.passwordIssue(breaches: model.breachCounts).flatMap { listed($0) ? $0 : nil }
                ?? WatchtowerReport.Issue.allCases.first(where: listed)
            guard let issue else { return }
            if issue == .reused { showAllReuse = true } // its group may be past the first few
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250)) // after the page has laid out
                withAnimation(.smooth(duration: 0.45)) { proxy.scrollTo(WatchtowerRowID.row(issue, id), anchor: .center) }
                withAnimation(.easeOut(duration: 0.2)) { highlighted = WatchtowerRowID.row(issue, id) }
                try? await Task.sleep(for: .seconds(1.8))
                withAnimation(.easeOut(duration: 0.6)) { highlighted = nil }
            }
        }
        }
    }

    // MARK: The page as rows

    /// One row of the page and where it sits in its card.
    struct Piece: Identifiable {
        enum Kind {
            case issueHeader(WatchtowerReport.Issue, count: Int)
            case issueRow(WatchtowerReport.Issue, VaultItem, duplicates: [VaultItem] = [])
            case reuseHeader(count: Int)
            case followUpHeader
            case followUp(VaultItem)
            case groupHeader(WatchtowerReport.ReuseGroup, keeper: String?)
            case groupRow(VaultItem, WatchtowerReport.ReuseGroup, keeper: String?)
            case showAllGroups(Int)
        }
        let id: String
        let kind: Kind
        var part = WatchtowerCardPart.middle
    }

    /// Every card's rows in page order, each card's first and last marked so the rows draw as one card.
    private func pieces(_ report: WatchtowerReport) -> [Piece] {
        var all: [Piece] = []
        func card(_ rows: [Piece]) {
            guard !rows.isEmpty else { return }
            var rows = rows
            if rows.count == 1 { rows[0].part = .single } else { rows[0].part = .top; rows[rows.count - 1].part = .bottom }
            all += rows
        }
        let filter = model.watchtowerIssueFilter
        for issue in WatchtowerReport.Issue.allCases where filter == nil || issue == filter {
            if issue == .reused, !report.reuseGroups.isEmpty || !model.reuseFollowUps.isEmpty {
                card(reusedPieces(report.reuseGroups))
            } else if let items = report.issues[issue], !items.isEmpty {
                var rows = [Piece(id: "header-\(issue)", kind: .issueHeader(issue, count: items.count))]
                if issue == .duplicate {
                    for group in report.duplicateGroups {
                        rows += group.map { Piece(id: WatchtowerRowID.row(issue, $0.watchtowerID),
                                                  kind: .issueRow(issue, $0, duplicates: group)) }
                    }
                } else {
                    rows += items.map { Piece(id: WatchtowerRowID.row(issue, $0.watchtowerID), kind: .issueRow(issue, $0)) }
                }
                card(rows)
            }
        }
        return all
    }

    /// Groups shown before "Show All"; a large vault can have dozens.
    static let firstReuseGroups = 8

    private func reusedPieces(_ groups: [WatchtowerReport.ReuseGroup]) -> [Piece] {
        let shown = showAllReuse ? groups : Array(groups.prefix(Self.firstReuseGroups))
        var rows = [Piece(id: "header-reused", kind: .reuseHeader(count: groups.reduce(0) { $0 + $1.items.count }))]
        // Logins given a new password from here that have since left their group: their site still has the old one.
        let reused = Set(groups.flatMap { $0.items.map(\.watchtowerID) })
        let live = Dictionary(model.vaultItems.lazy.filter { !$0.isDeleted }.map { ($0.watchtowerID, $0) }, uniquingKeysWith: { a, _ in a })
        let pending = model.reuseFollowUps.compactMap { live[$0] }.filter { !reused.contains($0.watchtowerID) }
        if !pending.isEmpty {
            rows.append(Piece(id: "followups", kind: .followUpHeader))
            rows += pending.map { Piece(id: "followup-\($0.watchtowerID)", kind: .followUp($0)) }
        }
        for group in shown {
            let keeper = group.items.first { model.reuseKeepers.contains($0.watchtowerID) }?.watchtowerID
            rows.append(Piece(id: "group-\(group.id)", kind: .groupHeader(group, keeper: keeper)))
            rows += group.items.map { Piece(id: WatchtowerRowID.row(.reused, $0.watchtowerID), kind: .groupRow($0, group, keeper: keeper)) }
        }
        if groups.count > shown.count { rows.append(Piece(id: "show-all-groups", kind: .showAllGroups(groups.count))) }
        return rows
    }

    @ViewBuilder private func pieceView(_ piece: Piece) -> some View {
        switch piece.kind {
        case .issueHeader(let issue, let count):
            WatchtowerCardHeader(issue: issue, count: count, advice: Text(issue.advice))
        case .issueRow(let issue, let item, let duplicates):
            WatchtowerIssueRow(issue: issue, item: item,
                               guide: issue == .twoFactor ? item.host.flatMap { WatchtowerReport.guide(for: $0, in: directory) } : nil,
                               onOpen: onOpen, duplicates: duplicates) { other in
                guard let session = model.session(for: item.accountId),
                      let pair = DuplicateReview(item, other, generation: model.vaultGeneration, session: session),
                      pair.current(in: model.vaultItems) else { model.selectionChanged(); return }
                review = pair
            }
        case .reuseHeader(let count):
            WatchtowerCardHeader(issue: .reused, count: count,
                                 advice: Text(count == 0 ? "No reused passwords left. Put the new ones on each site below."
                                              : "One leak exposes every site that shares a password. In each group, keep one and give the others new passwords."))
        case .followUpHeader:
            VStack(alignment: .leading, spacing: 0) {
                Divider()
                VStack(alignment: .leading, spacing: 1) {
                    Text("Finish on each site").font(.system(size: 12, weight: .semibold))
                    Text("Saved here with a new password. Change it on the site too, then mark it done.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 6)
            }
        case .followUp(let item):
            WatchtowerFollowUpRow(item: item)
        case .groupHeader(let group, let keeper):
            WatchtowerReuseGroupHeader(group: group, keeperChosen: keeper != nil,
                                       selecting: selectingGroup == group.id, selection: $selection,
                                       onSelect: { selectingGroup = group.id; selection = [] },
                                       onDone: { selectingGroup = nil; selection = [] })
        case .groupRow(let item, let group, let keeper):
            WatchtowerReuseRow(item: item, group: group, keeper: keeper,
                               selecting: selectingGroup == group.id,
                               selected: Binding(get: { selection.contains(item.reference) },
                                                 set: { on in if on { selection.insert(item.reference) } else { selection.remove(item.reference) } }),
                               onOpen: onOpen)
        case .showAllGroups(let count):
            VStack(spacing: 0) {
                Divider()
                Button("Show All \(count) Groups") { withAnimation(.snappy(duration: 0.3)) { showAllReuse = true } }
                    .buttonStyle(.borderless).font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 16).frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            }
        }
    }
}

/// Keeps the last report while the vault, breach results and 2FA list are unchanged, so redraws for a highlight,
/// a selection or the score's sweep don't redo every check. The vault's array is usually the same storage between
/// redraws, which makes the comparison immediate.
final class WatchtowerReportCache {
    private var key: (items: [VaultItem], breaches: [String: Int]?, twoFactor: [String: URL])?
    private var last: WatchtowerReport?

    func report(items: [VaultItem], breaches: [String: Int]?, twoFactor: [String: URL]) -> WatchtowerReport {
        if let key, let last, key.breaches == breaches, key.twoFactor.count == twoFactor.count,
           key.twoFactor == twoFactor, key.items == items {
            return last
        }
        let report = WatchtowerReport(items: items, breaches: breaches, twoFactor: twoFactor)
        key = (items, breaches, twoFactor)
        last = report
        return report
    }
}

/// Scroll and highlight targets: an item's row under one issue.
enum WatchtowerRowID {
    static func row(_ issue: WatchtowerReport.Issue, _ itemID: String) -> String { "\(issue)-\(itemID)" }
}

/// Where a row sits in its card: the card's corners and edge are drawn around its rows together.
enum WatchtowerCardPart {
    case top, middle, bottom, single
    var opensCard: Bool { self == .top || self == .single }
    var closesCard: Bool { self == .bottom || self == .single }
}

extension View {
    /// Draws this row as its part of a card: panel fill (tinted while pointed out), the card's edge, rounded at the
    /// card's top and bottom only.
    func watchtowerCardPart(_ part: WatchtowerCardPart, highlighted: Bool = false) -> some View {
        let radius: CGFloat = 16
        let top = part.opensCard ? radius : 0, bottom = part.closesCard ? radius : 0
        let shape = UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom,
                                           bottomTrailingRadius: bottom, topTrailingRadius: top, style: .continuous)
        // The highlight is part of the fill, so a highlighted first or last row keeps the card's corners.
        return background {
            ZStack {
                shape.fill(Color.panelStrong)
                shape.fill(Color.primary.opacity(highlighted ? 0.07 : 0))
            }
        }
        // The edge runs past a row's open sides and is cut off there, so stacked rows show one continuous outline.
        .overlay {
            Color.clear
                .overlay {
                    shape.strokeBorder(Color.panelEdge)
                        .padding(.top, part.opensCard ? 0 : -2)
                        .padding(.bottom, part.closesCard ? 0 : -2)
                }
                .clipped()
                .allowsHitTesting(false)
        }
    }
}

/// The score ring, the count and the breach check. Keeps its own sweep so the page's rows aren't redrawn with it.
private struct WatchtowerHeader: View {
    @Environment(AppModel.self) private var model
    let score: Double
    let problems: Int
    let logins: Int
    /// The score as drawn: it sweeps up from 0 when the page opens, then follows the real one.
    @State private var animatedScore: Double?

    var body: some View {
        let shownScore = Motion.plays ? animatedScore ?? 0 : score
        HStack(spacing: 22) {
            ZStack {
                Circle().stroke(.quaternary, lineWidth: 9)
                Circle().trim(from: 0, to: shownScore)
                    .stroke(shownScore > 0.9 ? Color.green : shownScore > 0.7 ? Color.orange : Color.red,
                            style: StrokeStyle(lineWidth: 9, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 0) {
                    CountingNumber(value: shownScore * 100).font(.system(size: 28, weight: .bold, design: .rounded))
                    Text("score").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 96, height: 96)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("score"))
            .accessibilityValue(Text(verbatim: "\(Int((score * 100).rounded()))"))

            VStack(alignment: .leading, spacing: 6) {
                Text("Watchtower").font(.system(size: 24, weight: .bold))
                Text(verbatim: model.watchtowerScopeTitle)
                    .font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("watchtowerScope")
                Text("\(problems) of \(logins) logins need attention.")
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button {
                        model.checkBreaches()
                    } label: {
                        HStack(spacing: 6) {
                            if model.breachCheck.isChecking { ProgressView().controlSize(.small) }
                            Text(model.breachCounts == nil ? "Check for breaches" : "Check again")
                        }
                    }
                    .buttonStyle(.appPrimarySmall)
                    .disabled(model.breachCheck.isChecking || logins == 0)
                    if let checked = model.breachCheck.checkedAt {
                        Text("Checked \(checked, format: .relative(presentation: .named))").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 4)
                Text("Sends only the first 5 characters of each password's SHA-1 hash to Have I Been Pwned. Passwords never leave this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.panelStrong, in: .rect(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.panelEdge))
        .onAppear {
            // The ring sweeps up to the score and the number counts with it.
            guard Motion.plays else { return } // renders and self-tests draw the real score, with nothing in flight
            animatedScore = 0
            withAnimation(.spring(duration: 1.1, bounce: 0.1).delay(0.15)) { animatedScore = score }
        }
        .onChange(of: score) { _, new in
            guard Motion.plays else { return }
            withAnimation(.spring(duration: 0.7, bounce: 0.15)) { animatedScore = new }
        }
    }
}

/// A card's title row: the issue, how many, and what to do about it.
private struct WatchtowerCardHeader: View {
    let issue: WatchtowerReport.Issue
    let count: Int
    let advice: Text

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: issue.symbol).foregroundStyle(issue.tint).font(.system(size: 15, weight: .semibold))
                Text(issue.title).font(.system(size: 15, weight: .semibold))
                if count > 0 {
                    Text(verbatim: "\(count)").font(.system(size: 12, weight: .semibold)).monospacedDigit()
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(issue.tint.opacity(0.15), in: .capsule)
                }
                Spacer()
            }
            .padding(.horizontal, 16).padding(.top, 14)
            advice.font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 10)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One login under an issue, with the fix that suits it.
private struct WatchtowerIssueRow: View {
    @Environment(AppModel.self) private var model
    let issue: WatchtowerReport.Issue
    let item: VaultItem
    /// The site's two-step setup guide, for `.twoFactor`.
    let guide: URL?
    var onOpen: (VaultItem) -> Void
    let duplicates: [VaultItem]
    let compare: (VaultItem) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider().padding(.leading, 16)
            HStack(spacing: 12) {
                ItemIcon(item: item, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(verbatim: detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if issue == .twoFactor, let guide {
                    Button("How to Turn On") { NSWorkspace.shared.open(guide) }
                        .buttonStyle(.appSecondarySmall)
                    Button("Add Code") { model.guarded(item) { model.beginEditing(EditRequest(mode: .edit(item))) } }
                        .buttonStyle(.appSecondarySmall)
                } else if issue == .cardExpiring {
                    Button("Update Card") { model.guarded(item) { model.beginEditing(EditRequest(mode: .edit(item))) } }
                        .buttonStyle(.appSecondarySmall)
                } else if issue == .duplicate {
                    if duplicates.count == 2, let other = duplicates.first(where: { $0.reference != item.reference }) {
                        Button("Compare") { compare(other) }
                            .buttonStyle(.appSecondarySmall)
                            .accessibilityIdentifier("compareDuplicate")
                    } else {
                        Menu("Compare") {
                            ForEach(Array(duplicates.enumerated()), id: \.offset) { index, other in
                                if other.reference != item.reference {
                                    let date = other.revised?.formatted(date: .abbreviated, time: .shortened)
                                    let label = [other.name, other.folderName, date, String(localized: "Item \(index + 1)")]
                                    Button(label.compactMap { $0 }.joined(separator: " · ")) { compare(other) }
                                }
                            }
                        }
                        .menuStyle(.button).buttonStyle(.appSecondarySmall)
                        .accessibilityIdentifier("compareDuplicate")
                    }
                } else if let host = item.host, !host.isEmpty, [.breached, .reused, .weak, .oldPassword].contains(issue) {
                    // Change it where it lives, then save the new one here.
                    ChangeOnSiteButton(host: host)
                    Button { model.guarded(item) { model.beginEditing(EditRequest(mode: .edit(item))) } } label: {
                        Image(systemName: "pencil").accessibilityLabel(Text("Edit"))
                    }
                    .buttonStyle(.borderless)
                    .help(Text("Edit the item to save the new password"))
                } else {
                    Button("Change Password") { model.guarded(item) { model.beginEditing(EditRequest(mode: .edit(item))) } }
                        .buttonStyle(.appSecondarySmall)
                }
                Button { onOpen(item) } label: { Image(systemName: "arrow.right.circle").accessibilityLabel(Text("Open item")) }
                    .buttonStyle(.borderless)
                    .help(Text("Show item"))
            }
            .padding(.horizontal, 16).frame(minHeight: 48)
        }
    }

    private var detail: String {
        switch issue {
        case .breached: String(localized: "Seen \(model.breachCounts?[item.watchtowerID] ?? 0) times")
        case .reused: String(AttributedString(localized: "Shared with ^[\(item.reuseCount) other item](inflect: true)").characters)
        case .weak: [item.username, item.host].compactMap { $0 }.joined(separator: " · ")
        case .insecure: item.uri ?? ""
        case .twoFactor: [item.username, item.host].compactMap { $0 }.joined(separator: " · ")
        case .cardExpiring:
            [item.username, item.cardExpiryText].compactMap { $0 }.joined(separator: " · ")
        case .duplicate:
            [item.username, item.host, item.revised.map { String(localized: "edited \($0.formatted(.relative(presentation: .named)))") }]
                .compactMap { $0 }.joined(separator: " · ")
        case .oldPassword:
            [item.host, item.passwordSince.map { String(localized: "set \($0.formatted(.relative(presentation: .named)))") }]
                .compactMap { $0 }.joined(separator: " · ")
        }
    }
}

/// Who a login is: its name, then its username and site. Never the password.
private struct WatchtowerItemText: View {
    let item: VaultItem

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(item.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Text(verbatim: [item.username, item.host, item.isArchived ? String(localized: "Archived") : nil]
                .compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · "))
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

/// A login given a new password from Reused passwords, still to be changed on its site.
private struct WatchtowerFollowUpRow: View {
    @Environment(AppModel.self) private var model
    let item: VaultItem

    var body: some View {
        HStack(spacing: 12) {
            ItemIcon(item: item, size: 28)
            WatchtowerItemText(item: item)
            Spacer(minLength: 8)
            if let host = item.host, !host.isEmpty { ChangeOnSiteButton(host: host) }
            Button("Done") { withAnimation(.snappy(duration: 0.3)) { model.reuseFollowUps.removeAll { $0 == item.watchtowerID } } }
                .buttonStyle(.appSecondarySmall)
                .help(Text("The site has the new password"))
        }
        .padding(.horizontal, 16).frame(minHeight: 48)
    }
}

/// Reused passwords as a guided cleanup. Each group is the logins sharing one password: pick the one that keeps it,
/// then give the others new passwords (here, then on their sites). The shared password is never shown, and nothing
/// changes a password without its editor: the only bulk action is moving picked logins to Trash, after asking.
private struct WatchtowerReuseGroupHeader: View {
    @Environment(AppModel.self) private var model
    let group: WatchtowerReport.ReuseGroup
    let keeperChosen: Bool
    let selecting: Bool
    @Binding var selection: Set<VaultItem.Reference>
    var onSelect: () -> Void
    var onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            HStack(spacing: 6) {
                Text("\(group.items.count) logins share a password").font(.system(size: 12, weight: .semibold))
                Text(keeperChosen ? "Change the other \(group.items.count - 1)" : "Pick the one to keep")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if selecting {
                    Button("Cancel") { onDone() }
                        .buttonStyle(.borderless).font(.system(size: 12))
                    Button("Move \(selection.count) to Trash…") {
                        model.confirmBulk(.trash, Array(selection)) { onDone() }
                    }
                    .buttonStyle(.appSecondarySmall)
                    .disabled(selection.isEmpty)
                } else {
                    Button("Select") { onSelect() }
                        .buttonStyle(.borderless).font(.system(size: 12)).foregroundStyle(.secondary)
                        .help(Text("Pick logins in this group you no longer need, to move to Trash"))
                }
            }
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 6)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reuseGroup")
    }
}

/// One login in a reused-password group.
private struct WatchtowerReuseRow: View {
    @Environment(AppModel.self) private var model
    let item: VaultItem
    let group: WatchtowerReport.ReuseGroup
    /// The login keeping the password, once picked.
    let keeper: String?
    let selecting: Bool
    @Binding var selected: Bool
    var onOpen: (VaultItem) -> Void

    var body: some View {
        let isKeeper = item.watchtowerID == keeper
        HStack(spacing: 12) {
            if selecting {
                Toggle(isOn: $selected) { Text(item.name) }
                    .toggleStyle(.checkbox).labelsHidden()
                    .disabled(isKeeper)
                    .help(isKeeper ? Text("You're keeping this one") : Text(verbatim: ""))
            }
            ItemIcon(item: item, size: 28)
            WatchtowerItemText(item: item)
            Spacer(minLength: 8)
            if !selecting {
                if isKeeper {
                    keepingBadge
                } else if keeper == nil {
                    Button("Keep This One") { model.keepReused(item, group: group.items) }
                        .buttonStyle(.appSecondarySmall)
                        .help(Text("This login keeps the password; the others get new ones"))
                } else {
                    if let host = item.host, !host.isEmpty { ChangeOnSiteButton(host: host) }
                    Button("New Password") { model.newPasswordForReused(item) }
                        .buttonStyle(.appSecondarySmall)
                        .help(Text("Make a new password with the generator and save it here"))
                }
                ActionMenu(entries: menu(isKeeper: isKeeper)) {
                    Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold))
                        .frame(width: 24, height: 24).contentShape(.rect)
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel(Text("More"))
            }
        }
        .padding(.horizontal, 16).frame(minHeight: 48)
    }

    /// The kept login's quiet mark: a monochrome outlined badge, like Access history's outcomes.
    private var keepingBadge: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: "checkmark").font(.system(size: 9, weight: .semibold)).accessibilityHidden(true)
            Text("Keeping").font(.system(size: 10, weight: .medium)).lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .overlay { Capsule(style: .continuous).strokeBorder(.primary.opacity(0.12), lineWidth: 1) }
        .fixedSize()
    }

    private func menu(isKeeper: Bool) -> [ActionMenuEntry] {
        var entries = [ActionMenuEntry(title: String(localized: "Show item"), symbol: "arrow.right.circle") { onOpen(item) }]
        if let username = item.username, !username.isEmpty {
            entries.append(ActionMenuEntry(title: String(localized: "Copy Username"), symbol: "person") { model.copyPlain(username) })
        }
        if !isKeeper {
            entries.append(ActionMenuEntry(title: String(localized: "Keep This One"), symbol: "checkmark", separatorBefore: true) {
                model.keepReused(item, group: group.items)
            })
            entries.append(ActionMenuEntry(title: String(localized: "New Password"), symbol: "dice") { model.newPasswordForReused(item) })
        }
        entries.append(ActionMenuEntry(title: String(localized: "Move to Trash…"), symbol: "trash", destructive: true, separatorBefore: true) {
            model.confirmTrash(item)
        })
        return entries
    }
}

/// The page where a site lets you change your password: its `/.well-known/change-password` (RFC 8615, as Safari
/// and Bitwarden use) when the site really has one, else the site itself. A site that answers 200 for any path
/// would fake support, so a path that can't exist is tried too. Only the site is asked, and results are kept for
/// the session.
enum ChangePasswordLink {
    @MainActor private static var known: [String: URL] = [:]

    @MainActor static func url(for host: String) async -> URL? {
        let host = host.lowercased()
        if let url = known[host] { return url }
        guard let site = URL(string: "https://\(host)"),
              let wellKnown = URL(string: "https://\(host)/.well-known/change-password"),
              let bogus = URL(string: "https://\(host)/.well-known/resource-that-should-not-exist-whose-status-code-should-not-be-200")
        else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 6
        let session = URLSession(configuration: configuration)
        // HEAD first; sites that refuse it (405, 501) get a GET. Returns the status and where it ended up.
        func status(_ url: URL) async -> (code: Int, landed: URL?) {
            for method in ["HEAD", "GET"] {
                var request = URLRequest(url: url)
                request.httpMethod = method
                guard let (_, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else { return (0, nil) }
                if method == "HEAD", [405, 501].contains(http.statusCode) { continue }
                return (http.statusCode, http.url)
            }
            return (0, nil)
        }
        async let realCheck = status(wellKnown)
        async let fakeCheck = status(bogus)
        let (real, fake) = await (realCheck, fakeCheck)
        // Supported when the address answers, and either a path that can't exist doesn't (no 2xx), or the two went
        // to different places (Netflix: /password, and a "not found" page that says 200). A site answering 200 for
        // everything without redirecting doesn't count.
        let redirected = real.landed.map { $0.path() != wellKnown.path() } ?? false
        let differs = real.landed?.path() != fake.landed?.path()
        let supported = (200..<400).contains(real.code) && (!(200..<300).contains(fake.code) || (redirected && differs))
        // The well-known address itself, not where it led here: without the browser's cookies it can end at a sign-in
        // page, while in the browser it goes straight to the right one.
        let url = supported ? wellKnown : site
        known[host] = url
        return url
    }
}

/// "Change on Site": opens the site's change-password page (or the site), finding it first.
struct ChangeOnSiteButton: View {
    let host: String
    @State private var finding = false

    var body: some View {
        Button {
            finding = true
            Task {
                if let url = await ChangePasswordLink.url(for: host) { NSWorkspace.shared.open(url) }
                finding = false
            }
        } label: {
            HStack(spacing: 5) {
                if finding { ProgressView().controlSize(.mini) }
                Text("Change on Site")
                Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .bold))
            }
        }
        .buttonStyle(.appSecondarySmall)
        .disabled(finding)
        .help(Text("Open \(host)'s page for changing the password"))
    }
}

/// Sites that offer one-time codes, from 2fa.directory: the whole list is downloaded (nothing about the vault is
/// sent) and kept for a week.
enum TwoFactorDirectory {
    static let source = URL(string: "https://api.2fa.directory/v3/totp.json")!

    private static var cacheURL: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "Triwarden")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appending(path: "2fa-directory.json")
    }

    static func load() async -> [String: URL] {
        let cache = cacheURL
        let fresh = (try? cache.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            .map { Date.now.timeIntervalSince($0) < 7 * 86_400 } ?? false
        if !fresh, let (data, response) = try? await URLSession.shared.data(from: source),
           (response as? HTTPURLResponse)?.statusCode == 200, !parse(data).isEmpty {
            try? data.write(to: cache, options: .atomic)
        }
        return (try? Data(contentsOf: cache)).map(parse) ?? [:]
    }

    /// `[[name, {domain, additional-domains, documentation, …}], …]` → domain: setup guide (or the site).
    static func parse(_ data: Data) -> [String: URL] {
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[Any]] else { return [:] }
        var out: [String: URL] = [:]
        for entry in list {
            guard entry.count > 1, let info = entry[1] as? [String: Any], let domain = info["domain"] as? String else { continue }
            let guide = (info["documentation"] as? String).flatMap(URL.init(string:)) ?? URL(string: "https://" + domain)!
            for d in [domain] + (info["additional-domains"] as? [String] ?? []) { out[d.lowercased()] = guide }
        }
        return out
    }
}

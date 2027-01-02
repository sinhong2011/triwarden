import SwiftUI

/// The two sources stay in place while the result changes. Each row receives
/// only displayable values. A nil cell is masked, an empty string is empty.
struct MergeTable: View {
    typealias Field = ImportComparison.Field
    typealias Pick = DuplicateReview.Pick
    struct Column {
        let title: String
        var detail: String?
        var date: Date?
    }

    struct Row: Identifiable {
        let field: Field
        let left: String?
        let result: String?
        let right: String?
        var pick: Pick?
        var editable = false
        var combine = false
        var pending = false
        var resettable = false
        var revealable = false
        var note: LocalizedStringKey?
        var id: Field { field }
    }

    let left: Column
    let middle: LocalizedStringKey?
    let right: Column
    let rows: [Row]
    var fromFile = false
    let revealed: Field?
    let reveal: (Field?) -> Void
    let select: (Field, Pick?) -> Void
    @State private var focused: Field?
    private let labelWidth: CGFloat = 106
    private let actionWidth: CGFloat = 32

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    fieldHeading(proxy).frame(width: labelWidth, alignment: .leading)
                    heading(left)
                    if let middle {
                        gap
                        Text(middle).font(.system(size: 12, weight: .semibold))
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        gap
                    } else { gap }
                    heading(right)
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
                .background(Color.primary.opacity(0.028))
                .accessibilityAddTraits(.isHeader)
                Divider()
                if rows.isEmpty {
                    Label("Identical items", systemImage: "equal.circle")
                        .foregroundStyle(.secondary).padding(20)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(rows) { row in
                                if row.id != rows.first?.id { Divider().opacity(0.48).padding(.horizontal, 14) }
                                line(row).id(row.field)
                            }
                        }
                    }
                    .thinScroller()
                }
            }
        }
    }

    private var gap: some View { Color.clear.frame(width: actionWidth, height: 1) }

    @ViewBuilder private func fieldHeading(_ proxy: ScrollViewProxy) -> some View {
        let pending = rows.filter(\.pending).map(\.field)
        if pending.isEmpty {
            Text("Field").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
        } else {
            Button {
                let index = focused.flatMap { pending.firstIndex(of: $0) } ?? -1
                let next = pending[(index + 1) % pending.count]
                focused = next
                proxy.scrollTo(next, anchor: .center)
            } label: {
                HStack(spacing: 4) {
                    Text("Unresolved")
                    Text(pending.count, format: .number)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .font(.system(size: 12, weight: .medium)).foregroundStyle(Color.brand)
            }
            .buttonStyle(.plain).help("Next Conflict").accessibilityHint("Next Conflict")
        }
    }

    private func heading(_ column: Column) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: column.title).font(.system(size: 12, weight: .semibold))
            if let detail = column.detail, !detail.isEmpty {
                Text(verbatim: detail).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if let date = column.date {
                Text(verbatim: date.formatted(date: .abbreviated, time: .shortened))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1).truncationMode(.middle)
        .help([column.title, column.detail].compactMap { $0 }.joined(separator: "\n"))
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func line(_ row: Row) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 0) {
                label(row).frame(width: labelWidth, alignment: .leading)
                value(row.left, row: row)
                if middle != nil {
                    arrow(.left, row)
                    Group {
                        if row.pending {
                            Text(row.field == .password ? "Select a password" : "Choose a side")
                                .font(.system(size: 12, weight: .medium)).foregroundStyle(Color.brand)
                        } else {
                            value(row.result, row: row, result: true)
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    arrow(.right, row)
                } else { gap }
                value(row.right, row: row)
            }
            if let note = row.note {
                Text(note).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.leading, labelWidth)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .frame(minHeight: 48)
        .background(row.pending ? Color.brand.opacity(focused == row.field ? 0.12 : 0.055) : .clear)
        .overlay(alignment: .leading) {
            if row.pending { Color.brand.frame(width: 2).allowsHitTesting(false) }
        }
        .onScrollVisibilityChange(threshold: 0.01) { visible in
            if !visible && revealed == row.field { reveal(nil) }
        }
    }

    private func value(_ text: String?, row: Row, result: Bool = false) -> some View {
        ComparisonValue(value: text, monospaced: revealed == row.field && row.field != .notes)
            .foregroundStyle(result || middle == nil || row.pick == nil ? .primary : .secondary)
            .fontWeight(result ? .medium : .regular)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private func label(_ row: Row) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Text(verbatim: row.field.label).font(.system(size: 12, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                if row.revealable {
                    ComparisonRevealButton(field: row.field, shown: revealed == row.field) {
                        reveal(revealed == row.field ? nil : row.field)
                    }
                }
            }
            if row.combine {
                if row.pick == .both {
                    Label("Use Both", systemImage: "checkmark").labelStyle(.titleAndIcon)
                        .foregroundStyle(.secondary).font(.system(size: 11))
                } else {
                    Button("Use Both") { select(row.field, .both) }
                        .buttonStyle(.plain).foregroundStyle(Color.brand).font(.system(size: 11))
                        .accessibilityHint(Text(verbatim: row.field.label))
                }
            } else if row.resettable {
                Button("Undo") { select(row.field, nil) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).font(.system(size: 11))
                    .accessibilityHint(Text(verbatim: row.field.label))
            }
        }
        .padding(.trailing, 8)
    }

    @ViewBuilder private func arrow(_ side: Pick, _ row: Row) -> some View {
        if row.editable {
            let selected = row.pick == side
            let action: LocalizedStringKey = if side == .left { fromFile ? "Use saved value" : "Use Left" }
                else { fromFile ? "Use file value" : "Use Right" }
            Button { select(row.field, side) } label: {
                Image(systemName: selected ? "checkmark" : (side == .left ? "chevron.right.2" : "chevron.left.2"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(selected || row.pending ? Color.brand : .secondary)
                    .frame(width: 26, height: 26).contentShape(.rect)
            }
            .buttonStyle(.hover(cornerRadius: 6))
            .frame(width: actionWidth)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityLabel(Text("\(Text(action)) \(row.field.label)"))
            .help(Text(action))
        } else { gap }
    }
}

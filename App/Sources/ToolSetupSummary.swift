import SecretsAgent
import SwiftUI

/// The last page of multi-tool setup. Each row reads the current settings for one saved shortcut.
struct ToolSetupSummary: View {
    @Binding var batch: ToolSetupBatch
    let guided: Bool
    let finish: (String?) -> Void
    @Environment(AppModel.self) private var model
    @State private var helper: TerminalHelperInstallation.State?
    @State private var showingHelper = false
    @State private var helperCheck = 0
    @State private var copied: String?
    #if DEBUG
    var previewProfiles: [SecretsProfile]?
    var previewHelper: TerminalHelperInstallation.State = .installed
    #endif

    private var entries: [ToolBrowserIndex.Entry] {
        var profiles = model.secrets.profiles
        var unlocked = Set(model.sessions.map(\.id))
        #if DEBUG
        if let previewProfiles { profiles = previewProfiles }
        if model.previewUnlocked { unlocked.formUnion(model.accounts.map(\.id)) }
        #endif
        let index = ToolBrowserIndex(profiles: profiles.filter { batch.savedIDs.contains($0.name) },
                                     items: model.items, unlocked: unlocked,
                                     configurationError: model.secrets.lastError != nil,
                                     configuredAccounts: Set(model.accounts.map(\.id)))
        return batch.entries(in: index)
    }

    var body: some View {
        let tools = entries
        let destination = tools.first { $0.id == batch.lastCopied } ?? tools.last
        VStack(alignment: .leading, spacing: 0) {
            FormHeader(symbol: "terminal", title: "Tool setup summary", subtitle: subtitle(tools))
                .padding(24)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if !batch.savedIDs.isEmpty {
                        section("Saved tools", items: batch.savedIDs) { id in
                            if let entry = tools.first(where: { $0.id == id }) {
                                savedRow(entry)
                            } else {
                                Label("Unavailable tool", systemImage: "exclamationmark.triangle")
                                    .foregroundStyle(.secondary).help(id)
                            }
                        }
                    }
                    if !batch.skipped.isEmpty {
                        section("Skipped", items: batch.skipped) { recipe in
                            Text(verbatim: recipe.localizedTitle)
                            Spacer(minLength: 8)
                            Button("Set Up…") { batch.retry(recipe) }
                                .buttonStyle(.appSecondarySmall)
                                .disabled(model.secrets.profiles.count >= 64)
                                .accessibilityLabel("Set up \(recipe.localizedTitle)")
                                .accessibilityIdentifier("retryTool-" + recipe.rawValue)
                        }
                    }
                }
                .padding(.horizontal, 24).padding(.bottom, 20)
            }
            .thinScroller()
            Divider().opacity(0.5)
            HStack(spacing: 12) {
                if !batch.savedIDs.isEmpty { helperStatus.id(helperCheck) }
                Spacer(minLength: 0)
                Button(guided && destination != nil ? "Continue" : "Done") { finish(destination?.id) }
                    .buttonStyle(.appPrimary).keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("finishToolBatch")
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
        }
        .frame(minWidth: 580, idealWidth: 640, minHeight: 480, idealHeight: 560)
        .background { WindowBackdrop() }
        .onExitCommand { finish(destination?.id) }
        .interactiveDismissDisabled()
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = nil }
        }
        .sheet(isPresented: $showingHelper, onDismiss: { helperCheck += 1 }) {
            TerminalHelperSetup().environment(model)
        }
    }

    private func subtitle(_ tools: [ToolBrowserIndex.Entry]) -> LocalizedStringKey? {
        if batch.savedIDs.isEmpty { return "No tools were saved. You can set up a skipped tool below." }
        if helper == .installed && tools.contains(where: { $0.availability == .ready }) {
            return "Copy a command and run it in Terminal. Approve each tool separately."
        }
        return nil
    }

    private var helperStatus: some View {
        var row = TerminalHelperStatusRow(openSetup: { showingHelper = true }, hideWhenReady: true,
                                          onCheck: { helper = $0 })
        #if DEBUG
        if model.previewUnlocked { row.previewState = previewHelper }
        #endif
        return row
    }

    private func section<ID: Hashable, Row: View>(_ title: LocalizedStringKey, items: [ID],
                                                 @ViewBuilder row: @escaping (ID) -> Row) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(title).fontWeight(.semibold)
                Text(items.count, format: .number).foregroundStyle(.secondary)
            }
            .padding(.leading, 4)
            .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(items, id: \.self) { id in
                    if id != items.first { Divider().opacity(0.5) }
                    HStack(spacing: 12) { row(id) }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12)
                }
            }
            .padding(.horizontal, 16)
            .background(Color.panelStrong, in: .rect(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.panelEdge))
        }
        .font(.system(size: 13))
    }

    @ViewBuilder private func savedRow(_ entry: ToolBrowserIndex.Entry) -> some View {
        let command = entry.launchCommand(helper: helper)
        Button { finish(entry.id) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(verbatim: entry.profile.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(verbatim: entry.profile.directory).lineLimit(1).truncationMode(.middle)
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                if let command {
                    Text(verbatim: command).font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
        }
        .buttonStyle(.plain).help(guided ? "Continue" : "Open Secrets")
        .accessibilityIdentifier("openTool-" + entry.id)
        if let command {
            Button {
                model.copyPlain(command, showConfirmation: false)
                batch.lastCopied = entry.id
                copied = entry.id
            } label: {
                Label(copied == entry.id ? "Copied" : "Copy Launch",
                      systemImage: copied == entry.id ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.appSecondarySmall)
            .accessibilityLabel("Copy Launch for \(entry.profile.title)")
            .accessibilityIdentifier("copyTool-" + entry.id)
        } else if entry.availability != .ready {
            Text(verbatim: entry.availability.title).font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }
}

import SecretsAgent
import SwiftUI

/// Review all local uses together. After the write, the same project rows become
/// individual checks. Neither copying a command nor dismissing this sheet confirms it.
struct KeyRotationSheet: View {
    let review: KeyRotation
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var source: SecretsController.RotationKey?
    @State private var replacement: SecretsController.RotationKey?
    @State private var choosing = false
    @State private var creating = false
    @State private var applied = false
    @State private var error: String?
    @State private var helper: TerminalHelperInstallation.State?
    @State private var showingHelper = false
    @State private var helperCheck = 0
    @State private var copied: String?
    @State private var exporting: ReferenceExport?

    private struct ReferenceExport: Identifiable {
        let id: UUID
        let tool: SecretsProfile
    }
    #if DEBUG
    var previewReplacement: KeyRotation.Reference?
    var previewProgress: KeyRotation.Progress?
    #endif

    private var progress: KeyRotation.Progress? {
        #if DEBUG
        if let previewProgress { return previewProgress }
        #endif
        guard let current = model.secrets.rotation, current.source == review.source else { return nil }
        return current
    }

    private var selected: KeyRotation.Reference? {
        #if DEBUG
        if let previewReplacement { return previewReplacement }
        #endif
        return progress?.replacement ?? replacement?.reference
    }

    var body: some View {
        let check = progress
        let checking = check != nil || applied || review.tools.isEmpty
        let keys = model.toolKeyChoices
        let old = keys.first { $0.id == review.source }
        let new = keys.first { $0.id == selected }
        VStack(alignment: .leading, spacing: 0) {
            FormHeader(symbol: checking ? "terminal" : "arrow.triangle.2.circlepath",
                       title: check?.allConfirmed == true ? "Confirmed working" : (checking ? "Check New Key" : "Rotate API Key"),
                       subtitle: subtitle(checking: checking, complete: check?.allConfirmed == true))
                .fixedSize(horizontal: false, vertical: true).padding(20)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let old, !checking || (check != nil && new != nil) {
                        keyRows(old, new, canChoose: keys.count > 1, checking: checking)
                        toolList(check)
                        if let check {
                            if !check.allConfirmed {
                                Text("Keep the old key active until you've tested every tool.")
                                    .font(.system(size: 12)).foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Updating ends temporary access for all tools. Restart running tools to use the new key.")
                                if model.secrets.rotation != nil {
                                    Text("Only the latest check is kept until you lock the vault.")
                                }
                            }
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                        }
                    } else {
                        Label("The key or tool settings changed. Close this window and review them again.", systemImage: "exclamationmark.triangle")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.bottom, 18)
            }
            .thinScroller()
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 22).padding(.bottom, 12)
            }
            if checking {
                checkFooter(check)
            } else {
                FormFooter(action: "Update Tools", disabled: old == nil || new == nil || error != nil, cancel: { dismiss() }) {
                    update()
                }
            }
        }
        .frame(minWidth: 560, idealWidth: 610, minHeight: 440, idealHeight: 540)
        .background { WindowBackdrop() }
        .onAppear {
            guard !checking, source == nil else { return }
            #if DEBUG
            if model.previewUnlocked { return }
            #endif
            do { source = try model.secrets.rotationKey(review.source) }
            catch { self.error = error.localizedDescription }
        }
        .sheet(isPresented: $choosing) {
            ToolKeyPicker(selected: selected, excluding: [review.source]) { key in
                choosing = false
                choose(key.id)
            }.environment(model)
        }
        .sheet(isPresented: $creating) {
            EditItemSheet(mode: .create(.secureNote), prefill: .init(apiKey: true), onSaved: { account, item in
                choose(.init(account: account, item: item))
            }).environment(model)
        }
        .sheet(isPresented: $showingHelper, onDismiss: { helperCheck += 1 }) {
            TerminalHelperSetup().environment(model)
        }
        .sheet(item: $exporting) { request in
            EnvReferenceExport(profile: request.tool, rotationID: request.id).environment(model)
        }
        .onChange(of: check?.id) { exporting = nil }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = nil }
        }
    }

    private func subtitle(checking: Bool, complete: Bool) -> LocalizedStringKey {
        if complete {
            return "Check other devices and services before revoking the old key with your provider. Triwarden hasn't revoked it."
        }
        return checking ? "Run each command in Terminal, approve the request, then confirm the tool works."
            : "The tools below will use the new key on this Mac. Both keys stay in your vault."
    }

    private func keyRows(_ old: ToolKeyChoice, _ new: ToolKeyChoice?, canChoose: Bool, checking: Bool) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 11) {
            GridRow {
                Text(checking ? "Old key" : "Current key").foregroundStyle(.secondary)
                keyLabel(old)
            }
            Divider().opacity(0.6).gridCellUnsizedAxes(.horizontal)
            GridRow {
                Text("New key").foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    if let new { keyLabel(new) }
                    else { Spacer(minLength: 0) }
                    if !checking {
                        if new == nil || !canChoose || error != nil {
                            Button("Save a Key…") { creating = true }.buttonStyle(.appSecondarySmall)
                                .accessibilityIdentifier("saveReplacementKey")
                        }
                        if canChoose {
                            Button("Choose a Key…") { choosing = true }.buttonStyle(.appSecondarySmall)
                                .accessibilityIdentifier("chooseReplacementKey")
                        }
                    }
                }
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(Color.panelStrong, in: .rect(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.panelEdge))
    }

    private func keyLabel(_ key: ToolKeyChoice) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: key.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
            Text(verbatim: key.account).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        }
        .truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading).help(key.label)
    }

    private func toolList(_ check: KeyRotation.Progress?) -> some View {
        let tools = check?.tools ?? review.tools
        let titles = ToolBrowserIndex.accessTitles(tools)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Affected tools").fontWeight(.semibold)
                Text(tools.count, format: .number).foregroundStyle(.secondary)
            }
            .padding(.leading, 4).accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(tools, id: \.name) { tool in
                    if tool.name != tools.first?.name { Divider().opacity(0.6).padding(.leading, 46) }
                    HStack(spacing: 12) {
                        ToolGlyph(profile: tool, size: 34)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text(verbatim: titles[tool.name] ?? tool.title).fontWeight(.medium)
                                    .lineLimit(1).truncationMode(.middle).help(titles[tool.name] ?? tool.title)
                                if let check, tool.enabled {
                                    status(check.status(for: tool.name))
                                }
                            }
                            Text(verbatim: ToolLaunchesPane.abbreviated(tool.directory))
                                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                                .truncationMode(.middle).help(tool.directory)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if let check {
                            testActions(tool, check: check)
                        } else {
                            VStack(alignment: .trailing, spacing: 3) {
                                let variables = tool.bindings.filter(review.source.matchesAPIKey).map(\.variable)
                                Text(verbatim: variables.joined(separator: "\n"))
                                    .font(.system(size: 11, design: .monospaced)).lineLimit(variables.count)
                                    .truncationMode(.middle).help(variables.joined(separator: ", "))
                                if !tool.enabled { Text("Paused").font(.system(size: 11)) }
                            }
                            .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 12)
                    .padding(.bottom, check != nil && tool.enabled ? 6 : 12)
                    if let check, tool.enabled {
                        referenceChoice(tool, check: check)
                            .padding(.leading, 46).padding(.bottom, 12)
                    }
                }
            }
            .padding(.horizontal, 16)
            .background(Color.panelStrong, in: .rect(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.panelEdge))
        }
        .font(.system(size: 13))
    }

    private func status(_ status: KeyRotation.Progress.Status) -> some View {
        let label: LocalizedStringKey = switch status {
        case .updated: "Settings updated"
        case .delivered: "Key delivered"
        case .confirmed: "Confirmed working"
        }
        return Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
    }

    private func referenceChoice(_ tool: SecretsProfile, check: KeyRotation.Progress) -> some View {
        let launch = check.launch(for: tool)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Toggle("I launch with .env.triwarden", isOn: Binding(get: { launch.usesFile }, set: { value in
                    perform {
                        try model.secrets.useReferenceFile(value, forRotatedTool: tool)
                        copied = nil
                    }
                }))
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("useRotatedReferences-" + tool.name)
                Spacer(minLength: 0)
                if launch.usesFile {
                    Button("Re-export…") {
                        copied = nil
                        exporting = .init(id: check.id, tool: tool)
                    }
                    .buttonStyle(.appSecondarySmall)
                    .accessibilityIdentifier("exportRotatedReferences-" + tool.name)
                }
            }
            switch launch {
            case .command: EmptyView()
            case .needsExport:
                Text("The old file still points to the old key. Save a new file and test its launch command.")
                    .fixedSize(horizontal: false, vertical: true)
            case .file(let url):
                Text(verbatim: ToolLaunchesPane.abbreviated(url.path))
                    .lineLimit(1).truncationMode(.middle).help(url.path)
            }
        }
        .font(.system(size: 12)).foregroundStyle(.secondary)
    }

    @ViewBuilder private func testActions(_ tool: SecretsProfile, check: KeyRotation.Progress) -> some View {
        let status = check.status(for: tool.name)
        if !tool.enabled {
            Text("Paused").foregroundStyle(.secondary)
            Button("Resume Tool") { perform { try model.secrets.resumeRotatedTool(tool.name) } }
                .buttonStyle(.appSecondarySmall)
        } else {
            if status != .confirmed, let command = try? check.testCommand(for: tool) {
                Button {
                    model.copyPlain(command, showConfirmation: false)
                    copied = tool.name
                } label: {
                    Label(copied == tool.name ? "Copied" : "Copy Launch",
                          systemImage: copied == tool.name ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.appSecondarySmall)
                .disabled(helper != .installed)
                .help(Text(verbatim: command))
                .accessibilityLabel("Copy Launch for \(tool.title)")
                .accessibilityIdentifier("copyRotatedTool-" + tool.name)
            }
            if status != .updated {
                Toggle("Works with new key", isOn: Binding(get: { status == .confirmed }, set: { value in
                    perform { try model.secrets.confirmRotatedTool(tool.name, working: value) }
                }))
                .toggleStyle(.checkbox).font(.system(size: 12))
                .accessibilityIdentifier("confirmRotatedTool-" + tool.name)
            }
        }
    }

    private func checkFooter(_ check: KeyRotation.Progress?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider().opacity(0.5)
            HStack(spacing: 12) {
                if let check, !check.allConfirmed {
                    if helper == .installed {
                        Text("You can continue from either key until you lock the vault.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    helperStatus.id(helperCheck)
                }
                Spacer(minLength: 0)
                Button(check?.allConfirmed == true ? "Done" : "Close") {
                    if check?.allConfirmed == true { model.secrets.endRotation() }
                    dismiss()
                }
                .buttonStyle(.appPrimary).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18).padding(.bottom, 12)
        }
        .onExitCommand { dismiss() }
    }

    private var helperStatus: some View {
        var row = TerminalHelperStatusRow(openSetup: { showingHelper = true }, hideWhenReady: true,
                                          onCheck: { helper = $0 })
        #if DEBUG
        if model.previewUnlocked { row.previewState = .installed }
        #endif
        return row
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); error = nil }
        catch { self.error = error.localizedDescription }
    }

    private func choose(_ key: KeyRotation.Reference) {
        replacement = nil
        perform {
            if source == nil { source = try model.secrets.rotationKey(review.source) }
            replacement = try model.secrets.rotationKey(key)
        }
    }

    private func update() {
        guard let source, let replacement else { return }
        perform {
            try model.secrets.rotate(review, from: source, to: replacement)
            applied = true
        }
    }
}

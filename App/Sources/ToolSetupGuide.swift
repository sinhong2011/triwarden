import AppKit
import SecretsAgent
import SwiftUI

/// A replayable path through the real forms. It stores only a page number, never an approval or a key value.
struct ToolSetupGuide: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @AppStorage("localToolGuidePage") private var storedPage = 0
    @State private var step = ToolGuide.Step.key
    @State private var sheet: Sheet?
    @State private var selection = ToolGuideSelection()
    @State private var started = false
    @State private var helper: TerminalHelperInstallation.State?
    @State private var helperCheck = 0
    @State private var practicing = false
    @State private var practiceComplete = false
    @State private var setupAfterPicker = false
    @State private var createAfterPicker = false
    @State private var error: String?
    @State private var toolSelectionHovered = false
    #if DEBUG
    var previewStep: ToolGuide.Step?
    var previewProfiles: [SecretsProfile]?
    #endif

    private enum Sheet: String, Identifiable {
        case newKey, importFile, keyPicker, setup, helper, export
        var id: Self { self }
    }
    private var profiles: [SecretsProfile] {
        #if DEBUG
        if let previewProfiles { return previewProfiles }
        #endif
        return model.secrets.profiles
    }
    private var index: ToolBrowserIndex {
        var unlocked = Set(model.sessions.map(\.id))
        #if DEBUG
        if model.previewUnlocked { unlocked.formUnion(model.accounts.map(\.id)) }
        #endif
        return .init(profiles: profiles.filter { $0.name == selection.toolID }, items: model.items, unlocked: unlocked,
                     configurationError: model.secrets.lastError != nil, configuredAccounts: Set(model.accounts.map(\.id)),
                     accountLabels: Dictionary(uniqueKeysWithValues: model.accounts.map {
                         ($0.id, $0.email + " · " + $0.serverSummary)
                     }))
    }
    private var target: ToolBrowserIndex.Entry? { selection.toolID == nil ? nil : selection.target(in: index) }
    private var toolReady: Bool { target?.availability == .ready }
    private var keyReady: Bool {
        guard let reference = selection.reference else { return false }
        return model.items.contains { $0.accountId == reference.accountID && $0.id == reference.itemID &&
            $0.isAPIKey && !$0.isDeleted && !$0.isArchived && !$0.reprompt && (model.previewUnlocked || model.session(for: $0.accountId) != nil) }
    }
    private var canContinue: Bool {
        step.canContinue(keyReady: keyReady, toolReady: toolReady, helperReady: helper == .installed, launchConfirmed: selection.launchConfirmed)
    }
    private var revision: String? { target.flatMap { try? $0.profile.revision() } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Setup Guide").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    Text(verbatim: step.guideTitle).font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
                }
                StepTrack(titles: ToolGuide.Step.allCases.map(\.guideLabel), current: step.rawValue) { index in
                    step = .init(restoring: index)
                }.disabled(practicing).accessibilityIdentifier("toolGuideSteps")
            }.padding(.horizontal, 24).padding(.top, 24).padding(.bottom, 18)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch step {
                    case .key: keyStep
                    case .tool: toolStep
                    case .helper: helperStep
                    case .launch: launchStep
                    case .daily: dailyStep
                    }
                    if let error { Text(verbatim: error).font(.system(size: 12)).foregroundStyle(.red) }
                }.disabled(practicing).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 24).padding(.bottom, 24).frame(maxWidth: .infinity, alignment: .leading)
            }.thinScroller()
            Divider().opacity(0.5)
            HStack {
                Button("Close") { dismiss() }.buttonStyle(.appSecondary).keyboardShortcut(.cancelAction)
                Spacer()
                if step != .key {
                    Button("Back") { step = .init(restoring: step.rawValue - 1) }.buttonStyle(.appSecondary)
                }
                Button(step == .daily ? "Finish Guide" : "Continue") {
                    if step == .daily { dismiss() }
                    else { step = .init(restoring: step.rawValue + 1) }
                }.buttonStyle(.appPrimary).disabled(!canContinue || practicing).accessibilityIdentifier("toolGuideContinue")
            }.padding(20)
        }.frame(width: 640, height: 640).background { WindowBackdrop() }
            .onAppear {
                guard !started else { return }
                started = true
                step = .init(restoring: storedPage)
                selection = ToolGuideSelection(profiles: profiles)
                #if DEBUG
                if let previewStep { step = previewStep }
                #endif
            }
            .onChange(of: step) { _, page in
                error = nil
                #if DEBUG
                if model.previewUnlocked { return }
                #endif
                storedPage = page.rawValue
            }
            .onChange(of: revision) { _, _ in selection.launchConfirmed = false }
            .onChange(of: model.sessions.map(\.id)) { _, _ in selection.launchConfirmed = false }
            .onChange(of: sheet) { _, sheet in
                // A save can be accepted while sync is pending. Dismissing that screen
                // must not leave the previous launch selected behind the editor.
                if sheet == .newKey || sheet == .importFile { selection = ToolGuideSelection() }
            }
            .task(id: practicing) {
                guard practicing else { return }
                defer { practicing = false }
                do {
                    try await model.secrets.runPractice()
                    if !Task.isCancelled { practiceComplete = true }
                } catch {
                    if !Task.isCancelled { self.error = error.localizedDescription }
                }
            }
            .alert("Practice complete", isPresented: $practiceComplete) {
                Button("Set Up My Tool") {
                    if keyReady {
                        step = .tool
                    } else if model.items.contains(where: {
                        $0.isAPIKey && !$0.isDeleted && !$0.isArchived && !$0.reprompt && model.session(for: $0.accountId) != nil
                    }) {
                        sheet = .keyPicker
                    } else {
                        sheet = .newKey
                    }
                }
                Button("Close", role: .cancel) { dismiss() }
            } message: {
                Text("The built-in tool received the sample key. You can now set up a tool with your own key.")
            }
            .task(id: helperCheck) {
                #if DEBUG
                if model.previewUnlocked { helper = .installed; return }
                #endif
                let url = Bundle.main.bundleURL
                helper = await Task.detached(priority: .utility) { TerminalHelperInstallation.inspect(appURL: url).state }.value
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in helperCheck += 1 }
            .sheet(item: $sheet, onDismiss: childClosed) { child in childSheet(child).environment(model) }
    }

    // MARK: Steps

    private var keyStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            lead("Your API key stays in your vault. You choose which tool receives it and how long to allow access.")
            if model.sessions.isEmpty && !model.previewUnlocked {
                card {
                    status(symbol: "lock.fill", tint: .orange, title: "Unlock an account first",
                           note: "Keys are saved to, and read from, an unlocked vault.")
                    Button("Return to Vault") { dismiss(); model.requestedSection = .section(.all) }.buttonStyle(.appPrimarySmall)
                }
            } else {
                if keyReady {
                    card { status(symbol: "checkmark.circle.fill", tint: .green, title: "Key selected", note: "Continue to choose the tool that uses it.") }
                } else if toolReady {
                    card { status(symbol: "checkmark.circle.fill", tint: .green, title: "You already have a saved tool", note: "Continue to review it, or add another key below.") }
                }
                VStack(spacing: 10) {
                    StartChoiceCard(symbol: "doc.text", title: "My project has an .env file",
                                    note: "Pick keys from a masked list. Your file isn't changed.", badge: "Quickest") { sheet = .importFile }
                    StartChoiceCard(symbol: "plus.circle", title: "I have an API key",
                                    note: "Paste it once, with the variable name your tool reads, such as OPENAI_API_KEY.") { sheet = .newKey }
                    StartChoiceCard(symbol: "key.horizontal", title: "My key is already in the vault",
                                    note: "Choose an API key from an unlocked account.") { sheet = .keyPicker }
                }
                HStack(spacing: 12) {
                    if practicing {
                        ProgressView().controlSize(.small)
                        Text("Review the practice request…")
                    } else {
                        Button("Try a Practice Run") { error = nil; practicing = true }
                            .buttonStyle(.appSecondarySmall).accessibilityIdentifier("practiceToolRun")
                        Text("Approve a sample key once. Nothing is saved or sent online.")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private var toolStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            lead("Choose the program and project folder that should receive this key. Triwarden saves them together so you can launch the tool again later.")
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel("Set up a tool")
                if let reference = selection.reference, let choice = model.toolKeyChoices.first(where: {
                    $0.id.account == reference.accountID && $0.id.item == reference.itemID
                }) {
                    Label { Text(verbatim: choice.label) } icon: { Image(systemName: "key") }
                        .font(.system(size: 12, weight: .medium))
                }
                Text("Choose a common tool or any installed program, then check its folder and key name.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Button(keyReady ? "Set Up Tool…" : "Choose a Key and Set Up Tool…") {
                    if keyReady { sheet = .setup } else { sheet = .keyPicker }
                }.buttonStyle(.appSecondarySmall).disabled(model.sessions.isEmpty || profiles.count >= 64)
            }
            toolSelection
            disclosure("What can I set up?") {
                Text("Claude Code, Codex CLI, Gemini CLI, Aider, a web app, or a script can all be saved as tools. Triwarden provides the key using the variable name that program expects.")
            }
            footnote("Triwarden checks the program, not the project's scripts or plugins, so choose a folder you trust. A tool that's already running doesn't get new keys; start it again through Triwarden.")
        }
    }

    private var helperStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            lead("tw is the small command that lets your terminal ask Triwarden for keys. Install it once and every saved tool can use it.")
            card {
                switch helper {
                case .installed?:
                    status(symbol: "checkmark.circle.fill", tint: .green, title: "tw is installed", note: "It links to this copy of Triwarden.")
                case nil:
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Checking…").foregroundStyle(.secondary) }
                default:
                    status(symbol: "exclamationmark.circle.fill", tint: .orange, title: "tw isn't set up yet",
                           note: "Setup copies one command and opens Terminal. You enter your Mac password there.")
                }
                HStack(spacing: 10) {
                    if helper != .installed {
                        Button("Install Terminal Helper…") { sheet = .helper }.buttonStyle(.appPrimarySmall)
                        Button("Check Again") { helperCheck += 1 }.buttonStyle(.appSecondarySmall)
                    } else {
                        Button("Helper Details…") { sheet = .helper }.buttonStyle(.appSecondarySmall)
                    }
                }
            }
            if !profiles.isEmpty { toolSelection }
            footnote("Triwarden never edits .zshrc or .bashrc. Move Triwarden to Applications first so tw keeps working.")
        }
    }

    private var launchStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            lead("Run the tool once through Triwarden to see the approval card and check that everything works.")
            toolSelection
            if let target, toolReady, helper == .installed {
                card {
                    sectionLabel("Run this in Terminal")
                    CommandWell(command: (try? SavedToolCommands.launch(target.profile)) ?? "", copyLabel: "Copy", prominent: true) {
                        copyLaunch()
                    }
                    Divider().opacity(0.4)
                    VStack(alignment: .leading, spacing: 10) {
                        numbered(1, "Paste and run it. Keep Triwarden open and the account unlocked.")
                        numbered(2, "On the approval card, check the tool, folder, and keys.")
                        numbered(3, "Choose Once for this first test, then confirm with Touch ID or your password.")
                        numbered(4, "Watch the tool's output to see that it started.")
                    }
                    Divider().opacity(0.4)
                    Toggle("The tool started as expected", isOn: $selection.launchConfirmed)
                        .toggleStyle(.checkbox).font(.system(size: 12, weight: .medium)).accessibilityIdentifier("confirmToolGuideLaunch")
                }
            } else {
                card {
                    status(symbol: "exclamationmark.circle.fill", tint: .orange, title: "Not ready to launch yet",
                           note: helper == .installed ? "Choose a ready tool above." : "Install the terminal helper in the previous step.")
                }
            }
            disclosure("If the launch doesn't work") {
                Text("No approval card: check that tw is installed and Triwarden is open.")
                Text("Account locked or sync failed: unlock or reconnect, then run it again.")
                Text("Missing key: open the tool in Secrets and choose the key again.")
                Text("Provider error: check the key in your provider account. Never paste key values into a report.")
            }
        }
    }

    private var dailyStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            if toolReady, helper == .installed { lead("You're set up. From now on it takes one command.") }
            toolSelection
            if let target, toolReady, helper == .installed {
                card {
                    sectionLabel("Start it with a short name")
                    CommandWell(command: SavedToolCommands.aliasName(target.profile, in: profiles), copyLabel: "Copy Alias", prominent: true) {
                        do { model.copyPlain(try SavedToolCommands.alias(target.profile, in: profiles)) }
                        catch { self.error = error.localizedDescription }
                    }
                    Text("Add the copied line to ~/.zshrc, then open a new terminal.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            VStack(spacing: 0) {
                tip("square.on.square", "Copy the launch from Secrets", "Or run tw run and pick a saved tool.")
                Divider().opacity(0.4).padding(.leading, 52)
                tip("timer", "Approve for longer", "Choose 10 minutes or Until lock on the card to skip repeat prompts.")
                Divider().opacity(0.4).padding(.leading, 52)
                tip("hand.raised", "Stay in control", "Allow Once leaves no active permission. End longer approvals in Access → Permissions. History only lists SSH requests.")
            }
            .background(Color.panelStrong, in: .rect(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.panelEdge))
            HStack(spacing: 10) {
                Button("Open Secrets") { dismiss(); model.requestedSection = .toolLaunches }.buttonStyle(.appPrimarySmall)
                Button("Review Access") { dismiss(); model.requestedSection = .access }.buttonStyle(.appSecondarySmall)
                Spacer()
                if toolReady {
                    Button("Save .env References…") { sheet = .export }.buttonStyle(.appSecondarySmall)
                        .help(Text("Writes .env.triwarden with references, not values. Use it with tw, not an ordinary dotenv loader."))
                }
            }
            footnote("The program gets the real keys and can keep or send them. Locking or ending access stops future launches, not keys a program already has.")
        }
    }

    @ViewBuilder private var toolSelection: some View {
        let matching = profiles.filter(selection.accepts)
        let target = self.target
        if !matching.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel("Saved tool")
                ActionMenu(entries: [
                    ActionMenuEntry(title: String(localized: "Choose a saved tool…"), symbol: "terminal",
                                    checked: target == nil) { selection.toolID = nil }
                ] + matching.map { profile in
                    ActionMenuEntry(title: profile.title + " · " + ToolLaunchesPane.abbreviated(profile.directory),
                                    symbol: ToolGlyph.symbol(profile), checked: selection.toolID == profile.name) {
                        selection.toolID = profile.name
                    }
                }) {
                    HStack(spacing: 12) {
                        if let target {
                            ToolGlyph(profile: target.profile, size: 34)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: target.profile.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                                Text(verbatim: ToolLaunchesPane.abbreviated(target.profile.directory))
                                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                        } else {
                            Image(systemName: "terminal")
                                .font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                                .frame(width: 34, height: 34)
                                .background(.primary.opacity(0.06), in: .rect(cornerRadius: 10, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.primary.opacity(0.06)))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Choose a saved tool").font(.system(size: 13, weight: .semibold))
                                Text("Select the tool you want to review or launch.")
                                    .font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 8)
                        if let target {
                            let state = ToolState(target, helperReady: true)
                            HStack(spacing: 6) {
                                StatusDot(state: state)
                                Text(verbatim: state == .ready ? String(localized: "Ready") : target.availability.title)
                                    .font(.system(size: 11)).foregroundStyle(.secondary)
                            }.fixedSize()
                        }
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 12).frame(minHeight: 58)
                    .background(Color.panelStrong, in: .rect(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.panelEdge))
                    .overlay {
                        if toolSelectionHovered {
                            RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.primary.opacity(0.025))
                        }
                    }
                    .contentShape(.rect(cornerRadius: 14))
                }
                .onHover { toolSelectionHovered = $0 }
                .accessibilityLabel("Saved tool")
                .accessibilityValue(Text(verbatim: target.map {
                    $0.profile.title + " · " + ToolLaunchesPane.abbreviated($0.profile.directory)
                } ?? String(localized: "No tool selected")))
                if let target, target.availability == .ready {
                    Label { Text(verbatim: target.keys.map(\.name).joined(separator: " · ")) } icon: { Image(systemName: "key") }
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                } else if let target {
                    let state = ToolState(target, helperReady: true)
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(verbatim: state.explanation(target)).font(.system(size: 11)).foregroundStyle(.secondary)
                        Button("Open Secrets") { dismiss(); model.requestedToolSelection = target.id; model.requestedSection = .toolLaunches }
                            .buttonStyle(.appSecondarySmall)
                    }
                }
            }
        } else if selection.reference != nil, !profiles.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                footnote("No saved tool uses the selected keys. Set up a tool to continue.")
                if step != .tool {
                    Button("Set Up Tool…") { step = .tool }.buttonStyle(.appSecondarySmall)
                } else {
                    Button("Open Secrets") { dismiss(); model.requestedSection = .toolLaunches }.buttonStyle(.appSecondarySmall)
                }
            }
        } else if step != .tool {
            status(symbol: "exclamationmark.circle.fill", tint: .orange, title: "No saved tool yet", note: "Set one up in step 2 first.")
        }
    }

    // MARK: Building blocks

    private func lead(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func footnote(_ text: LocalizedStringKey) -> some View {
        Label { Text(text) } icon: { Image(systemName: "info.circle") }
            .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func sectionLabel(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).textCase(.uppercase).tracking(0.4)
    }

    private func card(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 14) { content() }
            .padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.panelStrong, in: .rect(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.panelEdge))
    }

    private func status(symbol: String, tint: Color, title: LocalizedStringKey, note: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(note).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func numbered(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: String(number)).font(.system(size: 10, weight: .semibold)).monospacedDigit()
                .frame(width: 18, height: 18).overlay(Circle().strokeBorder(.primary.opacity(0.2)))
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                .accessibilityHidden(true)
            Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func tip(_ symbol: String, _ title: LocalizedStringKey, _ note: LocalizedStringKey) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: 26, height: 26).background(.primary.opacity(0.05), in: .rect(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text(note).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }.padding(.horizontal, 14).padding(.vertical, 11)
    }

    private func disclosure(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> some View) -> some View {
        let body = content()
        return DisclosureGroup(title) {
            VStack(alignment: .leading, spacing: 10) { body }
                .font(.system(size: 12)).foregroundStyle(.secondary).padding(.top, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }.font(.system(size: 12))
    }

    @ViewBuilder private func childSheet(_ child: Sheet) -> some View {
        switch child {
        case .newKey:
            EditItemSheet(mode: .create(.secureNote), prefill: .init(apiKey: true), onSaved: { accountID, itemID in
                selection = ToolGuideSelection(reference: .init(accountID: accountID, itemID: itemID), profiles: profiles)
                guard let item = model.savedToolKey(.init(account: accountID, item: itemID)) else {
                    error = String(localized: "This key is unavailable")
                    return
                }
                guard !item.reprompt else {
                    error = String(localized: "Tool launches don't yet support this item's additional master-password prompt. Its protection will not be bypassed.")
                    return
                }
                setupAfterPicker = step == .tool
                step = .tool
            })
        case .importFile:
            EnvKeyImportSheet(onImported: {
                selection = ToolGuideSelection(reference: $0, profiles: profiles)
                step = .tool
            }, onSavedTool: saved)
        case .keyPicker:
            ToolKeyPicker(create: { createAfterPicker = true; sheet = nil }) { choice in
                setupAfterPicker = step == .tool
                selection = ToolGuideSelection(reference: .init(accountID: choice.id.account, itemID: choice.id.item), profiles: profiles)
                step = .tool; sheet = nil
            }
        case .setup:
            if let reference = selection.reference { ToolLaunchSetup(reference: reference, onSaved: saved) }
        case .helper: TerminalHelperSetup()
        case .export:
            if let target { EnvReferenceExport(profile: target.profile) }
        }
    }
    private func saved(_ profile: SecretsProfile) { selection.saved(profile); step = .helper }
    private func childClosed() {
        helperCheck += 1
        if createAfterPicker { createAfterPicker = false; sheet = .newKey; return }
        if setupAfterPicker { setupAfterPicker = false; if keyReady { sheet = .setup } }
    }
    private func copyLaunch() {
        guard toolReady, let command = target?.launchCommand(helper: helper) else { return }
        model.copyPlain(command)
    }
}

private extension ToolGuide.Step {
    var guideLabel: String {
        switch self {
        case .key: String(localized: "Key")
        case .tool: String(localized: "Tool")
        case .helper: String(localized: "Helper")
        case .launch: String(localized: "Launch")
        case .daily: String(localized: "Next time")
        }
    }
    var guideTitle: String {
        switch self {
        case .key: String(localized: "Save a key in your vault")
        case .tool: String(localized: "Choose the tool that needs this key")
        case .helper: String(localized: "Connect your terminal")
        case .launch: String(localized: "Start your first approved launch")
        case .daily: String(localized: "Use the tool again")
        }
    }
}

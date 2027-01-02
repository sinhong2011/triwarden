import SwiftUI
import SecretsAgent

/// Reference-only presentation shared by the live panel and synthetic visual previews.
struct SecretsApprovalView: View {
    static let practiceHeight: CGFloat = 380
    let prompt: SecretsController.Prompt
    var authenticating = false
    var deny: () -> Void
    var allow: (SecretsGrantDuration) -> Void
    @State private var helperExpanded = false
    @State private var duration: SecretsGrantDuration = .once

    init(prompt: SecretsController.Prompt, authenticating: Bool = false, deny: @escaping () -> Void,
         allow: @escaping (SecretsGrantDuration) -> Void, initialDuration: SecretsGrantDuration = .once) {
        self.prompt = prompt; self.authenticating = authenticating; self.deny = deny; self.allow = allow
        _duration = State(initialValue: initialDuration)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    keysGroup
                    commandGroup
                    if !prompt.isPractice { caveats }
                }
                .padding(.horizontal, 24).padding(.top, 26).padding(.bottom, 20)
            }
            .thinScroller()
            footer
        }
        .frame(minWidth: 540, maxWidth: .infinity, minHeight: prompt.isPractice ? Self.practiceHeight : 520, maxHeight: .infinity)
        .background { WindowBackdrop() }
    }

    /// Who is asking, for which tool: the question the user answers.
    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            ToolGlyph(profile: prompt.request.profile, size: 46)
            VStack(alignment: .leading, spacing: 5) {
                Group {
                    if prompt.isPractice { Text("Allow the practice tool to use a sample key?") }
                    else if hasOtherFields { Text("Start \(Text(verbatim: prompt.request.profile.title)) with these credentials?") }
                    else { Text("Start \(Text(verbatim: prompt.request.profile.title)) with your keys?") }
                }.font(.system(size: 17, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) {
                    if prompt.isPractice {
                        Label("Setup Guide", systemImage: "graduationcap")
                    } else if let caller = prompt.caller {
                        Label { Text(verbatim: caller.label) } icon: { Image(systemName: "terminal") }
                    } else {
                        Label("Launcher not verified", systemImage: "questionmark.circle").foregroundStyle(.orange)
                    }
                    if !prompt.isPractice {
                        Text(verbatim: "·").foregroundStyle(.tertiary)
                        Text(verbatim: ToolLaunchesPane.abbreviated(prompt.request.launch.directory))
                            .lineLimit(1).truncationMode(.middle)
                    }
                }.font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
    }

    /// Keys from one account name it once, under the group; mixed accounts name it on each row.
    private var sharedAccount: String? {
        let accounts = Set(requestedKeys.map(\.account))
        return accounts.count == 1 ? accounts.first : nil
    }

    private var hasOtherFields: Bool { requestedKeys.contains { $0.source != .apiKey } }

    private var keysGroup: some View {
        let title: LocalizedStringKey = hasOtherFields ? "Credentials" : (requestedKeys.count == 1 ? "1 key" : "\(requestedKeys.count) keys")
        return group(title, note: prompt.isPractice ? nil : sharedAccount.map { String(localized: "From \($0)") }) {
            ForEach(requestedKeys) { credential in
                HStack(spacing: 12) {
                    Image(systemName: "key.fill").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(.primary.opacity(0.05), in: .rect(cornerRadius: 8, style: .continuous))
                        .accessibilityHidden(true)
                    let source = credentialSource(credential)
                    let variable = Text(verbatim: credential.variable)
                        .font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(.secondary)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.primary.opacity(0.05), in: .rect(cornerRadius: 6, style: .continuous))
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            source.frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
                            variable.fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            source
                            variable.fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .accessibilityElement(children: .combine)
                if credential.id != requestedKeys.last?.id { Divider().opacity(0.4).padding(.leading, 52) }
            }
        }
    }

    private func credentialSource(_ credential: SecretsController.Prompt.Credential) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: credential.name).font(.system(size: 13, weight: .medium))
            if !prompt.isPractice {
                Text(verbatim: credential.source.label).font(.system(size: 12, weight: .medium))
            }
            if sharedAccount == nil {
                Text(verbatim: credential.account).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    private var commandGroup: some View {
        group("Runs") {
            if prompt.isPractice {
                DisclosureGroup(isExpanded: $helperExpanded) {
                    commandRows
                } label: {
                    HStack {
                        Text("Practice tool").font(.system(size: 13, weight: .medium))
                        Spacer()
                        Text("Details").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal, 14).padding(.vertical, 12)
            } else {
                commandRows
                Divider().opacity(0.4).padding(.leading, 14)
                DisclosureGroup(isExpanded: $helperExpanded) {
                    Text(verbatim: prompt.helper)
                        .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                } label: {
                    Text("Requested by").font(.system(size: 12)).foregroundStyle(.secondary)
                }.padding(.horizontal, 14).padding(.vertical, 9)
            }
        }
    }

    @ViewBuilder private var commandRows: some View {
        row("Program", prompt.request.launch.executable.path)
        ForEach(Array(prompt.request.profile.arguments.enumerated()), id: \.offset) { index, argument in
            Divider().opacity(0.4).padding(.leading, 14)
            row("Argument \(index + 1)", argument.isEmpty ? String(localized: "(empty argument)") : argument)
        }
        Divider().opacity(0.4).padding(.leading, 14)
        row("In folder", prompt.request.launch.directory)
    }

    private var caveats: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("A terminal or an AI agent may have asked for this launch. Allow it only if you just started it.", systemImage: "info.circle")
            Text("The tool and anything it starts can read and keep these credentials. Locking Triwarden can't take them back, and approving doesn't check the project's code.")
                .padding(.leading, 20)
        }
        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 4)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if prompt.isPractice {
                Text("Only the built-in tool receives this sample key. Your vault and permissions stay unchanged.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if prompt.caller != nil {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 14) {
                        Text("Allow for").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        AppSegmented(options: [(.once, "Once"), (.tenMinutes, "10 minutes"), (.untilLock, "Until lock")],
                                     selection: $duration, compact: true)
                            .frame(maxWidth: 260)
                            .accessibilityLabel("How long to allow")
                            .accessibilityIdentifier("secretsApprovalDuration")
                            .disabled(authenticating)
                    }
                    Text(durationDescription).font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Only this launch can be allowed, because the terminal or launcher that asked could not be verified.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                DeadlineCountdown(deadline: prompt.deadline, duration: SecretsController.approvalTimeout)
                // Drops out rather than wrapping when the card is narrow; the button's help keeps it.
                ViewThatFits(in: .horizontal) {
                    Label(authenticationMessage, systemImage: prompt.confirmedByUnlock(duration) ? "lock.open" : "touchid")
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    if prompt.confirmedByUnlock(duration) {
                        Label("Unlocked", systemImage: "lock.open")
                            .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    }
                    Color.clear.frame(width: 0, height: 0)
                }
                Spacer(minLength: 8)
                Button("Deny", action: deny).buttonStyle(.appSecondary).keyboardShortcut(.cancelAction)
                Button { allow(prompt.caller == nil ? .once : duration) } label: {
                    HStack(spacing: 6) {
                        if authenticating { ProgressView().controlSize(.small).tint(.white) }
                        Text(allowTitle)
                        if prompt.confirmedByUnlock(duration) {
                            Image(systemName: "return").font(.system(size: 11, weight: .semibold)).accessibilityHidden(true)
                        }
                    }
                }.buttonStyle(.appPrimary).disabled(authenticating).help(Text(authenticationMessage))
                    .keyboardShortcut(prompt.confirmedByUnlock(duration) ? .defaultAction : nil)
            }
        }
        .padding(.horizontal, 24).padding(.top, 14).padding(.bottom, 16)
        .background(alignment: .top) { Divider().opacity(0.5) }
    }

    private func group<Content: View>(_ title: LocalizedStringKey, note: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .textCase(.uppercase).tracking(0.4)
                if let note {
                    Text(verbatim: note).font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }.padding(.leading, 4)
            VStack(alignment: .leading, spacing: 0) { content() }
                .background(Color.panelStrong, in: .rect(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.panelEdge))
        }
    }

    private var requestedKeys: [SecretsController.Prompt.Credential] {
        if !prompt.credentials.isEmpty { return prompt.credentials }
        return [.init(name: prompt.credential, account: prompt.account,
                      source: .init(field: prompt.request.profile.field, isAPIKey: prompt.isPractice),
                      variable: prompt.request.profile.variable)]
    }

    private var authenticationMessage: LocalizedStringKey {
        if prompt.confirmedByUnlock(duration) { return "You just unlocked Triwarden for this, so macOS won't ask again." }
        return authenticating ? "Waiting for macOS…" : "Touch ID or your Mac password"
    }

    private var allowTitle: LocalizedStringKey {
        switch prompt.caller == nil ? .once : duration {
        case .once: prompt.confirmedByUnlock(.once) ? "Allow Once" : "Allow Once…"
        case .tenMinutes: "Allow for 10 Minutes…"
        case .untilLock: "Allow Until Lock…"
        }
    }

    private var durationDescription: LocalizedStringKey {
        switch duration {
        case .once: "Triwarden asks again the next time this tool starts."
        case .tenMinutes: "Starts from this same terminal window won't ask again for 10 minutes, or until the vault locks. End it early in Access."
        case .untilLock: "Starts from this same terminal window won't ask again until the vault locks. End it early in Access."
        }
    }

    private func row(_ title: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(width: 92, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: value)
                .font(.system(size: 12, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }
}

struct SecretsApprovalPanelContent: View {
    @Bindable var controller: SecretsController
    var body: some View {
        Group {
            if let prompt = controller.pending {
                SecretsApprovalView(prompt: prompt, authenticating: controller.authenticating,
                                    deny: controller.deny, allow: { controller.allow($0, for: prompt.request.nonce) }, initialDuration: initialDuration)
                    .id(prompt.request.nonce)
            } else {
                Color.clear
            }
        }
        .modifier(LiveAppearance())
        .modifier(ReducedMotionPolicy())
    }

    private var initialDuration: SecretsGrantDuration {
        #if DEBUG
        controller.selfTestInitialDuration
        #else
        .once
        #endif
    }
}

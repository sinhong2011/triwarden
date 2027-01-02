import SwiftUI

/// One-time code setup lives on the Codes page. The QR label suggests logins,
/// but only the user's selection can determine where the key will be stored.
struct AddCodeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let scope: CodeSetupScope
    let copy: (VaultItem, String) -> Void

    @State private var secret = ""
    @State private var query = ""
    @State private var selection: CodeLogin?
    @State private var offscreenSelection: CodeLogin.ID?
    @State private var scan = QRScanner.Scan.idle
    @State private var scannedInput: CodeSetupInput?
    @State private var changingSetup = false
    @State private var saving = false
    @State private var creating = false
    @State private var prompt: AppModel.RepromptRequest?
    @State private var problem: String?
    @State private var visible = false
    @FocusState private var keyFocused: Bool
    @FocusState private var searchFocused: Bool

    private var input: CodeSetupInput? {
        if let scannedInput, scannedInput.secret == secret { return scannedInput }
        return CodeSetupInput(secret)
    }
    private var items: [VaultItem] { scope.items(in: model.items) }

    private func candidates(_ setup: CodeSetupInput?) -> [CodeLogin] {
        CodeLogin.results(in: items, issuer: setup?.issuer, account: setup?.account, query: query)
    }

    var body: some View {
        let setup = input
        let rows = candidates(setup)
        let locations = CodeLogin.Locations(rows)
        let chosen = selection.flatMap { rows.contains($0) ? $0 : nil }
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                setupField(setup)
                loginPicker(rows, chosen: chosen, locations: locations)
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
                } else if selection != nil && chosen == nil {
                    Text("This login changed. Choose it again before saving.").font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(20)
            .disabled(scan.capturingImage || saving)
            FormFooter(action: "Save & Copy Code", busy: saving, disabled: setup == nil || chosen == nil || scan.active,
                       cancel: { dismiss() }, submit: { confirm() }) {
                if let chosen, offscreenSelection == chosen.id {
                    // Keep the account being edited visible when browsing a long list.
                    Text(verbatim: [chosen.name, chosen.username ?? chosen.host].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 12, weight: .medium)).lineLimit(2).truncationMode(.middle)
                        .help(location(chosen, full: true))
                } else if let destination = chosen ?? (locations.shared ? rows.first : nil) {
                    Label {
                        Text(verbatim: location(destination)).lineLimit(2).truncationMode(.middle)
                    } icon: { Image(systemName: "folder") }
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .help(location(destination, full: true))
                }
            }
            .disabled(saving)
        }
        .frame(width: 520)
        .background { WindowBackdrop() }
        .onChange(of: secret) { old, new in
            // Typing a manual key may follow the choice of login. A new QR
            // label or clearing a key requires a fresh choice.
            if new.isEmpty || old.contains("://") || new.contains("://") { selection = nil }
            if new != scannedInput?.secret { scannedInput = nil }
            changingSetup = false
            problem = nil
        }
        .interactiveDismissDisabled(saving)
        .onAppear { visible = true; keyFocused = true }
        .onDisappear { visible = false; secret = ""; scannedInput = nil; scan = .idle; prompt = nil; selection = nil }
        .onChange(of: model.sessions.map(ObjectIdentifier.init)) { _, _ in dismiss() }
        .onChange(of: model.isUnlocked) { _, open in if !open { dismiss() } }
        .sheet(item: $prompt) { request in
            RepromptSheet(item: request.item) {
                guard prompt?.id == request.id else { return }
                prompt = nil
                request.action()
            }
        }
        .sheet(isPresented: $creating) {
            // Leave the key in this sheet. The new login must be reviewed here
            // before attaching a code just like any existing login.
            EditItemSheet(mode: .create(.login), prefill: .init(
                name: setup?.issuer ?? "", username: setup?.account ?? "",
                accountIDs: scope.accountIDs, vaultKeys: scope.vaultKeys.map(Array.init)
            ), onSaved: { account, id in
                query = ""
                problem = nil
                selection = candidates(input).first { !$0.hasCode && $0.id == .init(accountID: account, itemID: id) }
            })
        }
    }

    @ViewBuilder private func setupField(_ setup: CodeSetupInput?) -> some View {
        let label = [setup?.issuer, setup?.account].compactMap { $0 }.joined(separator: " · ")
        if label.isEmpty || changingSetup {
            FormHeader(symbol: "clock.badge.checkmark", title: "Add One-Time Code",
                       subtitle: "Scan a QR code or paste a setup key to add a code to a login.")
            HStack(spacing: 8) {
                SecureField("Setup key", text: $secret, prompt: Text("Paste the site's setup key"))
                    .focused($keyFocused)
                    .textFieldStyle(SoftFieldStyle(trailingInset: setup == nil ? 0 : 22))
                    .accessibilityIdentifier("codeSetupKey")
                    .overlay(alignment: .trailing) {
                        if setup != nil {
                            Image(systemName: "checkmark").foregroundStyle(Color.brand).padding(.trailing, 12)
                        }
                    }
                QRScanButton(scan: $scan, problem: $problem, canScan: { visible && model.isUnlocked && !saving }) { input in
                    scannedInput = input
                    secret = input.secret
                    selection = nil
                    query = ""
                    keyFocused = false
                    changingSetup = false
                }
                .accessibilityIdentifier("codeSetupScan")
            }
            if setup == nil, !secret.isEmpty {
                Group {
                    if secret.lowercased().contains("://") {
                        Text("That doesn't look like a valid one-time code secret.")
                    } else {
                        Text("Paste the setup key, not a short verification code.")
                    }
                }
                .font(.callout).foregroundStyle(.orange)
            }
        } else {
            // A decoded label belongs in the heading. A masked URL in a second
            // row tells the user nothing about the login they need to choose.
            HStack(spacing: 12) {
                FormHeader(symbol: "clock.badge.checkmark", title: "Add One-Time Code", subtitle: "\(label)")
                    .lineLimit(2).truncationMode(.middle).help(label)
                Spacer(minLength: 0)
                Button("Change…") { changingSetup = true; keyFocused = true }
                    .buttonStyle(.appSecondarySmall)
            }
        }
    }

    private func loginPicker(_ rows: [CodeLogin], chosen: CodeLogin?, locations: CodeLogin.Locations) -> some View {
        let emptyVault = query.isEmpty && rows.isEmpty
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if emptyVault {
                    Text("No logins in this vault yet.").foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                } else {
                    WorkspaceSearchField(prompt: "Search logins", text: Binding(
                        get: { query },
                        set: { query = $0; selection = nil; problem = nil }
                    ), focused: $searchFocused) {
                        moveSelection(in: rows, forward: true)
                    }
                    .accessibilityIdentifier("codeLoginSearch")
                    .onKeyPress(.upArrow) {
                        moveSelection(in: rows, forward: false)
                        return .handled
                    }
                }
                Button { creating = true } label: { Label("New Login", systemImage: "plus") }
                    .buttonStyle(.appSecondarySmall)
                    .disabled(scope.accountIDs.isEmpty || scope.vaultKeys?.isEmpty == true)
            }
            if !emptyVault {
                loginResults(rows, chosen: chosen, locations: locations)
            }
        }
    }

    private func moveSelection(in rows: [CodeLogin], forward: Bool) {
        guard let next = CodeLogin.next(in: rows, after: selection, forward: forward) else { return }
        selection = next
        problem = nil
    }

    private func loginResults(_ rows: [CodeLogin], chosen: CodeLogin?, locations: CodeLogin.Locations) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { login in
                        loginRow(login, selected: chosen?.id == login.id, locations: locations)
                            .onScrollVisibilityChange(threshold: 0.6) { visible in
                                if visible, offscreenSelection == login.id { offscreenSelection = nil }
                                if !visible, selection?.id == login.id { offscreenSelection = login.id }
                            }
                    }
                }
                .padding(6)
            }
            .thinScroller()
            .frame(minHeight: 124, maxHeight: 260)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color.panel, in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.panelEdge).allowsHitTesting(false))
            .overlay {
                if rows.isEmpty {
                    Text("No Results").foregroundStyle(.secondary)
                }
            }
            .accessibilityLabel(Text("Choose a login"))
            .onChange(of: rows.first?.id) { _, first in
                if let first { proxy.scrollTo(first, anchor: .top) }
            }
            .onChange(of: chosen?.id) { _, id in if let id { proxy.scrollTo(id) } }
        }
    }

    @ViewBuilder private func loginRow(_ login: CodeLogin, selected: Bool, locations: CodeLogin.Locations) -> some View {
        let context = location(login, differences: locations)
        let detail = [login.name, login.username, login.host, location(login, full: true)]
            .compactMap { $0 }.joined(separator: " · ")
        let label = HStack(spacing: 10) {
            LoginIdentityLabel(name: login.name, username: login.username, host: login.host, query: query)
            Spacer(minLength: 0)
            if !context.isEmpty {
                Text(verbatim: context).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).multilineTextAlignment(.trailing)
                    .frame(maxWidth: 164, alignment: .trailing)
            }
            if login.hasCode {
                Label("Already has a code", systemImage: "clock.badge.checkmark")
                    .font(.system(size: 11)).fixedSize()
            } else if selected {
                Image(systemName: "checkmark").font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color.brand).accessibilityHidden(true)
            } else if login.recommended {
                Text("Recommended").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            }
        }
        .padding(9)
        .background { VaultRowBackground(isSelected: selected, hovered: false) }
        .animation(Motion.animation(.snappy(duration: 0.18)), value: selected)
        .contentShape(.rect)

        if login.hasCode {
            label.foregroundStyle(.secondary).accessibilityElement(children: .combine).help(detail)
        } else {
            Button {
                selection = login
                problem = nil
            } label: { label }
            .buttonStyle(.hover(cornerRadius: 13))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(detail)
        }
    }

    private func location(_ login: CodeLogin, differences: CodeLogin.Locations? = nil, full: Bool = false) -> String {
        let session = model.session(for: login.id.accountID)
        let vault = login.organizationID.map { id in session?.organizations.first { $0.id == id }?.name ?? id }
            ?? String(localized: "My vault")
        var parts: [String] = []
        if differences?.vaultsDiffer ?? true { parts.append(vault) }
        if differences?.foldersDiffer ?? true, let folder = login.folderName { parts.append(folder) }
        let path = parts.joined(separator: " · ")
        guard let session, full || (differences?.accountsDiffer ?? (scope.accountIDs.count > 1)) else { return path }

        let email = session.account.email
        let server = session.account.serverSummary
        let sharedEmail = model.sessions.contains { $0.id != session.id && $0.account.email == email }
        let account: String
        if full || (sharedEmail && differences == nil) {
            account = email + " · " + server
        } else {
            // Two accounts on different servers can use the very same email.
            account = sharedEmail ? server : email
        }
        return path.isEmpty ? account : path + "\n" + account
    }

    private func confirm() {
        guard !saving, !scan.active, prompt == nil, let setup = input, let login = selection,
              let item = login.target(in: items) else { return }
        guard let session = model.session(for: login.id.accountID) else {
            problem = String(localized: "Couldn't read the vault. Sync, then try again.")
            return
        }
        // A local sheet keeps the key and the selected login in place if verification is cancelled.
        if item.reprompt {
            prompt = .init(item: item) { save(setup, login: login, session: session) }
        } else {
            save(setup, login: login, session: session)
        }
    }

    private func save(_ setup: CodeSetupInput, login: CodeLogin, session: AccountSession) {
        guard !saving, visible, selection == login, setup == input else { return }
        saving = true
        problem = nil
        Task { @MainActor in
            defer { saving = false }
            let result = await CodeSave.add(setup, to: login, in: session, currentItems: {
                guard visible, model.isUnlocked, model.session(for: login.id.accountID) === session else { return [] }
                return items
            }, refresh: {
                try await session.reload([login.id.itemID])
            }, write: { edit in
                await model.updateItemResult(login.id.itemID, edit: edit, accountID: login.id.accountID)
            }, copy: copy)
            guard visible, model.session(for: login.id.accountID) === session else { return }
            switch result {
            case .copied, .unconfirmed, .pendingSync:
                // The existing save flow offers a read-only Sync Now action for uncertain writes.
                dismiss()
            case .savedWithoutCopy:
                dismiss()
                model.flash(String(localized: "Saved. Check the code in your vault before copying."))
            case .changed:
                selection = nil
                problem = String(localized: "This login changed. Choose it again before saving.")
            case .refreshFailed:
                problem = String(localized: "Couldn't read the vault. Sync, then try again.")
            case .failed:
                problem = String(localized: "Couldn't save the code. Check your connection and permission to edit this login.")
            }
        }
    }
}

import SwiftUI

/// A pending login belongs to the user until they decide, even if they clear the bell.
/// This row is shared by the menu bar and the vault so either can finish a browser save.
struct PendingLoginRow: View {
    @Environment(AppModel.self) private var model
    let save: PendingLoginSave
    @State private var selection: String?
    @State private var draft: PendingLoginSave.Destination?

    private var location: PendingLoginSave.Destination { adding ? draft ?? save.location : save.location }
    private var session: AccountSession? { model.session(for: location.accountID) }
    private var valid: Bool { location.isAvailable(in: session?.folders) }
    private var editing: Bool { adding && (draft != nil || !valid) }
    private var canChange: Bool { adding && (model.sessions.count > 1 || session?.folders.isEmpty == false || editing) }
    private var expanded: Bool { save.requiresChoice || canChange }

    private var newOnly: Bool { save.choices?.isEmpty == true }
    private var choice: String? {
        guard save.requiresChoice else { return nil }
        return newOnly ? "" : selection ?? save.loginChoice
    }
    private var selected: PendingLoginSave.Choice? { save.choices?.first { $0.id == choice } }
    private var adding: Bool { save.action(for: choice) == .add }
    private var canSubmit: Bool {
        if adding { return valid }
        if save.isUpdate { return session != nil }
        return selected != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: adding ? "key.fill" : "key.horizontal")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: save.title).font(.system(size: 12, weight: .medium)).lineLimit(2)
                    Text(verbatim: save.login).font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle)
                    if !editing, (adding || save.isUpdate), let destination = save.destination {
                        Text(verbatim: destination).font(.system(size: 11)).foregroundStyle(.secondary)
                            .lineLimit(2).truncationMode(.middle).help(Text(verbatim: destination))
                    }
                }
                Spacer(minLength: 0)
                if !expanded { buttons }
            }
            if newOnly {
                Text("This login is unavailable.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if save.requiresChoice { loginMenu }
            if editing { destinationEditor }
            if expanded {
                HStack(spacing: 8) {
                    if canChange && !editing {
                        Button("Change Destination…") { draft = save.location }
                            .buttonStyle(.borderless).font(.system(size: 12))
                            .accessibilityIdentifier("changeLoginDestination")
                    } else if editing && save.location.isAvailable(in: model.session(for: save.accountID)?.folders) {
                        Button("Cancel") { draft = nil }.buttonStyle(.borderless).font(.system(size: 12))
                    }
                    Spacer(minLength: 0)
                    buttons
                }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .accessibilityIdentifier("inbox-note-login-save-" + save.id)
    }

    @ViewBuilder private var destinationEditor: some View {
        if model.sessions.count > 1 || session == nil || location.accountID != save.accountID {
            SoftMenu(options: model.sessions.map { ($0.id, $0.account.email + " · " + $0.account.serverSummary) },
                     selection: Binding(get: { location.accountID }, set: { id in
                         var next = location
                         next.choose(account: id, folder: nil)
                         draft = next
                     }), placeholder: "Choose an account", accessibilityLabel: "Account")
                .accessibilityIdentifier("pendingAccount")
        }
        if let session {
            FolderCascader(folders: session.folders, selection: Binding(get: { location.folderID }, set: { folder in
                draft = .init(accountID: session.id, folderID: folder)
            }))
            .accessibilityIdentifier("pendingFolder")
        }
        if !valid {
            Text(session == nil ? "Unlock this account or choose a different one." : "Choose another folder.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private var loginMenu: some View {
        VStack(alignment: .leading, spacing: 5) {
            SoftMenu(options: (save.choices ?? []).map { (Optional($0.id), $0.name + " · " + $0.detail) }
                     + [(Optional(""), String(localized: "Save as New"))],
                     selection: Binding(get: { choice }, set: { selection = $0 }),
                     placeholder: "Choose…", accessibilityLabel: "Choose a login to update")
                .accessibilityIdentifier("pendingLoginChoice")
            if let selected {
                Text(verbatim: selected.detail).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !adding && choice != nil {
                Text("This login is unavailable.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        Button("Discard") { Task { await model.cli.answerSave(save.id, save: false) } }
            .buttonStyle(.appSecondarySmall)
        Button(newOnly ? "Save as New" : adding ? "Save" : "Update") {
            let token = choice, destination = adding ? location : nil
            Task {
                await model.cli.answerSave(save.id, save: true, accountID: destination?.accountID,
                    folderID: destination.map { $0.folderID ?? "" }, loginChoice: token)
            }
        }
        .buttonStyle(.appPrimarySmall).disabled(!canSubmit)
    }
}

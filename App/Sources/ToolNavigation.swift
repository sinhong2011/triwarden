import SecretsAgent
import SwiftUI

extension AppModel {
    func beginAPIKey(accountIDs: [String]? = nil) {
        guard showsAPIKeyTools else { return }
        var prefill = EditItemSheet.Prefill()
        prefill.apiKey = true
        prefill.accountIDs = accountIDs
        beginEditing(EditRequest(mode: .create(.secureNote), prefill: prefill))
    }

    func savedToolKey(_ reference: ToolBrowserIndex.Reference) -> VaultItem? {
        guard session(for: reference.account) != nil else { return nil }
        return reference.savedKey(in: items)
    }

    var toolKeyChoices: [ToolKeyChoice] {
        var unlocked = Set(sessions.map(\.id))
        #if DEBUG
        if previewUnlocked { unlocked.formUnion(accounts.map(\.id)) }
        #endif
        let labels = Dictionary(uniqueKeysWithValues: accounts.filter { unlocked.contains($0.id) }.map {
            ($0.id, $0.email + " · " + $0.serverSummary)
        })
        return ToolKeyChoice.options(items: items, accounts: labels)
    }

    func provideKeyToTool(_ item: VaultItem) {
        guard showsAPIKeyTools else { return }
        leaveNewItemForm {
            self.toolLaunchReference = ToolLaunchReference(accountID: item.accountId, itemID: item.id)
        }
    }

    func showToolsAndProjects() {
        guard showsAPIKeyTools else { return }
        leaveNewItemForm {
            self.requestedSection = .toolLaunches
            self.bringToFront()
        }
    }

    func showToolInSecrets(_ profile: SecretsProfile) {
        guard showsAPIKeyTools else { return }
        leaveNewItemForm {
            self.requestedToolSelection = profile.name
            self.requestedSection = .toolLaunches
            self.bringToFront()
        }
    }

    /// From the app menu or the palette: the same setup sheet as Secrets, over whatever page is open.
    func showHelperSetup() {
        guard showsAPIKeyTools else { return }
        dismissHelpPanels()
        showingHelperSetup = true
        bringToFront()
    }

    func showToolGuide() {
        guard showsAPIKeyTools, isUnlocked else { return }
        leaveNewItemForm {
            self.dismissHelpPanels()
            self.requestedSection = .toolLaunches
            self.showingToolGuide = true
            self.bringToFront()
        }
    }
}

import XCTest
import VaultwardenAPI

final class VaultListSearchTests: XCTestCase {
    private func key(_ id: String, account: String = "work", vault: String? = nil,
                     folder: String? = nil, favorite: Bool = false) -> VaultItem {
        var item = VaultItem(id: id, accountId: account, kind: .note, name: id,
                             username: nil, host: nil, password: nil, totp: nil, notes: nil, favorite: favorite)
        item.customFields = APIKeyTemplate.fields
        item.organizationId = vault
        item.folderName = folder
        return item
    }

    private let keys = SidebarSelection.section(.apiKeys)

    func testSwitchingFromLoginsOffersRecoveryAndKeepsTheAccountAndVault() throws {
        var login = key("login", vault: "store")
        login.kind = .login
        let selected = key("deploy", vault: "store")
        let items = [login, selected, key("deploy", account: "home", vault: "store"), key("personal")]
        let scope = VaultSelection(accountID: "work", vaultKeys: ["store"]).items(in: items)
        var search = VaultListSearch()
        search.filters.apply(try XCTUnwrap(SearchToken("type:login")))
        XCTAssertEqual(search.results(in: scope, section: .section(.all)).items, [login])
        let result = search.results(in: scope, section: keys)
        XCTAssertTrue(result.items.isEmpty)
        guard case .noResults(let retry) = result.apiKeyEmptyState else { return XCTFail("Expected filtered keys") }
        XCTAssertNil(retry.filters.type)
        let restored = retry.results(in: scope, section: keys)
        XCTAssertEqual(restored.items, [selected])
        XCTAssertNil(restored.apiKeyEmptyState)
    }

    func testNoActiveKeyInScopeOffersAddEvenWhenOtherVaultsHaveKeys() {
        var trash = key("removed")
        trash.isDeleted = true
        var archived = key("old")
        archived.archived = .now
        var note = key("ordinary note")
        note.customFields = []
        let all = [trash, archived, note, key("home", account: "home"), key("team", vault: "store")]
        let scope = VaultSelection(accountID: "work", vaultKeys: [VaultSelection.personalKey]).items(in: all)
        for search in [VaultListSearch(), VaultListSearch(filters: .init(type: .login), query: "token")] {
            let result = search.results(in: scope, section: keys)
            XCTAssertEqual(result.apiKeyEmptyState, .noKeys)
            XCTAssertTrue(result.items.isEmpty)
        }
    }

    func testRemovingIncompatibleFiltersRetainsMatchingTextFolderAndFavorites() {
        let target = key("Deploy staging", folder: "Projects/Mobile", favorite: true)
        let items = [target, key("Deploy prod", folder: "Projects"), key("Docs", favorite: true)]
        let filters = SearchFilters(type: .login, folder: "Projects", favorites: true,
                                    hasCode: true, hasPasskey: true, hasIssue: true)
        let result = VaultListSearch(filters: filters, query: "deploy").results(in: items, section: keys)
        guard case .noResults(let retry) = result.apiKeyEmptyState else { return XCTFail("Expected filtered keys") }
        XCTAssertEqual(retry, VaultListSearch(filters: .init(folder: "Projects", favorites: true), query: "deploy"))
        XCTAssertEqual(retry.results(in: items, section: keys).items, [target])
    }

    func testUnmatchedTextCanBeClearedWithoutRemovingCompatibleFilters() {
        let target = key("Build", favorite: true)
        let items = [target, key("Test")]
        let filters = SearchFilters(type: .note, favorites: true)
        let result = VaultListSearch(filters: filters, query: "missing").results(in: items, section: keys)
        guard case .noResults(let retry) = result.apiKeyEmptyState else { return XCTFail("Expected filtered keys") }
        XCTAssertEqual(retry, VaultListSearch(filters: filters))
        XCTAssertEqual(retry.results(in: items, section: keys).items, [target])
    }

    func testIndividuallyMatchingFiltersCannotLeaveRecoveryEmpty() {
        let target = key("Store", folder: "Work")
        let items = [target, key("Other", favorite: true)]
        let search = VaultListSearch(filters: .init(type: .note, folder: "Work", favorites: true))
        let result = search.results(in: items, section: keys)
        guard case .noResults(let retry) = result.apiKeyEmptyState else { return XCTFail("Expected filtered keys") }
        XCTAssertEqual(retry, VaultListSearch(filters: .init(type: .note, folder: "Work")))
        XCTAssertEqual(retry.results(in: items, section: keys).items, [target])
        XCTAssertNil(search.results(in: items, section: .section(.notes)).apiKeyEmptyState)
    }
}

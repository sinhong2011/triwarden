import SecretsAgent
import VaultwardenAPI
import XCTest

final class KeyRotationTests: XCTestCase {
    private typealias Reference = ToolBrowserIndex.Reference
    private let source = Reference(account: "work", item: "shared")
    private let replacement = Reference(account: "team", item: "new")

    private func tool(_ id: String, using key: Reference) -> SecretsProfile {
        SecretsProfile(name: id, accountID: key.account, itemID: key.item, field: .hidden(APIKeyTemplate.keyField),
                       variable: "SERVICE_KEY", executable: "/usr/bin/true", arguments: ["--project", id],
                       directory: "/tmp/\(id)", displayName: "Assistant")
    }

    private func binding(_ key: Reference, _ variable: String) -> SecretsBinding {
        SecretsBinding(accountID: key.account, itemID: key.item, field: .hidden(APIKeyTemplate.keyField), variable: variable)
    }

    private func key(_ reference: Reference, value: String) -> VaultItem {
        var item = VaultItem(id: reference.item, accountId: reference.account, kind: .note, name: "Service",
                             username: nil, host: nil, password: nil, totp: nil, notes: nil, favorite: false)
        item.customFields = [CustomField(name: APIKeyTemplate.keyField, value: value, kind: .hidden)]
        return item
    }

    func testOnlyExactAPIKeyBindingsChangeIncludingRepeatedAndPausedUses() throws {
        let otherAccount = Reference(account: "home", item: source.item)
        let otherItem = Reference(account: source.account, item: "other")
        var primary = tool("primary", using: source)
        primary.additionalBindings = [binding(source, "ALSO_KEY"), binding(otherAccount, "HOME_KEY")]
        var paused = tool("paused", using: otherItem)
        paused.enabled = false
        var custom = binding(source, "CUSTOM")
        custom.field = .hidden("another-field")
        paused.additionalBindings = [custom, binding(source, "EXTRA_KEY")]
        var password = tool("password", using: source)
        password.field = .password
        var differentField = tool("custom", using: source)
        differentField.field = custom.field
        let catalog = [primary, paused, password, differentField, tool("home", using: otherAccount), tool("other", using: otherItem)]
        let rotation = KeyRotation(source: source, profiles: catalog)
        XCTAssertEqual(rotation.tools.sorted { $0.name < $1.name }, [paused, primary])

        var expectedPrimary = tool("primary", using: replacement)
        expectedPrimary.additionalBindings = [binding(replacement, "ALSO_KEY"), binding(otherAccount, "HOME_KEY")]
        var expectedPaused = paused
        expectedPaused.additionalBindings = [custom, binding(replacement, "EXTRA_KEY")]
        let changes = try rotation.replacing(with: replacement, in: catalog)
        XCTAssertEqual(changes.sorted { $0.name < $1.name }, [expectedPaused, expectedPrimary])
    }

    func testReplacementAcceptsReorderingAndUnrelatedEditsButRejectsStaleReview() throws {
        let a = tool("a", using: source), b = tool("b", using: source)
        var unrelated = tool("unrelated", using: replacement)
        let rotation = KeyRotation(source: source, profiles: [a, unrelated, b])
        unrelated.directory = "/tmp/another"
        let changed = try rotation.replacing(with: replacement, in: [b, a, unrelated])
        XCTAssertEqual(changed.sorted { $0.name < $1.name }, [tool("a", using: replacement), tool("b", using: replacement)])

        var edited = a
        edited.arguments.append("--changed")
        XCTAssertThrowsError(try rotation.replacing(with: replacement, in: [edited, b, unrelated]))
        XCTAssertThrowsError(try rotation.replacing(with: replacement, in: [a, unrelated]))
        XCTAssertThrowsError(try rotation.replacing(with: replacement, in: [a, b, unrelated, tool("new", using: source)]))
        XCTAssertThrowsError(try rotation.replacing(with: source, in: [a, b, unrelated]))
        let empty = KeyRotation(source: source, profiles: [unrelated])
        XCTAssertThrowsError(try empty.replacing(with: replacement, in: [unrelated]))
    }

    func testKeyIdentityUsesAccountAndItemAndValuesUseExactUTF8Bytes() {
        let old = key(source, value: "caf\u{00E9}")
        XCTAssertThrowsError(try KeyRotation.validate(source: old, replacement: key(source, value: "different")))
        XCTAssertThrowsError(try KeyRotation.validate(source: old, replacement: key(replacement, value: "caf\u{00E9}")))
        // Swift considers these strings equal. The bytes supplied to the tool are different.
        let otherVault = Reference(account: "home", item: source.item)
        XCTAssertNoThrow(try KeyRotation.validate(source: old, replacement: key(otherVault, value: "cafe\u{0301}")))
    }

    func testUnavailableAndInvalidKeysAreRejectedOnEitherSide() {
        let old = key(source, value: "before"), new = key(replacement, value: "after")
        let edits: [(String, (inout VaultItem) -> Void)] = [
            ("reprompt", { $0.reprompt = true }), ("archived", { $0.archived = .now }),
            ("trashed", { $0.isDeleted = true }), ("login", { $0.kind = .login }),
            ("missing", { $0.customFields = [] }), ("visible", { $0.customFields[0].kind = .text }),
            ("duplicate", { $0.customFields.append(CustomField(name: APIKeyTemplate.keyField, value: "duplicate", kind: .hidden)) }),
            ("empty", { $0.customFields[0].value = "" }), ("NUL", { $0.customFields[0].value = "abc\0def" }),
            ("too many bytes", { $0.customFields[0].value = String(repeating: "é", count: 16_385) })
        ]
        for (reason, edit) in edits {
            var invalidOld = old, invalidNew = new
            edit(&invalidOld)
            edit(&invalidNew)
            XCTAssertThrowsError(try KeyRotation.validate(source: invalidOld, replacement: new), "source \(reason)")
            XCTAssertThrowsError(try KeyRotation.validate(source: old, replacement: invalidNew), "replacement \(reason)")
        }
        let limit = key(replacement, value: String(repeating: "é", count: 16_384))
        XCTAssertNoThrow(try KeyRotation.validate(source: old, replacement: limit))
    }

    func testEmptyReviewAndPausedToolCannotBeMarkedComplete() throws {
        let empty = KeyRotation.Progress(source: source, replacement: replacement, tools: [])
        XCTAssertFalse(empty.isCurrent(in: []))
        XCTAssertFalse(empty.allConfirmed)
        var paused = tool("paused", using: replacement)
        paused.enabled = false
        var progress = KeyRotation.Progress(source: source, replacement: replacement, tools: [paused])
        progress.recordDelivery(of: paused, revision: try paused.revision())
        progress.setConfirmed(true, for: paused.name)
        XCTAssertEqual(progress.status(for: paused.name), .updated)
        XCTAssertFalse(progress.allConfirmed)
    }

    func testOnlyExactDeliveredRevisionCanBeConfirmedForEachTool() throws {
        let old = tool("a", using: source)
        let a = tool("a", using: replacement), b = tool("b", using: replacement)
        var progress = KeyRotation.Progress(source: source, replacement: replacement, tools: [a, b])
        progress.setConfirmed(true, for: a.name)
        XCTAssertEqual(progress.status(for: a.name), .updated)
        progress.recordDelivery(of: old, revision: try old.revision())
        progress.recordDelivery(of: old, revision: try a.revision())
        progress.recordDelivery(of: a, revision: try old.revision())
        XCTAssertEqual(progress.status(for: a.name), .updated)
        progress.recordDelivery(of: a, revision: try a.revision())
        XCTAssertEqual(progress.status(for: a.name), .delivered)
        XCTAssertEqual(progress.status(for: b.name), .updated)
        progress.setConfirmed(true, for: a.name)
        XCTAssertEqual(progress.status(for: a.name), .confirmed)
        progress.recordDelivery(of: b, revision: try b.revision())
        XCTAssertFalse(progress.allConfirmed)
        progress.setConfirmed(true, for: b.name)
        XCTAssertTrue(progress.allConfirmed)
        progress.setConfirmed(false, for: a.name)
        XCTAssertEqual(progress.status(for: a.name), .delivered)
        XCTAssertFalse(progress.allConfirmed)
    }

    func testProgressRejectsRemovedOrChangedToolsAndNewUsesOfOldKey() {
        let a = tool("a", using: replacement), b = tool("b", using: replacement)
        let progress = KeyRotation.Progress(source: source, replacement: replacement, tools: [a, b])
        var other = tool("c", using: replacement)
        XCTAssertTrue(progress.isCurrent(in: [b, other, a]))
        XCTAssertFalse(progress.isCurrent(in: [a, other]))
        var edited = b
        edited.directory = "/tmp/changed"
        XCTAssertFalse(progress.isCurrent(in: [a, edited, other]))
        other.additionalBindings = [binding(source, "OLD_KEY")]
        XCTAssertFalse(progress.isCurrent(in: [a, b, other]))
    }

    func testResumeDoesNotConfirmDeliveryOrResetOtherChecks() throws {
        let ready = tool("ready", using: replacement)
        var paused = tool("paused", using: replacement)
        paused.enabled = false
        var progress = KeyRotation.Progress(source: source, replacement: replacement, tools: [ready, paused])
        progress.recordDelivery(of: ready, revision: try ready.revision())
        progress.setConfirmed(true, for: ready.name)
        XCTAssertThrowsError(try progress.resume("missing"))
        XCTAssertThrowsError(try progress.resume(ready.name))
        let resumed = try progress.resume(paused.name)
        XCTAssertEqual(resumed, tool("paused", using: replacement))
        XCTAssertFalse(progress.isCurrent(in: [ready, paused]))
        XCTAssertTrue(progress.isCurrent(in: [ready, resumed]))
        progress.recordDelivery(of: resumed, revision: try paused.revision())
        XCTAssertEqual(progress.status(for: resumed.name), .updated)
        XCTAssertEqual(progress.status(for: ready.name), .confirmed)
        progress.recordDelivery(of: resumed, revision: try resumed.revision())
        XCTAssertFalse(progress.allConfirmed)
        progress.setConfirmed(true, for: resumed.name)
        XCTAssertTrue(progress.allConfirmed)
    }

    func testReferenceLaunchRequiresExplicitExportAndFreshDeliveryForJustThatTool() throws {
        let old = tool("project", using: source)
        let rotation = KeyRotation(source: source, profiles: [old])
        let updated = try XCTUnwrap(rotation.replacing(with: replacement, in: [old]).first)
        let other = tool("other", using: replacement)
        var check = KeyRotation.Progress(source: source, replacement: replacement, tools: [updated, other])
        let previous = try EnvReferenceFile(profile: old)
        let destination = URL(fileURLWithPath: "/tmp/project with spaces/.env.triwarden")
        XCTAssertThrowsError(try previous.validate(against: updated))
        XCTAssertEqual(try check.testCommand(for: updated), try SavedToolCommands.launch(updated))
        for profile in [updated, other] {
            check.recordDelivery(of: profile, revision: try profile.revision())
            check.setConfirmed(true, for: profile.name)
        }
        XCTAssertTrue(check.allConfirmed)
        try check.useReferenceFile(true, for: updated)
        XCTAssertFalse(check.allConfirmed)
        XCTAssertNil(try check.testCommand(for: updated))
        XCTAssertEqual(check.status(for: other.name), .confirmed)
        XCTAssertEqual(try check.testCommand(for: other), try SavedToolCommands.launch(other))
        check.recordDelivery(of: updated, revision: try updated.revision())
        check.setConfirmed(true, for: updated.name)
        XCTAssertEqual(check.status(for: updated.name), .updated)

        // The test captures the save panel's output in memory. No project file is touched.
        var output = Data()
        try check.exportReferences(for: updated, to: destination) { output = $0 }
        try EnvReferenceFile(data: output).validate(against: updated)
        XCTAssertThrowsError(try previous.validate(against: updated))
        XCTAssertEqual(try check.testCommand(for: updated), "tw run --env-file '/tmp/project with spaces/.env.triwarden'")
        XCTAssertEqual(check.status(for: updated.name), .updated)
        check.recordDelivery(of: updated, revision: try updated.revision())
        XCTAssertEqual(check.status(for: updated.name), .delivered)
        XCTAssertFalse(check.allConfirmed)
        check.setConfirmed(true, for: updated.name)
        XCTAssertTrue(check.allConfirmed)
        try check.useReferenceFile(false, for: updated)
        XCTAssertEqual(try check.testCommand(for: updated), try SavedToolCommands.launch(updated))
        XCTAssertEqual(check.status(for: updated.name), .updated)
    }

    func testFailedOrStaleReferenceExportCannotChangeTheTestCommand() throws {
        let tool = tool("project", using: replacement)
        let destination = URL(fileURLWithPath: "/tmp/project/.env.triwarden")
        var check = KeyRotation.Progress(source: source, replacement: replacement, tools: [tool])
        XCTAssertThrowsError(try check.exportReferences(for: tool, to: destination) { _ in XCTFail("No opt-in") })
        try check.useReferenceFile(true, for: tool)
        var stale = tool
        stale.directory = "/tmp/another"
        XCTAssertThrowsError(try check.exportReferences(for: stale, to: destination) { _ in XCTFail("Stale tool") })
        XCTAssertThrowsError(try check.exportReferences(for: tool, to: destination) { _ in throw POSIXError(.ENOSPC) })
        XCTAssertNil(try check.testCommand(for: tool))
        try check.exportReferences(for: tool, to: destination) { _ in }
        let another = URL(fileURLWithPath: "/tmp/different/.env.triwarden")
        XCTAssertThrowsError(try check.exportReferences(for: tool, to: another) { _ in throw POSIXError(.ENOSPC) })
        XCTAssertEqual(try check.testCommand(for: tool), try EnvReferenceFile.launchCommand(for: destination))
    }

    func testReviewAndCancellationLeaveCatalogIntactAndOnlyReferencesAreWritten() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SecretsProfileStore(directory: root)
        let a = tool("a", using: source)
        var b = tool("b", using: .init(account: "other", item: source.item))
        b.additionalBindings = [binding(source, "EXTRA")]
        try store.save(a)
        let pin = try store.save(b)
        let before = try Data(contentsOf: store.fileURL)
        let review = KeyRotation(source: source, profiles: try store.loadAll())
        let old = key(source, value: "old-test-only"), new = key(replacement, value: "new-test-only")
        try KeyRotation.validate(source: old, replacement: new)
        let snapshot = try store.loadAll()
        let updates = try review.replacing(with: replacement, in: snapshot)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), before)
        try store.requireApprovedRevision(pin, profiles: snapshot)
        let updatedPin = try store.replace(updates, basedOn: snapshot)
        XCTAssertThrowsError(try store.requireApprovedRevision(pin))
        try store.requireApprovedRevision(updatedPin)
        let saved = try store.loadAll()
        XCTAssertEqual(saved[0].itemID, replacement.item)
        XCTAssertEqual(saved[1].itemID, b.itemID)
        XCTAssertEqual(saved[1].additionalBindings, [binding(replacement, "EXTRA")])
        XCTAssertTrue(saved.allSatisfy { $0.variables(using: old).isEmpty })
        let previousFile = try EnvReferenceFile(profile: b)
        XCTAssertThrowsError(try previousFile.validate(against: saved[1]))
        try EnvReferenceFile(profile: saved[1]).validate(against: saved[1])
        let file = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(file.contains("old-test-only"))
        XCTAssertFalse(file.contains("new-test-only"))
    }
}

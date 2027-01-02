import CoreImage
import TriCrypto
import XCTest

final class CodeSetupInputTests: XCTestCase {
    private let key = "JBSWY3DPEHPK3PXP"

    @MainActor
    func testScanReadsOnlyTheRequestedSourceAndNeverFallsBack() async throws {
        let window = "otpauth://totp/Site:alex?secret=\(key)"
        let clipboard = "otpauth://totp/Old:bob?secret=\(key)"
        let result = try await QRScanner.scan(from: .window, window: { [window] }, clipboard: {
            XCTFail("A window scan must never read the clipboard")
            return [clipboard]
        })
        XCTAssertEqual(result?.single?.secret, window)
        let copied = try await QRScanner.scan(from: .clipboard, window: {
            XCTFail("Clipboard scans cannot prompt for a window")
            return [window]
        }, clipboard: { [clipboard] })
        XCTAssertEqual(copied?.single?.secret, clipboard)
        do {
            _ = try await QRScanner.scan(from: .clipboard, window: {
                XCTFail("A failed clipboard scan must stay on the clipboard")
                return [window]
            }, clipboard: { throw QRScanner.Failure.noImage })
            XCTFail("Missing image should have a recovery message")
        } catch QRScanner.Failure.noImage {}
    }

    @MainActor
    func testCancellingWindowOrChoiceAndLockingPreserveTheOriginalInput() async throws {
        let old = try XCTUnwrap(CodeSetupInput(key))
        var field = old
        var state = QRScanner.Scan.capturing
        let cancelled = try await QRScanner.scan(from: .window, window: { nil }, clipboard: {
            XCTFail("Do not use another source on cancellation")
            return []
        })
        if let input = state.receive(cancelled) { field = input }
        XCTAssertFalse(state.active)
        XCTAssertEqual(field, old)

        let links = ["otpauth://totp/Site:alex?secret=\(key)", "otpauth://totp/Site:bob?secret=MZXW6YTBOI"]
        let result = try QRScanner.Result(payloads: links)
        state = .capturing
        if let input = state.receive(result) { field = input }
        XCTAssertTrue(state.active)
        let choice = try XCTUnwrap(state.choices.last)
        state = .idle // dismiss or lock
        if let input = state.choose(choice) { field = input }
        if let input = state.receive(result) { field = input }
        XCTAssertTrue(state.choices.isEmpty)
        XCTAssertEqual(field, old)

        state = .capturing
        XCTAssertNil(state.receive(try QRScanner.Result(payloads: links)))
        XCTAssertNil(state.choose(choice), "Rows from an old scan cannot apply to a new scan")
        let fresh = try XCTUnwrap(state.choices.last)
        XCTAssertEqual(state.choose(fresh)?.secret, links[1])
        XCTAssertFalse(state.active)
    }

    func testOnlyDistinctValidatedOTPLinksBecomeChoices() throws {
        let first = "otpauth://totp/Work:alex%40example.org?secret=\(key)&digits=8&period=60"
        let second = "OTPAUTH://TOTP/Other:bob?SECRET=MZXW6YTBOI"
        let invalid = ["https://example.org", "otpauth://hotp/Test?secret=\(key)", first + "&period=20", key]
        let single = try QRScanner.Result(payloads: invalid + [first, first])
        XCTAssertEqual(single.single?.secret, first)
        let multiple = try QRScanner.Result(payloads: invalid + [first, first, second])
        XCTAssertNil(multiple.single)
        XCTAssertEqual(multiple.choices.map(\.label), ["Work · alex@example.org", "Other · bob"])
        XCTAssertEqual(multiple.choices.compactMap { multiple.input(for: $0)?.secret }, [first, second])
        let sameLabel = try QRScanner.Result(payloads: [first, first.replacingOccurrences(of: key, with: "MZXW6YTBOI")])
        XCTAssertEqual(Set(sameLabel.choices.map(\.label)).count, 2)
        XCTAssertTrue(sameLabel.choices.allSatisfy { $0.label.contains("Work · alex@example.org") })
        for (payloads, expected) in [([], QRScanner.Failure.noCode), (["hello"], .notTwoStep),
                                     (["otpauth-migration://offline?data=fixture"], .migration), (invalid, .invalid)] {
            XCTAssertThrowsError(try QRScanner.Result(payloads: payloads)) { error in
                XCTAssertEqual(error as? QRScanner.Failure, expected)
            }
        }
    }

    func testQRLabelsNeverFallBackToRawLinksOrLeakedSetupKeys() throws {
        let another = "MZXW6YTBOI"
        let malicious = [
            "otpauth://totp/?secret=\(key)",
            "otpauth://totp/\(key)?secret=\(key)",
            "otpauth://totp/Work:alex?secret=\(key)&issuer=jbsw%20y3dp-ehpk%203pxp",
            "otpauth://totp/JBSWY3DP:EHPK3PXP?secret=\(key)",
            "otpauth://totp/Site:%3Fsecret%3D\(key)?secret=\(key)",
            "otpauth://totp/%E2%80%AEevil?secret=\(key)",
            "otpauth://totp/Other:\(another)?secret=\(key)",
            "otpauth://totp/?secret=\(another)"
        ]
        let result = try QRScanner.Result(payloads: malicious)
        XCTAssertEqual(result.choices.count, malicious.count)
        for choice in result.choices {
            let selected = try XCTUnwrap(result.input(for: choice))
            let label = [choice.label, selected.issuer ?? "", selected.account ?? ""].joined(separator: " ").uppercased()
            for value in [key, another, "OTPAUTH", "SECRET", "EVIL", "JBSW", "K3PXP"] {
                XCTAssertFalse(label.contains(value), "Only safe service and account names may be displayed")
            }
            XCTAssertFalse(choice.label.isEmpty)
        }
    }

    func testScanSyntheticQRCodeAndSuggestTheMatchingLogin() throws {
        // Exercise Vision without reading the clipboard or requesting a screen capture.
        let link = "otpauth://totp/Example:alex%40example.org?secret=\(key)&issuer=Example"
        let filter = try XCTUnwrap(CIFilter(name: "CIQRCodeGenerator"))
        filter.setValue(Data(link.utf8), forKey: "inputMessage")
        let symbol = try XCTUnwrap(filter.outputImage).transformed(by: .init(scaleX: 10, y: 10))
        let frame = symbol.extent.insetBy(dx: -48, dy: -48)
        let padded = symbol.composited(over: CIImage(color: .white))
        let image = try XCTUnwrap(CIContext(options: [.useSoftwareRenderer: true]).createCGImage(padded, from: frame))
        let scanned = try XCTUnwrap(QRScanner.payloads(in: image).first)
        let input = try XCTUnwrap(CodeSetupInput(scanned))
        XCTAssertEqual(input.totp, TOTP(key))
        let items = ["other", "alex"].map { user in
            VaultItem(id: user, accountId: "work", name: "Example", username: user + "@example.org",
                      host: "example.org", password: nil, totp: nil, notes: nil, favorite: false)
        }
        let rows = CodeLogin.results(in: items, issuer: input.issuer, account: input.account, query: "")
        XCTAssertEqual(rows.filter(\.recommended).map(\.id.itemID), ["alex"])
    }

    func testManualKeyPreservesGroupingAndHasNoLoginHints() throws {
        let input = try XCTUnwrap(CodeSetupInput(" \n jbsw y3dp-ehpk 3pxp \r\n"))
        XCTAssertEqual(input.secret, "jbsw y3dp-ehpk 3pxp")
        XCTAssertEqual(input.totp, TOTP(key))
        XCTAssertNil(input.issuer)
        XCTAssertNil(input.account)
        XCTAssertNotNil(CodeSetupInput("MZXW6YTBOI======"))
        XCTAssertNotNil(CodeSetupInput("MZXW6YTBOI"))
        XCTAssertNotNil(CodeSetupInput("2345672323456723"))
    }

    func testScannedLinkPreservesOptionsAndDecodesTheSiteAndLogin() throws {
        let link = "otpauth://totp/Work%3A%20alex%2Bwork%40example.org?secret=\(key)&issuer=GitHub%20Enterprise&algorithm=SHA256&digits=8&period=60"
        let input = try XCTUnwrap(CodeSetupInput(" \(link)\n"))
        XCTAssertEqual(input.secret, link)
        XCTAssertEqual(input.issuer, "GitHub Enterprise")
        XCTAssertEqual(input.account, "alex+work@example.org")
        XCTAssertEqual(input.totp.algorithm, .sha256)
        XCTAssertEqual(input.totp.period, 60)
        XCTAssertEqual(input.totp.digits, 8)
        XCTAssertEqual(input.totp.code(at: .init(timeIntervalSince1970: 60)).count, 8)
    }

    func testUsesLabelFallbackWithoutGuessingAbsentLoginNames() throws {
        let labeled = try XCTUnwrap(CodeSetupInput("OTPAUTH://TOTP/商店:alex?SECRET=\(key)"))
        XCTAssertEqual(labeled.issuer, "商店")
        XCTAssertEqual(labeled.account, "alex")
        let account = try XCTUnwrap(CodeSetupInput("otpauth://totp/alex?secret=\(key)"))
        XCTAssertNil(account.issuer)
        XCTAssertEqual(account.account, "alex")
        let site = try XCTUnwrap(CodeSetupInput("otpauth://totp/GitHub:?secret=\(key)"))
        XCTAssertEqual(site.issuer, "GitHub")
        XCTAssertNil(site.account)
    }

    func testRejectsShortCodesBrokenKeysAndUnrelatedLinks() {
        for invalid in ["", "   ", "234 567", "23456723", "not a key", "JBSW=Y3DPEHPK3PXP", "\(key)=", "JBSWY3D1",
                        "https://totp/account?secret=\(key)", "otpauth-migration://offline?data=\(key)",
                        "otpauth://hotp/account?secret=\(key)", "otpauth://totp/account?issuer=Site",
                        "otpauth://user@totp/account?secret=\(key)", "otpauth://totp/account?secret=234567"] {
            XCTAssertNil(CodeSetupInput(invalid), invalid)
        }
    }

    func testRejectsUnsupportedOrAmbiguousSettingsInsteadOfGeneratingDifferentCodes() {
        let link = "otpauth://totp/site:login?secret=\(key)"
        for option in ["SECRET=\(key)", "period=30&Period=60", "algorithm=MD5", "algorithm=",
                       "period=abc", "period=0", "period=-1", "digits=abc", "digits=0", "digits=11",
                       "counter=1", "encoder=steam"] {
            XCTAssertNil(CodeSetupInput(link + "&" + option), option)
        }
    }
}

extension CodeSetupInputTests {
    func testEditorAndAddCodeRejectTheSameInvalidNewInputs() {
        let base = "otpauth://totp/Example:alex?secret=\(key)"
        for invalid in ["234567", "otpauth://hotp/Example:alex?secret=\(key)&counter=1",
                        base + "&digits=6&digits=8", base + "&period=abc", "not a key"] {
            XCTAssertNil(CodeSetupInput(invalid))
            XCTAssertNil(CodeSetupInput.editorValue(invalid, original: nil))
            XCTAssertNil(CodeSetupInput.editorValue(invalid, original: key))
        }
        XCTAssertEqual(CodeSetupInput.editorValue(" \(base)\n", original: key), base)
        XCTAssertEqual(CodeSetupInput.editorValue("", original: key), "")
    }

    func testUntouchedLegacySettingsSurviveUnrelatedEdits() {
        let legacy = "otpauth://totp/Example?secret=\(key)&period=abc"
        XCTAssertNil(CodeSetupInput(legacy))
        XCTAssertEqual(CodeSetupInput.editorValue(legacy, original: legacy), legacy)
        XCTAssertNil(CodeSetupInput.editorValue(legacy + "&counter=1", original: legacy))
        XCTAssertEqual(CodeSetupInput.editorValue(key, original: legacy), key)
    }
}

import XCTest

final class ItemFieldDetailTests: XCTestCase {
    func testDuplicateLabelsKeepDistinctIdentitiesAndValues() {
        let fields = [
            ItemField(label: "Account ID", value: "acct-one"),
            ItemField(label: "Account ID", value: "acct-two"),
            ItemField(label: "Account ID", value: "acct-three"),
        ]

        let rows = fields.forDetailDisplay()

        XCTAssertEqual(rows.map(\.value), ["acct-one", "acct-two", "acct-three"])
        XCTAssertEqual(rows.map(\.label), Array(repeating: "Account ID", count: 3))
        XCTAssertEqual(Set(rows.map(\.id)).count, 3, "same-named fields need distinct SwiftUI identities")
    }

    func testEmptyDuplicateFieldsAreOmittedFromDetail() {
        // Cloudflare-style leftover empty "Account ID" rows plus the one that has a value.
        let fields = [
            ItemField(label: "NuxtHub", value: "token", secret: true),
            ItemField(label: "Account ID", value: ""),
            ItemField(label: "Account ID", value: ""),
            ItemField(label: "Account ID", value: ""),
            ItemField(label: "Account ID", value: ""),
            ItemField(label: "Account ID", value: ""),
            ItemField(label: "Account ID", value: "f96ded6bfbaaf53f631f9c29fbe4ae19"),
        ]

        let rows = fields.forDetailDisplay()

        XCTAssertEqual(rows.map(\.label), ["NuxtHub", "Account ID"])
        XCTAssertEqual(rows.map(\.value), ["token", "f96ded6bfbaaf53f631f9c29fbe4ae19"])
        XCTAssertEqual(Set(rows.map(\.id)).count, 2)
    }

    func testBlankValuesAreOmittedWithoutReorderingFilledFields() {
        let fields = [
            ItemField(label: "PIN", value: "0420", secret: true),
            ItemField(label: "Note", value: "   "),
            ItemField(label: "Branch", value: "Shibuya"),
            ItemField(label: "Empty", value: ""),
        ]

        XCTAssertEqual(fields.forDetailDisplay().map(\.label), ["PIN", "Branch"])
    }
}

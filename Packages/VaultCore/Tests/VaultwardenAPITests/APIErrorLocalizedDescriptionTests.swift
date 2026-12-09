import Foundation
import Testing
import TriCrypto
@testable import VaultwardenAPI

@Suite struct APIErrorLocalizedDescriptionTests {
    /// What the AutoFill sheet puts after "Couldn't save the passkey: ".
    private func shown(_ error: APIError) -> String {
        "Couldn't save the passkey: \((error as any Error).localizedDescription)"
    }

    @Test func httpWithServerMessageShowsStatusAndMessage() {
        let text = shown(.http(status: 400, message: "Invalid refresh token"))
        #expect(text == "Couldn't save the passkey: http 400: Invalid refresh token")
    }

    @Test func httpWithoutServerMessageShowsStatus() {
        #expect(shown(.http(status: 502, message: nil)) == "Couldn't save the passkey: http 502")
        #expect(shown(.http(status: 502, message: "  ")) == "Couldn't save the passkey: http 502")
    }

    @Test func noCaseFallsBackToTheOpaqueNSErrorText() {
        let errors: [APIError] = [
            .invalidServerURL,
            .http(status: 401, message: nil),
            .twoFactorRequired(providers: ["0"]),
            .newDeviceVerificationRequired,
            .captchaRequired,
            .unsupportedKDF(7),
            .missingUserKey,
            .crypto(.macMismatch),
        ]
        for error in errors {
            #expect(!shown(error).contains("APIError error"), "\(error)")
        }
    }

    @Test(arguments: [
        (APIError.invalidServerURL, "invalidServerURL"),
        (.http(status: 404, message: "Not found"), "http"),
        (.twoFactorRequired(providers: ["0", "1"]), "twoFactorRequired"),
        (.newDeviceVerificationRequired, "newDeviceVerificationRequired"),
        (.captchaRequired, "captchaRequired"),
        (.unsupportedKDF(7), "unsupportedKDF"),
        (.missingUserKey, "missingUserKey"),
        (.crypto(.macMismatch), "crypto"),
    ])
    func descriptionNamesTheCase(error: APIError, name: String) {
        #expect(shown(error).contains(name))
    }

    @Test func associatedValuesAreIncluded() {
        #expect(shown(.unsupportedKDF(7)).contains("7"))
        #expect(shown(.twoFactorRequired(providers: ["0", "1"])).contains("0, 1"))
        #expect(shown(.crypto(.macMismatch)).contains("macMismatch"))
    }
}

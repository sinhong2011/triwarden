import Foundation
import Testing
@testable import SSHAgent

struct BrowserApprovalIdentityTests {
    @Test func grantKeyUsesTheBundleIDWhenKnown() {
        #expect(BrowserApprovalIdentity.grantKey(bundleID: "com.google.Chrome", processName: "tw")
                == "browser:com.google.Chrome")
        #expect(BrowserApprovalIdentity.grantKey(bundleID: "org.mozilla.firefox", processName: "tw")
                == "browser:org.mozilla.firefox")
        // Two browsers never share a grant, even though both talk through `tw`.
        #expect(
            BrowserApprovalIdentity.grantKey(bundleID: "com.google.Chrome", processName: "tw")
            != BrowserApprovalIdentity.grantKey(bundleID: "org.mozilla.firefox", processName: "tw")
        )
    }

    @Test func grantKeyFallsBackToTheHostProcessAndStaysNamespaced() {
        #expect(BrowserApprovalIdentity.grantKey(bundleID: nil, processName: "tw") == "browser:tw")
        #expect(BrowserApprovalIdentity.grantKey(bundleID: "  ", processName: "tw") == "browser:tw")
        #expect(BrowserApprovalIdentity.grantKey(bundleID: String(repeating: "a", count: 120), processName: "tw")
                == "browser:tw")
        // A terminal `tw` grant (`tw`) must not match a browser grant, even when the bundle id is unknown.
        #expect(BrowserApprovalIdentity.grantKey(bundleID: nil, processName: "tw") != "tw")
    }

    @Test func knownTitlesCoverTheCommonBrowsers() {
        #expect(BrowserApprovalIdentity.knownTitle(forBundleID: "com.google.Chrome") == "Google Chrome")
        #expect(BrowserApprovalIdentity.knownTitle(forBundleID: "com.brave.Browser") == "Brave")
        #expect(BrowserApprovalIdentity.knownTitle(forBundleID: "company.thebrowser.Browser") == "Arc")
        #expect(BrowserApprovalIdentity.knownTitle(forBundleID: "org.mozilla.firefox") == "Firefox")
        #expect(BrowserApprovalIdentity.knownTitle(forBundleID: "com.microsoft.edgemac") == "Microsoft Edge")
        #expect(BrowserApprovalIdentity.knownTitle(forBundleID: "com.example.Unknown") == nil)
        #expect(BrowserApprovalIdentity.knownTitle(forBundleID: nil) == nil)
    }

    @Test func displayNamePrefersTheLocalizedNameThenAKnownTitle() {
        #expect(BrowserApprovalIdentity.displayName(localizedName: "Brave Browser", knownTitle: "Brave", fallback: "tw")
                == "Brave Browser")
        #expect(BrowserApprovalIdentity.displayName(localizedName: "  ", knownTitle: "Google Chrome", fallback: "tw")
                == "Google Chrome")
        #expect(BrowserApprovalIdentity.displayName(localizedName: nil, knownTitle: "Google Chrome", fallback: "tw")
                == "Google Chrome")
        #expect(BrowserApprovalIdentity.displayName(localizedName: nil, knownTitle: nil, fallback: "tw") == "tw")
    }

    @Test func parentAppWalksFromTheHostParentAndSkipsTriwarden() {
        let triwarden = "/Applications/Triwarden.app"
        let chrome = "/Applications/Google Chrome.app"
        // pid 20 is `tw` inside Triwarden.app; its parent 10 is Chrome.
        let nodes: [Int32: ProcessNode] = [
            20: ProcessNode(pid: 20, parent: 10, path: "\(triwarden)/Contents/MacOS/tw"),
            10: ProcessNode(pid: 10, parent: 1, path: "\(chrome)/Contents/MacOS/Google Chrome"),
        ]
        let fromParent = BrowserApprovalIdentity.parentApp(startPID: 10, skipBundlePath: triwarden) { nodes[$0] }
        #expect(fromParent?.pid == 10)
        #expect(fromParent?.path == chrome)

        // Starting at `tw` itself would see Triwarden first; skipping that bundle still reaches Chrome.
        let fromHost = BrowserApprovalIdentity.parentApp(startPID: 20, skipBundlePath: triwarden) { nodes[$0] }
        #expect(fromHost?.pid == 10)
        #expect(fromHost?.path == chrome)
    }

    @Test func parentAppPrefersTheOuterBrowserOverAHelper() {
        let chrome = "/Applications/Google Chrome.app"
        let helper = "\(chrome)/Contents/Frameworks/Google Chrome Framework.framework/Versions/141.0.7390.123/Helpers/Google Chrome Helper.app"
        let nodes: [Int32: ProcessNode] = [
            11: ProcessNode(pid: 11, parent: 10, path: "\(helper)/Contents/MacOS/Google Chrome Helper"),
            10: ProcessNode(pid: 10, parent: 1, path: "\(chrome)/Contents/MacOS/Google Chrome"),
        ]
        let found = BrowserApprovalIdentity.parentApp(startPID: 11, skipBundlePath: "/Applications/Triwarden.app") { nodes[$0] }
        #expect(found?.path == chrome)
    }

    @Test func parentAppReturnsNilWhenThereIsNoAppBundle() {
        let nodes: [Int32: ProcessNode] = [
            5: ProcessNode(pid: 5, parent: 1, path: "/usr/bin/ssh"),
        ]
        #expect(BrowserApprovalIdentity.parentApp(startPID: 5, skipBundlePath: nil) { nodes[$0] } == nil)
    }
}

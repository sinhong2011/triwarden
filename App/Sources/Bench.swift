import Foundation
import QuartzCore
import SwiftUI
import TriCrypto

/// Timing marks for `scripts/bench.sh`: with `TRIWARDEN_BENCH=1` in the environment, `mark` prints
/// `BENCH <name> <ms>` to stderr, the milliseconds counted from when the kernel started the process (so dyld, the
/// runtime and app init are inside the number). Off otherwise, and cheap: one environment lookup at launch.
enum Bench {
    static let on = ProcessInfo.processInfo.environment["TRIWARDEN_BENCH"] != nil

    /// When the kernel started this process.
    private static let processStart: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return .now }
        let t = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000)
    }()

    nonisolated(unsafe) private static var marked: Set<String> = []
    nonisolated(unsafe) private static var started: [String: Date] = [:]

    /// Prints a mark; `once` marks (launch milestones) print only the first time.
    static func mark(_ name: String, once: Bool = true) {
        guard on, !once || marked.insert(name).inserted else { return }
        let ms = Date.now.timeIntervalSince(processStart) * 1000
        FileHandle.standardError.write(Data(String(format: "BENCH %@ %.1f\n", name, ms).utf8))
    }

    /// Prints a mark once the frame being built now is on screen (after Core Animation commits it).
    static func markAfterCommit(_ name: String) {
        guard on, !marked.contains(name) else { return }
        CATransaction.begin()
        CATransaction.setCompletionBlock { mark(name) }
        CATransaction.commit()
    }

    /// Starts a span (an unlock); `end` prints how long it took as `BENCH <name> <ms>`.
    static func begin(_ name: String) {
        guard on else { return }
        started[name] = .now
    }

    static func end(_ name: String) {
        guard on, let start = started.removeValue(forKey: name) else { return }
        let ms = Date.now.timeIntervalSince(start) * 1000
        FileHandle.standardError.write(Data(String(format: "BENCH %@ %.1f\n", name, ms).utf8))
    }

    /// Ends the open-the-vault spans once the frame now being built is on screen.
    static func endAfterCommit(_ names: [String]) {
        guard on else { return }
        CATransaction.begin()
        CATransaction.setCompletionBlock { names.forEach(end) }
        CATransaction.commit()
    }

    #if DEBUG
    /// `--bench-unlock`: times a master-password unlock offline — exactly the steps `AccountStore.unlock` takes (derive
    /// the master key with the account's KDF, stretch it, decrypt the user key) — for Bitwarden's default KDF
    /// settings, and exits. Prints `BENCH unlock-<kdf> <median ms>`.
    static func runUnlockIfRequested() {
        guard CommandLine.arguments.contains("--bench-unlock") else { return }
        let runs = 5
        let configs: [(String, KDFConfig)] = [
            ("pbkdf2-600k", .pbkdf2(iterations: 600_000)),
            ("argon2id-64m-3-4", .argon2id(iterations: 3, memoryMiB: 64, parallelism: 4)),
        ]
        let email = "alex@example.com"
        let password = "correct horse battery staple"
        for (name, kdf) in configs {
            do {
                var userKey = Data(count: 64)
                _ = userKey.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 64, $0.baseAddress!) }
                let stretched = try SymmetricKeyPair.stretched(masterKey: KDF.masterKey(password: password, email: email, config: kdf))
                let protected = try EncString.encrypt(userKey, with: stretched).description
                var times: [Double] = []
                for _ in 0..<runs {
                    let start = Date.now
                    let mk = try KDF.masterKey(password: password, email: email, config: kdf)
                    let key = try SymmetricKeyPair.stretched(masterKey: mk)
                    let raw = try EncString(protected).decrypt(with: key)
                    _ = try SymmetricKeyPair(combined: raw)
                    times.append(Date.now.timeIntervalSince(start) * 1000)
                }
                let median = times.sorted()[runs / 2]
                print(String(format: "BENCH unlock-%@ %.1f", name, median))
            } catch {
                print("BENCH unlock-\(name) failed: \(error)")
            }
        }
        exit(0)
    }

    /// `--bench-watchtower <server> <email> <password>`: signs in to a dev account (isolated storage), then times
    /// Watchtower on its vault: building the report, the page's first draw, a redraw after one login is fixed, and
    /// scrolling through the page. Prints `BENCH watchtower-<step> <ms>` and exits. Seed a large vault first with
    /// `DevServer/seed_watchtower.py`.
    static func runWatchtowerIfRequested() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--bench-watchtower"), i + 3 < args.count else { return }
        let (server, email, password) = (args[i + 1], args[i + 2], args[i + 3])
        AccountStore.namespace = "BenchWatchtowerAccounts"
        AutoFillIdentities.isEnabled = false
        Task { @MainActor in
            func ms(_ start: Date) -> Double { Date.now.timeIntervalSince(start) * 1000 }
            func report(_ name: String, _ value: Double) { print(String(format: "BENCH watchtower-%@ %.1f", name, value)) }
            let model = AppModel()
            for account in model.accounts { model.logOut(account.id) }
            model.serverKind = .selfHosted
            model.serverURL = server
            model.email = email
            await model.login(password: password)
            guard model.isUnlocked else { print("BENCH watchtower failed: \(model.errorMessage ?? "not unlocked")"); exit(1) }
            let logins = model.items.filter { $0.kind == .login }.count
            print("BENCH watchtower items \(model.items.count) logins \(logins)")

            var times: [Double] = []
            var built = WatchtowerReport(items: model.vaultItems, breaches: nil)
            for _ in 0..<10 {
                let start = Date.now
                built = WatchtowerReport(items: model.vaultItems, breaches: model.breachCounts)
                times.append(ms(start))
            }
            report("report", times.sorted()[times.count / 2])
            print("BENCH watchtower problems \(built.problemCount) " + WatchtowerReport.Issue.allCases
                .map { "\($0)=\(built.issues[$0]?.count ?? 0)" }.joined(separator: " "))

            // The page in a window, as the vault shows it.
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            func settle() {
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: .now.addingTimeInterval(0.01))
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
            var start = Date.now
            window.contentView = NSHostingView(rootView: WatchtowerView(onOpen: { _ in }).environment(model).frame(width: 1000, height: 800))
            window.orderFrontRegardless()
            settle()
            report("first-draw", ms(start))

            // Fix one weak login, as the editor's save does: the vault changes and the page redraws.
            if let index = model.items.firstIndex(where: { $0.kind == .login && $0.password.map(WatchtowerReport.isWeak) == true }) {
                let old = model.items[index]
                let fixed = VaultItem(id: old.id, accountId: old.accountId, kind: old.kind, name: old.name, username: old.username,
                                      host: old.host, password: "Fixed-\(UUID().uuidString)", totp: old.totp, notes: old.notes,
                                      uri: old.uri, uris: old.uris, favorite: old.favorite, revised: .now)
                start = Date.now
                model.items[index] = fixed
                settle()
                report("redraw-after-fix", ms(start))
            }

            // Hovering or highlighting changes nothing in the vault: the page should redraw only what changed.
            start = Date.now
            model.reuseKeepers.insert("bench-none")
            settle()
            report("redraw-unrelated-state", ms(start))

            // Scroll down the page a screen at a time.
            if let scroll = window.contentView.flatMap(findScrollView) {
                let height = scroll.documentView?.frame.height ?? 0
                print(String(format: "BENCH watchtower page-height %.0f", height))
                // A trackpad scroll moves tens of points a frame; a jump (the scroller dragged) a screen or more.
                for (name, step, limit) in [("scroll", CGFloat(40), CGFloat(4000)), ("jump", 600, height - 800)] {
                    var frames: [Double] = []
                    var y: CGFloat = 0
                    scroll.contentView.scroll(to: .zero)
                    settle()
                    while y + step < limit {
                        y += step
                        start = Date.now
                        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                        scroll.reflectScrolledClipView(scroll.contentView)
                        window.contentView?.layoutSubtreeIfNeeded()
                        window.displayIfNeeded()
                        CATransaction.flush()
                        frames.append(ms(start))
                    }
                    guard !frames.isEmpty else { continue }
                    let sorted = frames.sorted()
                    report("\(name)-frame-median", sorted[sorted.count / 2])
                    report("\(name)-frame-p95", sorted[min(sorted.count - 1, sorted.count * 95 / 100)])
                    report("\(name)-frame-max", sorted.last ?? 0)
                    print("BENCH watchtower \(name)-frames-over-16ms \(frames.filter { $0 > 16.7 }.count)/\(frames.count)")
                }
            }
            for account in model.accounts { model.logOut(account.id) }
            exit(0)
        }
    }

    @MainActor private static func findScrollView(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for sub in view.subviews { if let found = findScrollView(sub) { return found } }
        return nil
    }
    #endif
}

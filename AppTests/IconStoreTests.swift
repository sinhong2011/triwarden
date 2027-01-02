import AppKit
import CryptoKit
import Observation
import SwiftUI
import XCTest
import VaultwardenAPI

@MainActor
final class IconStoreTests: XCTestCase {
    @MainActor private final class Toggle {
        var enabled = true
    }
    private var directories: [URL] = []
    private let environment = ServerEnvironment.bitwardenUS

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        directories.append(url)
        return url
    }

    override func tearDown() async throws {
        for url in directories { try? FileManager.default.removeItem(at: url) }
        directories = []
    }

    private func png(pixels: Int = 128) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                  isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: pixels * 4, bitsPerPixel: 32)!
        rep.bitmapData!.initialize(repeating: 127, count: rep.bytesPerRow * rep.pixelsHigh)
        return rep.representation(using: .png, properties: [:])!
    }

    private func eventually(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(predicate(), file: file, line: line)
    }

    // An atomic write can leave a temporary file in the directory before
    // the cache entry is readable. Only count the final keyed filenames.
    private func hasDiskEntries(_ count: Int, in directory: URL) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return false }
        return names.count == count && names.allSatisfy { $0.count == 64 && $0.allSatisfy(\.isHexDigit) }
    }

    func testLRUBudgetAndEncryptedDiskRefill() async throws {
        let dir = try directory(), key = SymmetricKey(size: .bits256), data = png()
        var downloads = 0
        let store = IconStore(memoryBudget: 2 * 128 * 128 * 4, cacheDir: dir, key: key, iconsEnabled: { true }) { url, _ in
            let placeholder = url.path.contains("triwarden-no-icon.invalid")
            if !placeholder { downloads += 1 }
            return (placeholder ? Data([0]) : data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        for host in ["a.test", "b.test"] {
            store.request(host: host, environment: environment)
            await eventually { store.images[host] != nil }
        }
        XCTAssertNotNil(store.image(for: "a.test")) // a is now most recently used
        store.request(host: "c.test", environment: environment)
        await eventually { store.images["c.test"] != nil }
        XCTAssertNil(store.images["b.test"])
        XCTAssertNotNil(store.images["a.test"])
        XCTAssertLessThanOrEqual(store.memoryCost, store.memoryBudget)
        await eventually { self.hasDiskEntries(3, in: dir) }
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 3)
        for file in files {
            XCTAssertFalse(file.lastPathComponent.contains(".test"))
            let encrypted = try Data(contentsOf: file)
            XCTAssertNotEqual(encrypted, data)
            XCTAssertEqual(try AES.GCM.open(AES.GCM.SealedBox(combined: encrypted), using: key), data)
        }
        store.request(host: "b.test", environment: environment)
        await eventually { store.images["b.test"] != nil }
        XCTAssertEqual(downloads, 3, "An evicted entry must refill from disk")
        store.clearMemory()
        XCTAssertTrue(store.images.isEmpty)
        XCTAssertEqual(store.memoryCost, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 3)
        store.request(host: "b.test", environment: environment)
        await eventually { store.image(for: "b.test") != nil }
        XCTAssertEqual(downloads, 3, "A memory miss must refill from encrypted disk without a download")
        store.clear()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 0)
    }

    func testClearRejectsLateTaskAndDoesNotRemoveReplacementRequest() async throws {
        let dir = try directory(), data = png()
        var pending: [CheckedContinuation<(Data, URLResponse), any Error>] = []
        let store = IconStore(cacheDir: dir, key: SymmetricKey(size: .bits256), iconsEnabled: { true }) { url, _ in
            if url.path.contains("triwarden-no-icon.invalid") {
                return (Data([0]), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            // Deliberately ignores cancellation: generation checks must still reject this result.
            return try await withCheckedThrowingContinuation { pending.append($0) }
        }
        store.request(host: "a.test", environment: environment)
        await eventually { pending.count == 1 }
        store.clearMemory()
        store.request(host: "a.test", environment: environment)
        await eventually { pending.count == 2 }
        let response = HTTPURLResponse(url: URL(string: "https://example.test")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        pending[0].resume(returning: (data, response))
        // A MainActor round trip allows the old task's completion to run.
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(store.images.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        store.request(host: "a.test", environment: environment)
        XCTAssertEqual(pending.count, 2)
        pending[1].resume(returning: (data, response))
        await eventually { store.images["a.test"] != nil }
        XCTAssertEqual(pending.count, 2)
    }

    func testManyHostsStayWithinBudgetAndClearOnDisable() async throws {
        let data = png()
        let toggle = Toggle()
        let store = IconStore(cacheDir: try directory(), key: SymmetricKey(size: .bits256),
                              iconsEnabled: { toggle.enabled }) { url, _ in
            return (url.path.contains("triwarden-no-icon.invalid") ? Data([0]) : data,
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        XCTAssertEqual(store.memoryBudget, 6 * 1024 * 1024)
        for i in 0..<1000 {
            let host = "site\(i).test"
            store.request(host: host, environment: environment)
            await eventually { store.images[host] != nil }
            XCTAssertLessThanOrEqual(store.memoryCost, store.memoryBudget)
        }
        print("ICON_BUDGET hosts=1000 unboundedRGBABytes=65536000 retained=\(store.images.count) decodedBytes=\(store.memoryCost) budget=\(store.memoryBudget)")
        XCTAssertLessThan(store.images.count, 1000)
        toggle.enabled = false
        store.clearMemory()
        store.request(host: "site0.test", environment: environment)
        XCTAssertTrue(store.images.isEmpty)
    }

    func testDisableRejectsInFlightResultWithoutWritingDisk() async throws {
        let dir = try directory(), data = png()
        let toggle = Toggle()
        var pending: CheckedContinuation<(Data, URLResponse), any Error>?
        let store = IconStore(cacheDir: dir, key: SymmetricKey(size: .bits256), iconsEnabled: { toggle.enabled }) { url, _ in
            if url.path.contains("triwarden-no-icon.invalid") {
                return (Data([0]), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            return try await withCheckedThrowingContinuation { pending = $0 }
        }
        store.request(host: "disabled.test", environment: environment)
        await eventually { pending != nil }
        toggle.enabled = false
        let response = HTTPURLResponse(url: URL(string: "https://example.test")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        pending?.resume(returning: (data, response))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(store.images.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        toggle.enabled = true
        pending = nil
        store.request(host: "disabled.test", environment: environment)
        await eventually { pending != nil } // disabled result must not poison the negative cache
        pending?.resume(returning: (data, response))
        await eventually { store.images["disabled.test"] != nil }
    }

    func testImageLargerThanBudgetIsNotRetainedButIsSavedOnDisk() async throws {
        let dir = try directory(), data = png()
        let store = IconStore(memoryBudget: 1, cacheDir: dir, key: SymmetricKey(size: .bits256), iconsEnabled: { true }) { url, _ in
            return (url.path.contains("triwarden-no-icon.invalid") ? Data([0]) : data,
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        store.request(host: "oversize.test", environment: environment)
        await eventually { self.hasDiskEntries(1, in: dir) }
        XCTAssertTrue(store.images.isEmpty)
        XCTAssertEqual(store.memoryCost, 0)
        store.request(host: "oversize.test", environment: nil)
        XCTAssertTrue(store.images.isEmpty)
        XCTAssertEqual(store.memoryCost, 0)
    }

    func testClearWhileAwaitingPlaceholderRejectsOldGeneration() async throws {
        let dir = try directory(), data = png()
        var placeholders: [CheckedContinuation<(Data, URLResponse), any Error>] = []
        let store = IconStore(cacheDir: dir, key: SymmetricKey(size: .bits256), iconsEnabled: { true }) { url, _ in
            if url.path.contains("triwarden-no-icon.invalid") {
                return try await withCheckedThrowingContinuation { placeholders.append($0) }
            }
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        store.request(host: "waiting.test", environment: environment)
        await eventually { placeholders.count == 1 }
        store.clearMemory()
        store.request(host: "waiting.test", environment: environment)
        await eventually { placeholders.count == 2 }
        let response = HTTPURLResponse(url: URL(string: "https://example.test")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        placeholders[0].resume(returning: (Data([0]), response))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(store.images.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        placeholders[1].resume(returning: (Data([0]), response))
        await eventually { store.images["waiting.test"] != nil }
    }

    /// A view showing one site's icon must not redraw when another site's icon arrives or is evicted: a page with
    /// hundreds of rows otherwise redraws every icon on each load (issue #296).
    func testObservingOneHostIgnoresOtherHosts() async throws {
        let data = png()
        let store = IconStore(memoryBudget: 2 * 128 * 128 * 4, cacheDir: try directory(), key: SymmetricKey(size: .bits256),
                              iconsEnabled: { true }) { url, _ in
            (url.path.contains("triwarden-no-icon.invalid") ? Data([0]) : data,
             HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        final class Flag: @unchecked Sendable { var fired = false }
        func watch(_ host: String) -> Flag {
            let flag = Flag()
            withObservationTracking { _ = store.image(for: host) } onChange: { flag.fired = true }
            return flag
        }

        let a = watch("a.test")
        store.request(host: "b.test", environment: environment)
        await eventually { store.images["b.test"] != nil }
        XCTAssertFalse(a.fired, "another host's icon arriving")

        store.request(host: "a.test", environment: environment)
        await eventually { store.images["a.test"] != nil }
        XCTAssertTrue(a.fired, "its own icon arriving")

        // c evicts the least recently used (b); a view on a stays put, a view on b hears it. Reading an icon marks it
        // used, so a is watched last.
        let b = watch("b.test"), stillA = watch("a.test")
        store.request(host: "c.test", environment: environment)
        await eventually { store.images["c.test"] != nil }
        XCTAssertNil(store.image(for: "b.test"))
        XCTAssertTrue(b.fired, "its own icon evicted")
        XCTAssertFalse(stillA.fired, "another host evicted")

        let cleared = watch("a.test")
        store.clearMemory()
        XCTAssertTrue(cleared.fired)
        XCTAssertNil(store.image(for: "a.test"))
    }

    func testThumbnailDownsamplesBeforeCaching() throws {
        let image = try XCTUnwrap(IconStore.thumbnail(png(pixels: 512)))
        let bitmap = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(bitmap.width, 128)
        XCTAssertEqual(bitmap.height, 128)
    }

    func testThumbnailRejectsUndecodableInput() {
        XCTAssertNil(IconStore.thumbnail(Data([1, 2, 3])))
    }

    func testPinnedHostsEvictedAfterUnpinnedWhileRespectingBudget() async throws {
        let data = png()
        let store = IconStore(memoryBudget: 2 * 128 * 128 * 4, cacheDir: try directory(), key: SymmetricKey(size: .bits256),
                              iconsEnabled: { true }) { url, _ in
            (url.path.contains("triwarden-no-icon.invalid") ? Data([0]) : data,
             HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        store.request(host: "a.test", environment: environment)
        await eventually { store.images["a.test"] != nil }
        store.request(host: "b.test", environment: environment)
        await eventually { store.images["b.test"] != nil }

        // Pin the older entry (a.test): inserting c.test must evict unpinned b.test first.
        store.pin("a.test")
        store.request(host: "c.test", environment: environment)
        await eventually { store.images["c.test"] != nil }
        XCTAssertNotNil(store.images["a.test"])
        XCTAssertNil(store.images["b.test"])
        XCTAssertLessThanOrEqual(store.memoryCost, store.memoryBudget)

        // When every cached entry is pinned, memoryBudget still wins by evicting the oldest pinned entry.
        store.pin("c.test")
        store.request(host: "d.test", environment: environment)
        await eventually { store.images["d.test"] != nil }
        XCTAssertNil(store.images["a.test"])
        XCTAssertNotNil(store.images["c.test"])
        XCTAssertLessThanOrEqual(store.memoryCost, store.memoryBudget)

        store.unpin("a.test")
        store.unpin("c.test")
    }

    func testReloadTokenBumpsOnClearAndReloadNotOnLRUEviction() async throws {
        let data = png()
        let store = IconStore(memoryBudget: 2 * 128 * 128 * 4, cacheDir: try directory(), key: SymmetricKey(size: .bits256),
                              iconsEnabled: { true }) { url, _ in
            (url.path.contains("triwarden-no-icon.invalid") ? Data([0]) : data,
             HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        final class Flag: @unchecked Sendable { var fired = false }
        let onEviction = Flag()
        withObservationTracking { _ = store.reloadToken } onChange: { onEviction.fired = true }
        let initial = store.reloadToken

        for host in ["a.test", "b.test", "c.test"] {
            store.request(host: host, environment: environment)
            await eventually { store.images[host] != nil }
        }
        XCTAssertNil(store.images["a.test"], "LRU eviction should have occurred")
        XCTAssertEqual(store.reloadToken, initial, "LRU eviction must not bump reloadToken")
        XCTAssertFalse(onEviction.fired, "LRU eviction must not invalidate reloadToken observers")

        store.clearMemory()
        XCTAssertNotEqual(store.reloadToken, initial)
        XCTAssertTrue(onEviction.fired, "clearMemory must notify mounted views to reload")

        let afterClear = store.reloadToken
        let onReload = Flag()
        withObservationTracking { _ = store.reloadToken } onChange: { onReload.fired = true }
        store.reload()
        XCTAssertNotEqual(store.reloadToken, afterClear)
        XCTAssertTrue(onReload.fired)
    }

    /// Regression test for #375: mounting more icon views than `memoryBudget` holds must never loop between LRU
    /// eviction and `.task(id:)` refills, while an explicit `clearMemory()` still reloads mounted views once.
    func testMountedViewsOverBudgetDoNotThrash() async throws {
        let dir = try directory(), key = SymmetricKey(size: .bits256), data = png()
        let hosts = (0..<6).map { "thrash\($0).test" }
        let store = IconStore(memoryBudget: 3 * 128 * 128 * 4, cacheDir: dir, key: key, iconsEnabled: { true }) { url, _ in
            (url.path.contains("triwarden-no-icon.invalid") ? Data([0]) : data,
             HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        // Populate encrypted disk cache for all 6 hosts, then clear memory so every view refills from disk.
        for host in hosts {
            store.request(host: host, environment: environment)
            await eventually { store.images[host] != nil }
        }
        await eventually { self.hasDiskEntries(hosts.count, in: dir) }
        store.clearMemory()

        @MainActor final class Counter { var taskRuns = 0 }
        let counter = Counter()

        struct RowIcon: View {
            let store: IconStore
            let host: String
            let counter: Counter
            @State private var pinnedHost: String?

            private struct LoadID: Hashable {
                let host: String
                let generation: UInt64
            }

            private func updatePin(_ target: String?) {
                guard pinnedHost != target else { return }
                if let old = pinnedHost { store.unpin(old) }
                if let target { store.pin(target) }
                pinnedHost = target
            }

            var body: some View {
                let image = store.image(for: host)
                let load = LoadID(host: host, generation: store.reloadToken)
                Group {
                    if let image { Image(nsImage: image) } else { Color.clear }
                }
                .frame(width: 38, height: 38)
                .onAppear { updatePin(host) }
                .onDisappear { updatePin(nil) }
                .task(id: load) {
                    counter.taskRuns += 1
                    store.request(host: host, environment: nil)
                }
            }
        }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: VStack {
            ForEach(hosts, id: \.self) { host in
                RowIcon(store: store, host: host, counter: counter)
            }
        })
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }

        await eventually { counter.taskRuns == hosts.count && store.images.count == 3 }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(counter.taskRuns, hosts.count, "LRU eviction must not re-trigger .task(id:) reloads")
        XCTAssertLessThanOrEqual(store.memoryCost, store.memoryBudget)

        // An explicit clearMemory() (e.g. locking another account) must still trigger exactly one reload wave.
        store.clearMemory()
        await eventually { counter.taskRuns == hosts.count * 2 && store.images.count == 3 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(counter.taskRuns, hosts.count * 2)
    }

    func testDiskRefillRunsOffMainActorAndRespectsClear() async throws {
        let dir = try directory(), key = SymmetricKey(size: .bits256), data = png()
        let store = IconStore(cacheDir: dir, key: key, iconsEnabled: { true }) { url, _ in
            (url.path.contains("triwarden-no-icon.invalid") ? Data([0]) : data,
             HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        store.request(host: "async.test", environment: environment)
        await eventually { self.hasDiskEntries(1, in: dir) }
        store.clearMemory()

        // Requesting a disk-cached host must return immediately without synchronously decoding on MainActor.
        store.request(host: "async.test", environment: nil)
        XCTAssertNil(store.images["async.test"], "Disk refill should decode asynchronously off the main actor")
        store.clearMemory()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(store.images["async.test"], "Cancelled disk refill must not repopulate after clearMemory")

        store.request(host: "async.test", environment: nil)
        await eventually { store.images["async.test"] != nil }
    }
}

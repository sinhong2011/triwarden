import AppKit
import CryptoKit
import ImageIO
import Observation
import VaultwardenAPI

/// Website icons, fetched from the account's own icon service (Vaultwarden `/icons/…`, or Bitwarden's for
/// official accounts) so domains only go to the provider you already use. The disk cache is encrypted and
/// its file names are keyed hashes, so it doesn't reveal which sites you use.
@MainActor @Observable
final class IconStore {
    /// Decoded bitmap bytes owned by this store; object/allocator overhead is not included.
    let memoryBudget: Int
    @ObservationIgnored private(set) var memoryCost = 0
    /// Decoded icons by host. Not observed as a whole: a view showing one site's icon watches only that site's slot,
    /// so an icon arriving or being evicted redraws the rows showing that site, not every icon on screen.
    @ObservationIgnored private(set) var images: [String: NSImage] = [:]
    /// One observable slot per host a view has asked about.
    @Observable final class Slot {
        fileprivate(set) var image: NSImage?
        init(image: NSImage?) { self.image = image }
    }
    @ObservationIgnored private var slots: [String: Slot] = [:]
    @ObservationIgnored private var costs: [String: Int] = [:]
    @ObservationIgnored private var access: [String: UInt64] = [:]
    @ObservationIgnored private var pins: [String: Int] = [:]
    @ObservationIgnored private var clock: UInt64 = 0
    @ObservationIgnored private var generation: UInt64 = 0
    /// Incremented when cached icons are cleared or re-enabled, so mounted views reload once.
    /// Unchanged on LRU eviction, preventing eviction → reload thrashing loops.
    private(set) var reloadToken: UInt64 = 0
    private struct Request {
        let id: UUID
        let task: Task<Void, Never>
    }
    @ObservationIgnored private var inflight: [String: Request] = [:]
    @ObservationIgnored private var missing: Set<String> = []
    /// Per icon server: hash of its generic "no icon" placeholder, so we show our own initial instead.
    @ObservationIgnored private var placeholders: [String: Task<Data?, Never>] = [:]
    @ObservationIgnored var makeSession: () -> URLSession = { .shared }
    /// Where icons come from for items without a signed-in account (the full demo vault, for screenshots).
    @ObservationIgnored var fallbackEnvironment: ServerEnvironment?

    private let disk: DiskCache
    private let iconsEnabled: @MainActor () -> Bool
    private let fetch: @MainActor (URL, URLSession) async throws -> (Data, URLResponse)

    /// Bounded background queue for disk I/O, AES-GCM crypto, and ImageIO decoding so the main actor stays responsive.
    private nonisolated static let worker: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "io.github.sinhong2011.triwarden.iconstore"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 4
        return queue
    }()

    /// Six MiB holds about 96 of the largest 128 px icons—well beyond one visible screen. Older icons can be
    /// reconstructed from the encrypted disk cache without another network request.
    init(memoryBudget: Int = 6 * 1024 * 1024, cacheDir: URL, key: SymmetricKey,
         iconsEnabled: @escaping @MainActor () -> Bool,
         fetch: @escaping @MainActor (URL, URLSession) async throws -> (Data, URLResponse) = { url, session in
             try await session.data(from: url)
         }) {
        self.memoryBudget = max(0, memoryBudget)
        self.disk = DiskCache(cacheDir: cacheDir, key: key)
        self.iconsEnabled = iconsEnabled
        self.fetch = fetch
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    /// The host's icon, if decoded. A view reading this redraws only when this host's icon changes.
    func image(for host: String) -> NSImage? {
        guard let image = slot(host).image else { return nil }
        touch(host)
        return image
    }

    /// Marks a host as currently displayed by a mounted view so LRU eviction prefers off-screen entries first.
    func pin(_ host: String) {
        pins[host, default: 0] += 1
    }

    /// Releases one display reference acquired via `pin(_:)`.
    func unpin(_ host: String) {
        guard let count = pins[host] else { return }
        if count > 1 { pins[host] = count - 1 } else { pins.removeValue(forKey: host) }
    }

    /// Nudges mounted views to request icons again (e.g., after re-enabling website icons in Settings).
    func reload() {
        missing = []
        reloadToken &+= 1
    }

    private func slot(_ host: String) -> Slot {
        if let slot = slots[host] { return slot }
        let slot = Slot(image: images[host])
        slots[host] = slot
        return slot
    }

    private func touch(_ host: String) {
        clock &+= 1
        access[host] = clock
    }

    private func insert(_ image: NSImage, cost: Int, for host: String) {
        guard cost > 0, cost <= memoryBudget else { return }
        if let existing = costs.removeValue(forKey: host) {
            memoryCost -= existing
            access.removeValue(forKey: host)
        }
        while memoryCost + cost > memoryBudget, let victim = evictionCandidate() {
            memoryCost -= costs.removeValue(forKey: victim) ?? 0
            access.removeValue(forKey: victim)
            set(nil, for: victim)
        }
        costs[host] = cost
        memoryCost += cost
        touch(host)
        set(image, for: host)
    }

    /// Prefer evicting hosts no mounted view is showing; fall back to oldest overall so `memoryBudget` always holds.
    private func evictionCandidate() -> String? {
        var oldestUnpinned: (key: String, clock: UInt64)?
        var oldestAny: (key: String, clock: UInt64)?
        for (key, stamp) in access {
            if oldestAny == nil || stamp < oldestAny!.clock { oldestAny = (key, stamp) }
            if (pins[key] ?? 0) == 0, oldestUnpinned == nil || stamp < oldestUnpinned!.clock {
                oldestUnpinned = (key, stamp)
            }
        }
        return oldestUnpinned?.key ?? oldestAny?.key
    }

    /// Changes one host's icon and tells only the views showing that host.
    private func set(_ image: NSImage?, for host: String) {
        images[host] = image
        if let slot = slots[host], slot.image !== image { slot.image = image }
    }

    /// A memory miss refills from encrypted disk before trying the icon service; disk I/O and decoding run off main.
    func request(host: String, environment: ServerEnvironment?) {
        guard iconsEnabled(), image(for: host) == nil, inflight[host] == nil, !missing.contains(host) else { return }
        let epoch = generation, id = UUID()
        let disk = self.disk, diskEpoch = disk.currentEpoch()
        let source = Self.url(for: host, environment: environment)
        let task = Task {
            defer {
                // A late completion must not remove a newer request for the same host.
                if inflight[host]?.id == id { inflight.removeValue(forKey: host) }
            }
            if let cached = await Self.offMain({ disk.read(host) }), let cg = cached {
                guard !Task.isCancelled, generation == epoch, inflight[host]?.id == id, iconsEnabled() else { return }
                insert(Self.nsImage(from: cg), cost: cg.bytesPerRow * cg.height, for: host)
                return
            }
            guard !Task.isCancelled, generation == epoch, inflight[host]?.id == id, iconsEnabled(),
                  let source else { return }
            let session = makeSession()
            let placeholder = placeholderHash(for: environment, session: session)
            let result = try? await fetch(source, session)
            guard !Task.isCancelled, generation == epoch, inflight[host]?.id == id, iconsEnabled() else { return }
            let placeholderData = await placeholder.value
            guard !Task.isCancelled, generation == epoch, inflight[host]?.id == id, iconsEnabled() else { return }
            guard let (data, response) = result,
                  (response as? HTTPURLResponse)?.statusCode == 200 else {
                missing.insert(host)
                return
            }
            let decoded: (cgImage: CGImage, hash: Data)? = await Self.offMain {
                guard let cg = Self.thumbnailCGImage(data), CGFloat(cg.width) / 2 >= 8 else { return nil }
                return (cg, Data(SHA256.hash(data: data)))
            } ?? nil
            guard !Task.isCancelled, generation == epoch, inflight[host]?.id == id, iconsEnabled() else { return }
            guard let decoded, placeholderData != decoded.hash else {
                missing.insert(host)
                return
            }
            insert(Self.nsImage(from: decoded.cgImage),
                   cost: decoded.cgImage.bytesPerRow * decoded.cgImage.height, for: host)
            _ = await Self.offMain { disk.write(data, for: host, expectedEpoch: diskEpoch) }
        }
        inflight[host] = Request(id: id, task: task)
    }

    private func placeholderHash(for environment: ServerEnvironment?, session: URLSession) -> Task<Data?, Never> {
        guard let probe = Self.url(for: "triwarden-no-icon.invalid", environment: environment) else { return Task { nil } }
        let key = probe.host() ?? ""
        if let task = placeholders[key] { return task }
        let task = Task<Data?, Never> {
            guard let (data, _) = try? await fetch(probe, session) else { return nil }
            return Data(SHA256.hash(data: data))
        }
        placeholders[key] = task
        return task
    }

    /// Releases decoded icons and invalidates all pending writes, retaining encrypted disk entries.
    func clearMemory() {
        generation &+= 1
        reloadToken &+= 1
        inflight.values.forEach { $0.task.cancel() }
        inflight = [:]
        placeholders.values.forEach { $0.cancel() }
        placeholders = [:]
        images = [:]
        for slot in slots.values where slot.image != nil { slot.image = nil }
        costs = [:]
        access = [:]
        memoryCost = 0
        clock = 0
        missing = []
    }

    /// Explicitly forget both tiers, e.g. when icons are turned off in Settings.
    func clear() {
        clearMemory()
        disk.clear()
    }

    static func url(for host: String, environment: ServerEnvironment?) -> URL? {
        let safe = host.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
        guard !safe.isEmpty, let root = environment?.iconsURL else { return nil }
        return root.appending(path: "\(safe)/icon.png")
    }

    /// The icon decoded at no more than 128 px (it's never drawn larger than ~60 pt), so a site's 512 px favicon
    /// doesn't sit in memory at full size. Kept at its own size when smaller.
    static func thumbnail(_ data: Data, maxPixels: Int = 128) -> NSImage? {
        guard let cg = thumbnailCGImage(data, maxPixels: maxPixels) else { return nil }
        return nsImage(from: cg)
    }

    private nonisolated static func thumbnailCGImage(_ data: Data, maxPixels: Int = 128) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func nsImage(from cgImage: CGImage) -> NSImage {
        // Points at 2×, so it stays sharp on Retina.
        NSImage(cgImage: cgImage, size: NSSize(width: CGFloat(cgImage.width) / 2, height: CGFloat(cgImage.height) / 2))
    }

    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }

    /// Runs synchronous I/O or decoding on `worker` without blocking the main actor or leaking continuations on cancel.
    private nonisolated static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T? {
        if Task.isCancelled { return nil }
        let flag = CancelFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                worker.addOperation {
                    guard !flag.isCancelled else {
                        continuation.resume(returning: nil)
                        return
                    }
                    continuation.resume(returning: work())
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    /// Thread-safe encrypted disk tier: serializes directory wipes (`clear`) against in-flight background writes.
    private final class DiskCache: @unchecked Sendable {
        let cacheDir: URL
        let key: SymmetricKey
        private let lock = NSLock()
        private var epoch: UInt64 = 0

        init(cacheDir: URL, key: SymmetricKey) {
            self.cacheDir = cacheDir
            self.key = key
        }

        func currentEpoch() -> UInt64 {
            lock.withLock { epoch }
        }

        private func fileURL(_ host: String) -> URL {
            let name = HMAC<SHA256>.authenticationCode(for: Data(host.utf8), using: key)
                .map { String(format: "%02x", $0) }.joined()
            return cacheDir.appending(path: name)
        }

        func read(_ host: String) -> CGImage? {
            guard let sealed = try? Data(contentsOf: fileURL(host)),
                  let box = try? AES.GCM.SealedBox(combined: sealed),
                  let data = try? AES.GCM.open(box, using: key) else { return nil }
            return IconStore.thumbnailCGImage(data)
        }

        func write(_ data: Data, for host: String, expectedEpoch: UInt64) {
            guard let sealed = try? AES.GCM.seal(data, using: key).combined else { return }
            let url = fileURL(host)
            lock.withLock {
                guard epoch == expectedEpoch else { return }
                try? sealed.write(to: url, options: .atomic)
            }
        }

        func clear() {
            lock.withLock {
                epoch &+= 1
                try? FileManager.default.removeItem(at: cacheDir)
                try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            }
        }
    }
}

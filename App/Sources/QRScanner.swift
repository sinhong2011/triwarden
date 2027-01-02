import AppKit
import ScreenCaptureKit
import Vision

/// Read just the chosen source, once. Picking a window does not inspect the clipboard.
@MainActor
enum QRScanner {
    enum Source { case window, clipboard }

    enum Failure: LocalizedError {
        case noImage, noCode, notTwoStep, invalid, migration, capture

        var errorDescription: String? {
            switch self {
            case .noImage: String(localized: "Copy an image of the QR code, then try again.")
            case .noCode: String(localized: "No QR code found there. Make it larger on screen and try again.")
            case .notTwoStep: String(localized: "That QR code isn't a two-step login code.")
            case .invalid: String(localized: "That doesn't look like a valid one-time code secret.")
            case .migration: String(localized: "That's a Google Authenticator export. Show the site's own QR code instead.")
            case .capture: String(localized: "Couldn't look at that window.")
            }
        }
    }

    /// The picker and VoiceOver receive only these labels and an opaque row identity.
    struct Choice: Identifiable {
        let id = UUID()
        var label: String
    }

    struct Result {
        let choices: [Choice]
        private let values: [UUID: CodeSetupInput]

        init(payloads: [String]) throws {
            guard !payloads.isEmpty else { throw Failure.noCode }
            var seen = Set<String>()
            let links = payloads.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.lowercased().hasPrefix("otpauth://") && seen.insert($0).inserted }
            let keys = Set(links.compactMap { URLComponents(string: $0) }.flatMap(CodeSetupInput.setupKeys))
            var choices = [Choice]()
            var values = [UUID: CodeSetupInput]()
            for link in links {
                guard var input = CodeSetupInput(link) else { continue }
                input.hideKeys(keys)
                let label = [input.issuer, input.account].compactMap { $0 }.joined(separator: " · ")
                let choice = Choice(label: label.isEmpty ? String(localized: "QR code \(choices.count + 1)") : label)
                choices.append(choice)
                values[choice.id] = input
            }
            guard !choices.isEmpty else {
                if !links.isEmpty { throw Failure.invalid }
                if payloads.contains(where: { $0.lowercased().hasPrefix("otpauth-migration://") }) { throw Failure.migration }
                throw Failure.notTwoStep
            }
            // A site can show two keys for the same login. Use their position
            // in the image, never a key fragment, to distinguish their labels.
            let groups = Dictionary(grouping: choices, by: \.label)
            for index in choices.indices where (groups[choices[index].label]?.count ?? 0) > 1 {
                choices[index].label = String(localized: "QR code \(index + 1)") + " · " + choices[index].label
            }
            self.choices = choices
            self.values = values
        }

        var single: CodeSetupInput? { choices.count == 1 ? values.values.first : nil }
        func input(for choice: Choice) -> CodeSetupInput? { values[choice.id] }
    }

    /// A scan starts with no changes to the form. Only a single valid result or
    /// a click on a current row can replace the user's input.
    enum Scan {
        case idle, capturing, choosing(Result)

        var active: Bool { if case .idle = self { false } else { true } }
        var capturingImage: Bool { if case .capturing = self { true } else { false } }
        var choices: [Choice] { if case .choosing(let result) = self { result.choices } else { [] } }

        mutating func receive(_ result: Result?) -> CodeSetupInput? {
            guard capturingImage else { return nil }
            self = .idle
            guard let result else { return nil }
            if let input = result.single { return input }
            self = .choosing(result)
            return nil
        }

        mutating func choose(_ choice: Choice) -> CodeSetupInput? {
            guard case .choosing(let result) = self, let input = result.input(for: choice) else { return nil }
            self = .idle
            return input
        }
    }

    static func scan(from source: Source) async throws -> Result? {
        try await scan(from: source, window: windowPayloads, clipboard: {
            guard let image = clipboardImage() else { throw Failure.noImage }
            return payloads(in: image)
        })
    }

    static func scan(from source: Source, window: @MainActor () async throws -> [String]?,
                     clipboard: @MainActor () throws -> [String]) async throws -> Result? {
        try Task.checkCancellation()
        let payloads: [String]
        switch source {
        case .window:
            guard let picked = try await window() else { return nil }
            payloads = picked
        case .clipboard:
            payloads = try clipboard()
        }
        try Task.checkCancellation()
        return try Result(payloads: payloads)
    }

    private static func windowPayloads() async throws -> [String]? {
        guard let filter = await Picker.pick(), !Task.isCancelled else { return nil }
        let config = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        config.width = max(1, Int(filter.contentRect.width * scale))
        config.height = max(1, Int(filter.contentRect.height * scale))
        config.showsCursor = false
        let image: CGImage
        do { image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) } catch { throw Failure.capture }
        try Task.checkCancellation()
        return payloads(in: image)
    }

    nonisolated static func payloads(in image: CGImage) -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try? VNImageRequestHandler(cgImage: image).perform([request])
        // Vision uses bottom-left coordinates. Group near-level codes on the same
        // line so that numbered, unlabeled results follow the image's reading order.
        return request.results?.sorted { lhs, rhs in
            let left = lhs.boundingBox, right = rhs.boundingBox
            let row = Int(left.midY * 20), other = Int(right.midY * 20)
            return row == other ? left.minX < right.minX : row > other
        }.compactMap(\.payloadStringValue) ?? []
    }

    private static func clipboardImage() -> CGImage? {
        guard let image = NSImage(pasteboard: .general) else { return nil }
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// The system's content-sharing picker, for one pick.
    @MainActor private final class Picker: NSObject, SCContentSharingPickerObserver {
        /// A filter is only read on the main actor once picked.
        struct Picked: @unchecked Sendable { let filter: SCContentFilter }
        private var continuation: CheckedContinuation<Picked?, Never>?
        private static var current: Picker?

        @MainActor static func pick() async -> SCContentFilter? {
            guard current == nil else { return nil }
            let picker = SCContentSharingPicker.shared
            let observer = Picker()
            current = observer
            var config = SCContentSharingPickerConfiguration()
            config.allowedPickerModes = [.singleWindow]
            config.excludedBundleIDs = Bundle.main.bundleIdentifier.map { [$0] } ?? []
            picker.defaultConfiguration = config
            picker.maximumStreamCount = 1
            picker.add(observer)
            picker.isActive = true
            let filter: Picked? = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    observer.continuation = continuation
                    picker.present()
                }
            } onCancel: {
                Task { @MainActor in observer.finish(nil) }
            }
            picker.remove(observer)
            picker.isActive = false
            current = nil
            return filter?.filter
        }

        private func finish(_ filter: SCContentFilter?) {
            continuation?.resume(returning: filter.map(Picked.init))
            continuation = nil
        }

        nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
            nonisolated(unsafe) let filter = filter
            Task { @MainActor in self.finish(filter) }
        }

        nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
            Task { @MainActor in self.finish(nil) }
        }

        nonisolated func contentSharingPickerStartDidFailWithError(_ error: any Error) {
            Task { @MainActor in self.finish(nil) }
        }
    }
}

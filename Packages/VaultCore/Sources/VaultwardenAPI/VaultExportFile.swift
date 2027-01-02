import Darwin
import Foundation

extension VaultExport {
    /// The save panel grants access to the chosen file, not its entire parent.
    /// Ask Foundation for a private replacement directory on that file's volume.
    public static func save(_ data: Data, to destination: URL) throws {
        try save(data, to: destination, before: { _, _ in })
    }

    enum SaveStep { case create, write, replace }

    static func save(_ data: Data, to destination: URL, before: (SaveStep, URL) throws -> Void) throws {
        let files = FileManager.default
        let directory = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                      appropriateFor: destination, create: true)
        defer { try? files.removeItem(at: directory) }
        let temporary = directory.appendingPathComponent(UUID().uuidString)
        func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

        try before(.create, temporary)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw failure() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try before(.write, temporary)
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        try before(.replace, temporary)
        // A single rename is the commit point. No fallible cleanup can turn a
        // completed replacement into an apparent failure and invite a retry.
        guard rename(temporary.path, destination.path) == 0 else { throw failure() }
        let parent = open(destination.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if parent >= 0 { _ = fsync(parent); close(parent) }
    }
}

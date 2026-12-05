import Darwin
import Foundation

public enum TrialFile {
    public static func load(_ url: URL) throws -> QueueSnapshot {
        try JSONDecoder().decode(QueueSnapshot.self, from: Data(contentsOf: url))
    }

    public static func save(_ snapshot: QueueSnapshot, at url: URL) throws {
        try write(snapshot, at: url, replace: false)
    }

    /// Create private bytes first, then publish the complete file. A new snapshot can never replace an older one.
    static func write<T: Encodable>(_ object: T, at url: URL, replace: Bool) throws {
        let data = try JSONEncoder().encode(object)
        let directory = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var template = Array(directory.appendingPathComponent(".sonos-XXXXXX").path.utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw ProbeError("Cannot create a private file in \(directory.path).") }
        let temporary = String(cString: template)
        defer { unlink(temporary) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        let result = replace ? rename(temporary, url.path) : link(temporary, url.path)
        guard result == 0 else {
            throw ProbeError("Could not save \(url.lastPathComponent). Check permissions and use a new name for each inspection.")
        }
    }

    static func exclusively<T>(at url: URL, _ operation: () async throws -> T) async throws -> T {
        // An exclusive directory lock lets maintenance retire snapshots and their lock files together.
        let directory = open(url.deletingLastPathComponent().path, O_RDONLY)
        guard directory >= 0 else { throw ProbeError("Cannot open the snapshot directory.") }
        defer { close(directory) }
        guard flock(directory, LOCK_SH | LOCK_NB) == 0 else { throw ProbeError("The recovery history is being updated. Try again.") }
        let fd = open(url.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ProbeError("Cannot lock this snapshot.") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ProbeError("Another operation is using this snapshot.") }
        return try await operation()
    }
}

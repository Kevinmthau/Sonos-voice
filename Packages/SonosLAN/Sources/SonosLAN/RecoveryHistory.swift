import CryptoKit
import Darwin
import Foundation

/// The same evidence as a completed snapshot and journal, without track metadata or speaker addresses.
struct RestoreLink: Codable, Equatable {
    let captured: Date
    let coordinator: String
    let members: Set<String>
    let orderDigest: Data
    let from: Int
    let to: Int

    init?(_ record: Recovery, snapshot: QueueSnapshot) {
        guard record.restored, record.captured == snapshot.captured,
              record.coordinator == snapshot.group.coordinator.id,
              record.order == snapshot.listing.identities else { return nil }
        captured = record.captured
        coordinator = record.coordinator
        members = Set(snapshot.group.members.map(\.id))
        orderDigest = Self.digest(record.order)
        from = snapshot.listing.updateID
        to = record.revision
    }

    static func digest(_ order: [String]) -> Data {
        // Queue identities are fixed-width SHA-256 hex strings. Include their order and duplicates.
        Data(SHA256.hash(data: Data(order.joined(separator: "\n").utf8)))
    }
}

extension TrialFile {
    static func restoreLinks(in directory: URL, for group: RoomGroup, order: [String], since date: Date) throws -> [RestoreLink] {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let digest = RestoreLink.digest(order)
        let members = Set(group.members.map(\.id))
        return files.compactMap { url in
            let link: RestoreLink?
            switch url.pathExtension {
            case "restored":
                link = try? read(RestoreLink.self, at: url)
            case "recovery":
                guard let record = try? read(Recovery.self, at: url), record.restored, record.captured >= date,
                      record.coordinator == group.coordinator.id, record.order == order,
                      let before = try? load(url.deletingPathExtension()) else { return nil }
                link = RestoreLink(record, snapshot: before)
            default: return nil
            }
            guard let link, link.captured >= date, link.coordinator == group.coordinator.id,
                  link.members == members, link.orderDigest == digest else { return nil }
            return link
        }
    }

    /// Only UUID-named snapshots in the app's private history are eligible for automatic retention.
    public static func pruneCompleted(in directory: URL, before cutoff: Date) throws {
        let fd = open(directory.path, O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
        let manager = FileManager.default
        let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])
        var snapshots = Set<URL>()
        var records: [URL: Recovery] = [:]
        var oldestPending: [String: Date] = [:]
        for url in files {
            let base = ["recovery", "restored", "lock"].contains(url.pathExtension) ? url.deletingPathExtension() : url
            guard base.pathExtension == "json", UUID(uuidString: base.deletingPathExtension().lastPathComponent) != nil,
                  try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            snapshots.insert(base)
            if url.pathExtension == "recovery" {
                // A damaged journal may still be recoverable. Leave the directory intact on decode failure.
                let record = try read(Recovery.self, at: url)
                records[base] = record
                if !record.restored { oldestPending[record.coordinator] = min(oldestPending[record.coordinator] ?? record.captured, record.captured) }
            }
        }
        for base in snapshots {
            let journal = base.appendingPathExtension("recovery")
            let proof = base.appendingPathExtension("restored")
            let lock = base.appendingPathExtension("lock")
            let record = records[base]
            if record?.restored == false { continue }
            let present = [base, journal, lock].filter { manager.fileExists(atPath: $0.path) }
            if let recent = try present.compactMap({ try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }).max(),
               recent >= cutoff { continue }

            if let record, oldestPending[record.coordinator].map({ $0 <= record.captured }) == true {
                if !manager.fileExists(atPath: proof.path) {
                    guard let link = RestoreLink(record, snapshot: try load(base)) else { continue }
                    try write(link, at: proof, replace: false)
                } else {
                    let link = try read(RestoreLink.self, at: proof)
                    guard link.coordinator == record.coordinator, link.captured == record.captured,
                          link.to == record.revision, link.orderDigest == RestoreLink.digest(record.order) else { continue }
                    if manager.fileExists(atPath: base.path), try RestoreLink(record, snapshot: load(base)) != link { continue }
                }
            }
            for url in present { try manager.removeItem(at: url) }
            if manager.fileExists(atPath: proof.path) {
                let link = try read(RestoreLink.self, at: proof)
                if oldestPending[link.coordinator].map({ $0 <= link.captured }) != true { try manager.removeItem(at: proof) }
            }
        }
    }

    private static func read<T: Decodable>(_ type: T.Type, at url: URL) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }
}

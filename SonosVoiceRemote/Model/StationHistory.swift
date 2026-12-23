import Foundation
import SonosLAN

/// Listening is shared between stations in one Sonos household. Day-sized pages keep the cost
/// of recording one more play independent of how much music the listener played this month.
@MainActor
final class StationHistory {
    private struct Page: Codable {
        let day: Int
        var plays: [String: [StationPlay]] = [:]
    }

    private struct Occurrence: Codable {
        let song: String
        let index: Int?
        let date: Date
        let sessionID: UUID?
    }

    private let defaults: UserDefaults
    private let prefix = "remote.stationHistory."
    private var pages: [Int: Page] = [:]
    private var last: [String: Occurrence] = [:]
    private var elapsed: [String: TimeInterval] = [:]
    private var starts: [String: [StationPlay]] = [:]
    private static let day: TimeInterval = 86_400

    init(_ defaults: UserDefaults) {
        self.defaults = defaults
        last = load("last") ?? [:]
        starts = load("starts") ?? [:]
        let days: [Int] = load("days") ?? []
        for day in days { pages[day] = load(String(day)) }
    }

    private func load<T: Decodable>(_ key: String) -> T? {
        defaults.data(forKey: prefix + key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private func store(_ value: some Encodable, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: prefix + key) }
    }

    func clear() {
        for day in pages.keys { defaults.removeObject(forKey: prefix + String(day)) }
        for key in ["last", "starts", "days"] { defaults.removeObject(forKey: prefix + key) }
        pages = [:]
        last = [:]
        elapsed = [:]
        starts = [:]
    }

    func prune(at now: Date) {
        let cutoff = now.addingTimeInterval(-90 * Self.day)
        let day = dayOf(cutoff)
        for old in pages.keys where old < day {
            pages[old] = nil
            defaults.removeObject(forKey: prefix + String(old))
        }
        if var page = pages[day] {
            for home in page.plays.keys { page.plays[home]?.removeAll { $0.date <= cutoff } }
            pages[day] = page
            store(page, String(day))
        }
        last = last.filter { $0.value.date > cutoff }
        starts = starts.mapValues { $0.filter { now.timeIntervalSince($0.date) < 7 * Self.day } }
        store(starts, "starts")
        store(last, "last")
        store(Array(pages.keys), "days")
    }

    private func dayOf(_ time: Date) -> Int { Int(floor(time.timeIntervalSince1970 / Self.day)) }

    func plays(in home: String) -> [StationPlay] {
        pages.keys.sorted().flatMap { pages[$0]?.plays[home] ?? [] }
    }

    func openings(in home: String) -> [StationTrack] { (starts[home] ?? []).map(\.track) }

    func opened(_ track: StationTrack, in home: String, at now: Date) {
        starts[home] = Array(((starts[home] ?? []) + [StationPlay(track: track, date: now)]).suffix(12))
        store(starts, "starts")
    }

    /// Polls are of the coordinator alone. An index can distinguish two copies of a song in a queue.
    /// A pause, a missed poll or a coordinator handoff is insufficient evidence of another play.
    func isNew(_ reading: NowPlaying, in home: String, at now: Date, sessionID: UUID? = nil) -> Bool {
        guard reading.state == "PLAYING", let song = reading.appleSong else { return false }
        let key: String
        switch song {
        case .catalog(let id), .library(let id): key = id
        }
        let previous = last[home]
        let restarted = reading.elapsed.map { $0 <= 2 && (elapsed[home] ?? 0) > 10 } ?? false
        elapsed[home] = reading.elapsed
        // A verified new station session is evidence of a new play even at the same position.
        // Unverified observations never invalidate a known session just because ownership is absent.
        let newSession = sessionID.map { $0 != previous?.sessionID } ?? false
        if !restarted, !newSession, let previous, previous.song == key, previous.index == reading.queueIndex,
           now.timeIntervalSince(previous.date) < 90 * Self.day { return false }
        last[home] = Occurrence(song: key, index: reading.queueIndex, date: now, sessionID: sessionID)
        return true
    }

    func enrich(_ basic: StationTrack, with found: StationTrack, in home: String, at date: Date) {
        let day = dayOf(date)
        guard let index = pages[day]?.plays[home]?.lastIndex(where: { $0.date == date && $0.track == basic }) else { return }
        var track = found
        if !basic.id.isEmpty { track.id = basic.id }
        pages[day]?.plays[home]?[index] = StationPlay(track: track, date: date)
        store(pages[day], String(day))
    }

    func record(_ track: StationTrack, in home: String, at now: Date) {
        let day = dayOf(now)
        if pages[day] == nil { prune(at: now) }
        // History needs recording and artist identity only.
        let song = StationTrack(id: track.id, title: track.title, artist: track.artist, artistID: track.artistID, isrc: track.isrc)
        pages[day, default: Page(day: day)].plays[home, default: []].append(StationPlay(track: song, date: now))
        store(pages[day], String(day))
        store(Array(pages.keys), "days")
        store(last, "last")
    }
}

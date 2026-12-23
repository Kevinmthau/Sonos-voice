import Foundation

struct StationPlay: Codable, Sendable {
    let track: StationTrack
    let date: Date
}

/// The entire accepted queue stays out of a refill. Only the current position anchors its timetable.
/// A skip can move this estimate, but never adds a play to the history.
struct StationPosition: Sendable {
    var tracks: [StationTrack] = []
    var index = 0
    var elapsed: TimeInterval = 0
}

struct StationPlanner: Sendable {
    var station: CustomStation
    let now: Date
    var plays: [StationPlay] = []
    var openings: [StationTrack] = []
    var ratings: [StationRating] = []
    var position = StationPosition()
    var excluding: [StationTrack] = []
    var avoidOpening: StationTrack?

    /// Index observed IDs once. Only entries without a catalog ID need the more expensive name comparison.
    private struct Recordings {
        var ids = Set<String>()
        var codes = Set<String>()
        var unnamed: [StationTrack] = []

        mutating func add(_ track: StationTrack) {
            if track.id.isEmpty { unnamed.append(track) } else { ids.insert(track.id) }
            if let code = track.recordingCode { codes.insert(code) }
        }

        func contains(_ track: StationTrack) -> Bool {
            ids.contains(track.id) || track.recordingCode.map(codes.contains) == true
                || unnamed.contains { $0.sameRecording(as: track) }
        }
    }

    /// Keep both the catalog ID and the credit for songs where only one side has an ID.
    /// Two artists with distinct IDs can share the same name.
    private struct ArtistTimes {
        var byID: [String: Date] = [:]
        var byName: [String: Date] = [:]
        var withoutID: [String: Date] = [:]

        mutating func note(_ track: StationTrack, at time: Date) {
            let name = track.artistKey
            if !name.isEmpty { byName[name] = max(byName[name] ?? .distantPast, time) }
            if let id = track.artistCode {
                byID[id] = max(byID[id] ?? .distantPast, time)
            } else if !name.isEmpty {
                withoutID[name] = max(withoutID[name] ?? .distantPast, time)
            }
        }

        func last(_ candidate: Candidate) -> Date {
            guard let id = candidate.track.artistCode else { return byName[candidate.name] ?? .distantPast }
            return max(byID[id] ?? .distantPast, withoutID[candidate.name] ?? .distantPast)
        }
    }

    private struct Candidate {
        let track: StationTrack
        let seed: Int
        let weight: Double
        let recent: Bool
        let artist: String
        let name: String
    }

    /// Only catalog relationships count as distance. A broad genre alone requires Adventurous.
    private func affinity(_ track: StationTrack, to seed: StationTrack, in pool: StationPool) -> Double {
        let same = seed.sameArtist(as: track)
        let nearby = pool.similar[seed.artistID ?? ""] ?? []
        let artist = track.artistID ?? ""
        let direct = nearby.contains(artist)
        let context = !seed.playlists.isDisjoint(with: track.playlists)
        let genres = seed.genres.intersection(track.genres).filter { $0.lowercased() != "music" }
        let genre = !genres.isEmpty
        let base: Double
        switch station.variety {
        case .narrow:
            guard same || ((context || direct) && (genre || seed.genres.isEmpty || track.genres.isEmpty)) else { return 0 }
            base = same ? 9 : 3
        case .balanced:
            guard same || context || direct else { return 0 }
            base = same ? 5 : direct ? 4 : 2
        case .adventurous:
            guard same || context || direct || genre || nearby.contains(where: { pool.similar[$0]?.contains(artist) == true }) else { return 0 }
            base = same ? 2 : 3
        }
        return base + (context ? 3 : 0) + Double(min(3, genres.count)) * 2 + (direct ? 1 : 0)
    }

    private func boost(_ track: StationTrack, likes: [StationTrack], in pool: StationPool) -> Double {
        var best = 1.0
        for liked in likes {
            if liked.sameArtist(as: track) { return 4 }
            if !liked.playlists.isDisjoint(with: track.playlists) ||
                pool.similar[liked.artistID ?? ""]?.contains(track.artistID ?? "") == true {
                best = max(best, 2.5)
            } else if liked.genres.intersection(track.genres).contains(where: { $0.lowercased() != "music" }) {
                best = max(best, 1.4)
            }
        }
        return best
    }

    /// The clock and draws (in 0..<1) come from the caller. No Apple Music or speaker requests happen here.
    func mix(from pool: StationPool, count: Int, draw: () -> Double = { Double.random(in: 0..<1) }) -> [StationTrack] {
        guard !pool.seeds.isEmpty, count > 0 else { return [] }
        let spacing = TimeInterval(station.artistMinutes * 60)
        let cutoff = now.addingTimeInterval(-TimeInterval(station.repeatDays * 86400))
        var excluded = Recordings(), familiar = Recordings(), recent = Recordings()
        var artists = ArtistTimes()
        for play in plays {
            if play.date > cutoff { excluded.add(play.track) }
            if now.timeIntervalSince(play.date) < spacing { artists.note(play.track, at: play.date) }
            familiar.add(play.track)
        }
        for track in openings { recent.add(track) }
        for seed in station.seeds where seed.kind == .song { excluded.ids.insert(seed.catalogID) }
        for seed in pool.seeds where !seed.id.isEmpty { excluded.add(seed) }
        for rating in ratings where rating.feedback == .down { excluded.add(rating.track) }
        let likes = ratings.filter { $0.feedback == .up }.map(\.track)
        for track in excluding { excluded.add(track) }

        var start = now
        if position.tracks.indices.contains(position.index) {
            start = now.addingTimeInterval(-max(0, position.elapsed))
            for track in position.tracks.prefix(position.index) { start.addTimeInterval(-track.length) }
        }
        var represented = Array(repeating: 0, count: pool.seeds.count)
        func bestFit(_ track: StationTrack) -> (seed: Int, score: Double) {
            var best = (seed: 0, score: 0.0)
            for (i, seed) in pool.seeds.enumerated() {
                let score = affinity(track, to: seed, in: pool)
                if score > best.score { best = (i, score) }
            }
            return best
        }
        for track in position.tracks {
            excluded.add(track)
            artists.note(track, at: start)
            start.addTimeInterval(track.length)
            let fit = bestFit(track)
            if fit.score > 0 { represented[fit.seed] += 1 }
        }
        start = max(now, start)

        var choices: [Candidate] = []
        var perArtist: [String: Int] = [:]
        for track in pool.candidates {
            guard !track.id.isEmpty, !excluded.contains(track) else { continue }
            let fit = bestFit(track)
            guard fit.score > 0 else { continue }
            let name = track.artistKey
            let artist = track.artistCode ?? name
            guard !artist.isEmpty else { continue }
            // Unknown library membership is weaker evidence of novelty than a confirmed absence.
            let novelty: Double = familiar.contains(track) || track.inLibrary == true ? -1 : track.inLibrary == false ? 1 : 0.25
            let discovery = pow(4.0, (station.discovery * 2 - 1) * novelty)
            let weight = fit.score * discovery * boost(track, likes: likes, in: pool)
            choices.append(Candidate(track: track, seed: fit.seed, weight: weight, recent: recent.contains(track), artist: artist, name: name))
            perArtist[artist, default: 0] += 1
            excluded.add(track)
        }

        var result: [StationTrack] = []
        while result.count < count && !choices.isEmpty && !Task.isCancelled {
            let slot = result.count + position.tracks.count
            var available = choices.filter { start.timeIntervalSince(artists.last($0)) >= spacing }
            if slot == 0, let avoidOpening { available.removeAll { $0.track.sameRecording(as: avoidOpening) } }
            guard let least = available.map({ represented[$0.seed] }).min() else { break }
            // Give the least represented viable seeds the next turn, even if one artist has hundreds of songs.
            available.removeAll { represented[$0.seed] != least }
            if slot == 0 {
                if available.contains(where: { !$0.recent }) {
                    available.removeAll(where: \.recent)
                } else if available.count > 1, let last = openings.suffix(3).first {
                    available.removeAll { $0.track.sameRecording(as: last) }
                }
            }
            func weight(_ candidate: Candidate) -> Double {
                let penalty = slot < 5 && candidate.recent ? 0.08 : 1
                return candidate.weight * penalty / sqrt(Double(perArtist[candidate.artist] ?? 1))
            }
            var point = draw() * available.reduce(0) { $0 + weight($1) }
            let winner = available.first { candidate in
                point -= weight(candidate)
                return point < 0
            } ?? available[available.count - 1]
            represented[winner.seed] += 1
            result.append(winner.track)
            artists.note(winner.track, at: start)
            start.addTimeInterval(winner.track.length)
            choices.removeAll { $0.track.id == winner.track.id }
        }
        return result
    }
}

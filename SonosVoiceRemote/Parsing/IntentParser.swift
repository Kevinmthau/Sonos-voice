import Foundation

protocol IntentParsing {
    func parse(_ transcript: String, availableRooms: [SonosRoom], selectedRoom: SonosRoom?) -> ParsedVoiceIntent?
}

struct IntentParser: IntentParsing {
    func parse(_ transcript: String, availableRooms: [SonosRoom], selectedRoom: SonosRoom?) -> ParsedVoiceIntent? {
        let words = normalize(transcript)
        guard !words.isEmpty else { return nil }
        let rooms = availableRooms.map { (room: $0, words: normalize($0.name)) }
            .filter { !$0.words.isEmpty }
            .sorted { $0.words.count > $1.words.count }

        if words == "play" || words.hasPrefix("play ") {
            return play(transcript, payload: String(words.dropFirst(4)).trimmingCharacters(in: .whitespaces),
                        rooms: rooms, selected: selectedRoom)
        }

        // Match room names with ordinary punctuation folding (e.g. Studio-2 and Studio 2).
        // Keep each signed numeric argument in the same word position so -90 can never become 90.
        let searchable = " \(words) "
        let signed = transcript.replacingOccurrences(of: #"[\p{Pd}−➖]\s*[.,]?(?=\d)"#, with: " minus", options: .regularExpression)
        var commandWords = normalize(signed).split(separator: " ")
        var target: String?
        for room in rooms {
            let forms = ["in the ", "in ", "on the ", "on ", "the ", ""]
            if let range = forms.lazy.compactMap({ searchable.range(of: " \($0)\(room.words) ") }).first {
                target = room.room.name
                let start = searchable[..<range.lowerBound].split(separator: " ").count
                let count = searchable[range].split(separator: " ").count
                commandWords.removeSubrange(start..<(start + count))
                break
            }
        }
        var command = commandWords.joined(separator: " ")
        let everywhere = removeSuffix(["in every room", "in all rooms", "all rooms", "everywhere", "all"], from: &command)
        guard !everywhere || target == nil else { return nil }
        let action: SonosAction
        var volume: Int?
        switch command {
        case "pause", "stop": action = .pause
        case "resume", "continue": action = .resume
        case "skip", "next", "next song", "skip this":
            guard !everywhere else { return nil }
            action = .skip
        default:
            guard !everywhere else { return nil }
            _ = removeSuffix(["a little bit", "a little", "a bit", "please"], from: &command)
            if let value = volumeArgument(in: command) {
                action = .setVolume
                volume = min(100, value)
            } else if ["turn it up", "turn up", "turn the volume up", "turn up the volume", "volume up", "louder", "make it louder", "increase volume", "increase the volume"].contains(command) {
                action = .volumeUp
            } else if ["turn it down", "turn down", "turn the volume down", "turn down the volume", "volume down", "quieter", "make it quieter", "decrease volume", "decrease the volume"].contains(command) {
                action = .volumeDown
            } else {
                return nil
            }
        }
        return ParsedVoiceIntent(originalTranscript: transcript, action: action, targetRoom: everywhere ? nil : target ?? selectedRoom?.name,
                                 contentQuery: nil, volumeValue: volume, scope: everywhere ? .allRooms : .singleRoom)
    }

    private func play(_ transcript: String, payload: String, rooms: [(room: SonosRoom, words: String)],
                      selected: SonosRoom?) -> ParsedVoiceIntent? {
        var query = payload
        var target: String?
        var everywhere = false
        var provider: VoiceMusicProvider?

        // Only trailing command modifiers affect routing. Words inside a song title stay in the query.
        while !query.isEmpty {
            if provider == nil, removeSuffix(["on spotify"], from: &query) {
                provider = .spotify
            } else if provider == nil, removeSuffix(["on apple music"], from: &query) {
                provider = .appleMusic
            } else if !everywhere, ["all", "all rooms"].contains(query) {
                query = ""
                everywhere = true
            } else if !everywhere, removeSuffix(["in every room", "in all rooms", "everywhere"], from: &query) {
                everywhere = true
            } else if target == nil, let room = takeRoom(from: &query, rooms: rooms) {
                target = room.name
            } else {
                break
            }
        }
        guard !everywhere || target == nil else { return nil }
        let action: SonosAction = everywhere ? .groupAll : (query.isEmpty ? .resume : .play)
        return ParsedVoiceIntent(originalTranscript: transcript, action: action, targetRoom: everywhere ? nil : target ?? selected?.name,
                                 contentQuery: query.isEmpty ? nil : query, volumeValue: nil,
                                 scope: everywhere ? .allRooms : .singleRoom, musicProvider: provider)
    }

    private func takeRoom(from query: inout String, rooms: [(room: SonosRoom, words: String)]) -> SonosRoom? {
        for (room, name) in rooms {
            if query == name { query = ""; return room }
            if removeSuffix(["in the \(name)", "in \(name)", "on the \(name)", "on \(name)"], from: &query) { return room }
        }
        return nil
    }

    private func removeSuffix(_ phrases: [String], from text: inout String) -> Bool {
        for phrase in phrases {
            if text == phrase {
                text = ""
                return true
            }
            if text.hasSuffix(" " + phrase) {
                text.removeLast(phrase.count + 1)
                return true
            }
        }
        return false
    }

    private func volumeArgument(in command: String) -> Int? {
        let prefixes = ["set volume to ", "set the volume to ", "set volume ", "set to ", "set ",
                        "turn the volume to ", "volume to ", "volume "]
        guard let prefix = prefixes.first(where: command.hasPrefix) else { return nil }
        var value = String(command.dropFirst(prefix.count))
        if value.hasSuffix(" percent") { value.removeLast(" percent".count) }
        guard (1...3).contains(value.count), value.allSatisfy(\.isNumber) else { return nil }
        return Int(value)
    }

    private func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive], locale: .current).lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
}

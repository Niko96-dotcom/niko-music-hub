import Foundation

/// The JSON object of one song row: the song as every build reads it, plus its exact file times.
///
/// The dates inside the song are ISO text with whole seconds, but a scan reads sub-second file times. With only the
/// rounded dates, no song of a real archive equalled its rescanned self after a relaunch, so the first rescan
/// treated the whole catalog as changed and wrote every row again.
///
/// The exact times are one more key of the same object, which keeps older and newer builds safe on one database:
/// - An older build ignores the key and reads the whole-second dates as before. A date it could not read would
///   fail its whole cache load.
/// - An older build that writes the row again writes it without the key, so exact times never outlive the song
///   they were written with.
///
/// The key is left out when whole seconds lose nothing.
struct StoredSongRow: Codable {
    private(set) var song: Song

    private enum CodingKeys: String, CodingKey {
        /// `timeIntervalSinceReferenceDate` of each date, in `Song.updateFileTimes` order.
        case exactFileTimes
    }

    init(song: Song) {
        self.song = song
    }

    init(from decoder: any Decoder) throws {
        let song = try Song(from: decoder)
        // A key of another shape comes from a build this one does not know: the whole-second dates still hold.
        guard let times = try? decoder.container(keyedBy: CodingKeys.self)
            .decodeIfPresent([Double].self, forKey: .exactFileTimes) else {
            self.init(song: song)
            return
        }
        self.init(song: song, exactFileTimes: times)
    }

    /// `song` with its exact times, or as it is when their number does not fit the song.
    init(song: Song, exactFileTimes times: [Double]) {
        self.song = song
        var exact = song
        var next = 0
        exact.updateFileTimes { date in
            if next < times.count { date = Date(timeIntervalSinceReferenceDate: times[next]) }
            next += 1
        }
        if next == times.count { self.song = exact }
    }

    func encode(to encoder: any Encoder) throws {
        try song.encode(to: encoder)
        var times: [Double] = []
        var copy = song
        copy.updateFileTimes { times.append($0.timeIntervalSinceReferenceDate) }
        guard times.contains(where: { $0.rounded(.down) != $0 }), times.allSatisfy(\.isFinite) else { return }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(times, forKey: .exactFileTimes)
    }
}

private extension Song {
    /// Hands every file time of the song to `body`, in one fixed order that the stored rows depend on.
    mutating func updateFileTimes(_ body: (inout Date) -> Void) {
        for index in projectVersions.indices { body(&projectVersions[index].modifiedAt) }
        if var latest = latestCPR {
            body(&latest.modifiedAt)
            latestCPR = latest
        }
        for index in previewCandidates.indices {
            body(&previewCandidates[index].modifiedAt)
            if var delivery = previewCandidates[index].namedDeliveryModifiedAt {
                body(&delivery)
                previewCandidates[index].namedDeliveryModifiedAt = delivery
            }
        }
    }
}

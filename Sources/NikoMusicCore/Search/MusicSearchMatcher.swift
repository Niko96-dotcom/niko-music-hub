import Foundation

enum MusicSearchMatcher {
    /// Narrow precomputed snapshot of every searchable field. Built once per
    /// song at index build/sync so repeated queries reuse normalization and
    /// tokenization instead of re-folding the same metadata per query per
    /// token. No global cache: the owning MusicSearchIndex holds these rows
    /// per live shelf and drops removed ids on sync(from:)/rebuild(from:),
    /// so edited searchable metadata is visible after the owning index syncs.
    struct IndexedFields: Sendable {
        let title: String
        let titleWords: [String]
        let aliases: [String]
        let aliasWords: [[String]]
        let collaborators: [String]
        let workflowStatus: String?
        let folder: String
        let folderWords: [String]
        let projectFileNames: [String]
        let projectAppNames: [String]
        let previewFileNames: [String]
        let scanWarnings: [String]
        let appNote: String?
        let sidecarNotes: String?
        /// The exact checks over all of the above as one byte search; nil when a field is not ASCII.
        fileprivate(set) var exactText: ExactText?
    }

    /// Every searchable field of one song in one run of ASCII bytes, strongest field first. The first occurrence of
    /// a token then lies in the strongest field that holds it, so one substring search answers the whole exact
    /// cascade of `exactTokenMatch`. Control bytes separate the values. A normalized token holds only letters and
    /// digits, so it never matches across two of them.
    struct ExactText: Sendable {
        private static let valueEnd: UInt8 = 0
        private static let fieldEnd: UInt8 = 1
        /// The match for each field of `init(_:)`, in the same order. Kinds and scores are those of `exactTokenMatch`.
        private static let matches: [(kind: MusicSearchMatchKind, score: Int)] = [
            (.titleContains, 100), (.alias, 90), (.collaborator, 88), (.workflowStatus, 86), (.folderName, 60),
            (.appNote, 55), (.projectVersionFileName, 40), (.previewFileName, 40), (.scanWarning, 45), (.songNote, 50),
        ]

        private let bytes: [UInt8]

        /// Nil when a value is not ASCII: substring search then has to respect grapheme boundaries and canonical
        /// equivalence.
        init?(_ indexed: IndexedFields) {
            let fields = [
                [indexed.title], indexed.aliases, indexed.collaborators, indexed.workflowStatus.map { [$0] } ?? [], [indexed.folder],
                indexed.appNote.map { [$0] } ?? [], indexed.projectFileNames + indexed.projectAppNames, indexed.previewFileNames,
                indexed.scanWarnings, indexed.sidecarNotes.map { [$0] } ?? [],
            ]
            var bytes: [UInt8] = []
            bytes.reserveCapacity(fields.joined().reduce(fields.count) { $0 + $1.utf8.count + 1 })
            for field in fields {
                for value in field {
                    bytes.append(contentsOf: value.utf8)
                    bytes.append(Self.valueEnd)
                }
                bytes.append(Self.fieldEnd)
            }
            guard bytes.allSatisfy({ $0 < 0x80 }) else { return nil }
            self.bytes = bytes
        }

        func firstMatch(_ token: [UInt8]) -> (kind: MusicSearchMatchKind, score: Int)? {
            bytes.withUnsafeBytes { text in
                guard let start = text.baseAddress,
                      let hit = token.withUnsafeBytes({ memmem(start, text.count, $0.baseAddress, $0.count) }) else { return nil }
                let offset = UnsafeRawPointer(hit) - start
                // The title is the first value: a hit at the very start is a prefix of it.
                if offset == 0 { return (.titlePrefix, 120) }
                return Self.matches[text[..<offset].count { $0 == Self.fieldEnd }]
            }
        }
    }

    /// One normalized token of a query. `ascii` is nil when it holds other text, which only the `String` checks compare.
    struct QueryToken: Sendable {
        let text: String
        let ascii: [UInt8]?

        init(_ text: String) {
            self.text = text
            let bytes = Array(text.utf8)
            ascii = bytes.allSatisfy { $0 < 0x80 } ? bytes : nil
        }
    }

    static func precompute(song: Song) -> IndexedFields {
        let titleRaw = song.effectiveDisplayTitle
        let folderRaw = song.originalFolderName
        let aliasRaws = song.aliases
        var fields = IndexedFields(
            title: normalize(titleRaw),
            titleWords: tokens(from: titleRaw),
            aliases: aliasRaws.map { normalize($0) },
            aliasWords: aliasRaws.map { tokens(from: $0) },
            collaborators: song.collaboratorNames.map { normalize($0) },
            workflowStatus: song.workflowStatus.map { normalize($0.searchableText) },
            folder: normalize(folderRaw),
            folderWords: tokens(from: folderRaw),
            projectFileNames: song.projectVersions.map { normalize($0.fileName) },
            projectAppNames: song.projectVersions.map { normalize($0.applicationName) },
            previewFileNames: song.previewCandidates.map { normalize($0.fileName) },
            scanWarnings: song.scanWarnings.map { normalize($0) },
            appNote: song.appNote.map { normalize($0) },
            sidecarNotes: song.sidecarNotes.map { normalize($0) }
        )
        fields.exactText = ExactText(fields)
        return fields
    }

    static func tokens(from query: String) -> [String] {
        // In ASCII text the separators below are exactly the bytes `normalize` drops.
        if let words = withASCII(query, { $0.split { normalizedASCII($0) == nil }.map { normalizedASCII($0) } }) { return words }
        return query
            .split(whereSeparator: { $0.isWhitespace || (!$0.isLetter && !$0.isNumber) })
            .map { normalize(String($0)) }
            .filter { !$0.isEmpty }
    }

    static func matches(song: Song, queryTokens: [String]) -> Bool {
        guard !queryTokens.isEmpty else { return true }
        return matchScore(song: song, queryTokens: queryTokens) > 0
    }

    static func matches(precomputed fields: IndexedFields, queryTokens: [String]) -> Bool {
        guard !queryTokens.isEmpty else { return true }
        return matchScore(precomputed: fields, queryTokens: queryTokens) > 0
    }

    static func matchScore(song: Song, queryTokens: [String]) -> Int {
        matchDetails(song: song, queryTokens: queryTokens)
            .reduce(0) { $0 + $1.score }
    }

    static func matchScore(precomputed fields: IndexedFields, queryTokens: [String]) -> Int {
        matchDetails(precomputed: fields, queryTokens: queryTokens)
            .reduce(0) { $0 + $1.score }
    }

    static func matchDetails(song: Song, queryTokens: [String]) -> [MusicSearchMatchDetail] {
        guard !queryTokens.isEmpty else { return [] }
        let fields = precompute(song: song)
        return matchDetails(precomputed: fields, queryTokens: queryTokens)
    }

    static func matchDetails(precomputed fields: IndexedFields, queryTokens: [String]) -> [MusicSearchMatchDetail] {
        matchDetails(precomputed: fields, query: queryTokens.map(QueryToken.init), exactOnly: false)
    }

    /// `exactOnly` reports a song only when every token matches exactly, with the same details as the full match.
    static func matchDetails(precomputed fields: IndexedFields, query: [QueryToken], exactOnly: Bool) -> [MusicSearchMatchDetail] {
        var details: [MusicSearchMatchDetail] = []
        for token in query {
            // Search requires every token. Once one misses, later field checks
            // cannot make this song eligible again.
            guard !token.text.isEmpty,
                  let match = exactTokenMatch(token, fields: fields) ?? (exactOnly ? nil : fuzzyTokenMatch(token.text, fields: fields))
            else { return [] }
            details.append(MusicSearchMatchDetail(queryToken: token.text, kind: match.kind, score: match.score))
        }
        return details
    }

    // The cascade is ordered by tier so a weaker field never shadows a
    // stronger one: the first hit wins, and the index keeps only the best
    // tier, so exact primary beats exact secondary beats fuzzy.

    private static func exactTokenMatch(_ query: QueryToken, fields: IndexedFields) -> (kind: MusicSearchMatchKind, score: Int)? {
        if let exactText = fields.exactText, let ascii = query.ascii { return exactText.firstMatch(ascii) }
        let token = query.text

        // Pass 1: exact primary checks, highest score first.
        if fields.title.hasPrefix(token) { return (.titlePrefix, 120) }
        if fields.title.contains(token) { return (.titleContains, 100) }
        if fields.aliases.contains(where: { $0.contains(token) }) {
            return (.alias, 90)
        }
        if fields.collaborators.contains(where: { $0.contains(token) }) {
            return (.collaborator, 88)
        }
        if let statusText = fields.workflowStatus, statusText.contains(token) {
            return (.workflowStatus, 86)
        }
        if fields.folder.contains(token) { return (.folderName, 60) }
        if let normalizedAppNote = fields.appNote, normalizedAppNote.contains(token) {
            return (.appNote, 55)
        }

        // Pass 2: exact secondary checks.
        if fields.projectFileNames.contains(where: { $0.contains(token) })
            || fields.projectAppNames.contains(where: { $0.contains(token) }) {
            return (.projectVersionFileName, 40)
        }
        if fields.previewFileNames.contains(where: { $0.contains(token) }) {
            return (.previewFileName, 40)
        }
        if fields.scanWarnings.contains(where: { $0.contains(token) }) {
            return (.scanWarning, 45)
        }
        if let normalizedNotes = fields.sidecarNotes, normalizedNotes.contains(token) {
            return (.songNote, 50)
        }
        return nil
    }

    private static func fuzzyTokenMatch(_ token: String, fields: IndexedFields) -> (kind: MusicSearchMatchKind, score: Int)? {
        // Pass 3: fuzzy checks in the existing relative order.
        if fields.aliases.contains(where: { isSubsequenceWithinBound(token, in: $0) }) {
            return (.fuzzyAlias, 22)
        }
        if fields.collaborators.contains(where: { isSubsequenceWithinBound(token, in: $0) }) {
            return (.fuzzyCollaborator, 21)
        }
        if let statusText = fields.workflowStatus,
           isSubsequenceWithinBound(token, in: statusText) {
            return (.fuzzyWorkflowStatus, 21)
        }
        if isSubsequenceWithinBound(token, in: fields.folder) { return (.fuzzyFolderName, 18) }
        if fields.projectFileNames.contains(where: { isSubsequenceWithinBound(token, in: $0) }) {
            return (.fuzzyProjectVersionFileName, 17)
        }
        if fields.previewFileNames.contains(where: { isSubsequenceWithinBound(token, in: $0) }) {
            return (.fuzzyPreviewFileName, 17)
        }
        if let normalizedAppNote = fields.appNote,
           isSubsequenceWithinBound(token, in: normalizedAppNote) {
            return (.fuzzyAppNote, 21)
        }
        if let normalizedNotes = fields.sidecarNotes,
           isSubsequenceWithinBound(token, in: normalizedNotes) {
            return (.fuzzySongNote, 20)
        }
        if fields.scanWarnings.contains(where: { isSubsequenceWithinBound(token, in: $0) }) {
            return (.fuzzyScanWarning, 19)
        }

        if isSubsequenceWithinBound(token, in: fields.title) { return (.fuzzyTitle, 15) }

        if token.count >= 3 {
            if let fuzzy = fuzzyEditDistanceMatch(token: token, words: fields.titleWords, normalizedHaystack: fields.title) {
                return (.fuzzyTitle, fuzzy)
            }
            for index in fields.aliasWords.indices {
                if let fuzzy = fuzzyEditDistanceMatch(token: token, words: fields.aliasWords[index], normalizedHaystack: fields.aliases[index]) {
                    return (.fuzzyAlias, fuzzy)
                }
            }
            if let fuzzy = fuzzyEditDistanceMatch(token: token, words: fields.folderWords, normalizedHaystack: fields.folder) {
                return (.fuzzyFolderName, fuzzy)
            }
        }

        return nil
    }

    /// Runs `body` over the UTF-8 bytes of an ASCII string; nil when the string holds anything else.
    private static func withASCII<Result>(_ value: String, _ body: (UnsafeBufferPointer<UInt8>) -> Result) -> Result? {
        var value = value
        return value.withUTF8 { bytes in
            bytes.allSatisfy { $0 < 0x80 } ? body(bytes) : nil
        }
    }

    /// What normalization keeps of an ASCII byte: letters in lower case and digits.
    private static func normalizedASCII(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x61...0x7A, 0x30...0x39: byte
        case 0x41...0x5A: byte | 0x20
        default: nil
        }
    }

    private static func normalizedASCII(_ bytes: some Collection<UInt8>) -> String {
        String(unsafeUninitializedCapacity: bytes.count) { buffer in
            var count = 0
            for byte in bytes {
                guard let kept = normalizedASCII(byte) else { continue }
                buffer[count] = kept
                count += 1
            }
            return count
        }
    }

    private static let foldingLocale = Locale(identifier: "en_US_POSIX")

    static func normalize(_ value: String) -> String {
        // Folding ASCII text only lowers A to Z, and almost every file name is ASCII. Foundation takes a locale lock
        // for each string, which made this most of the index build and kept the build on one thread.
        if let ascii = withASCII(value, { normalizedASCII($0) }) { return ascii }
        // Stable search folding: Locale.current is Turkish-sensitive on some
        // hosts (ASCII "I" folds to dotless "ı"), which would split indexed
        // metadata from queries. Folding with en_US_POSIX keeps ASCII case
        // pairs stable while preserving diacritic stripping. Lowercasing uses
        // plain .lowercased(): .lowercased(with:) truncates after embedded
        // controls/NUL on this host's Foundation, dropping the remainder.
        let folded = value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: foldingLocale)
            .lowercased()
        // Keep stable POSIX folding. Once its output is ASCII,
        // byte classification is equivalent to Character's Unicode properties.
        if folded.utf8.allSatisfy({ $0 < 0x80 }) {
            let alphanumeric = folded.utf8.filter {
                (0x61...0x7A).contains($0) || (0x30...0x39).contains($0)
            }
            return String(decoding: alphanumeric, as: UTF8.self)
        }
        return folded.filter { $0.isLetter || $0.isNumber }
    }

    /// Bounded subsequence check for fuzzy matching: the needle must occur
    /// in order inside a window of at most `2 * needle.count` characters.
    /// `isSubsequence(_:in:)` itself is unchanged in meaning; this helper
    /// additionally rejects letters spread thinly across a long field.
    /// The minimal window is computed exactly (greedy match per start
    /// position ends earliest for that start, so the minimum over starts
    /// is the true minimum), not greedy-from-first-occurrence.
    static func isSubsequenceWithinBound(_ needle: String, in haystack: String) -> Bool {
        guard !needle.isEmpty else { return true }
        let bound = 2 * needle.count
        // Keep the ASCII byte fast path idea: normalized strings are mostly ASCII.
        if needle.utf8.allSatisfy({ (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) }),
           haystack.utf8.allSatisfy({ $0 < 0x80 }) {
            return isSubsequenceWithinBoundElements(
                needle: Array(needle.utf8), haystack: Array(haystack.utf8), bound: bound
            )
        }
        return isSubsequenceWithinBoundElements(
            needle: Array(needle), haystack: Array(haystack), bound: bound
        )
    }

    private static func isSubsequenceWithinBoundElements<C: Equatable>(
        needle: [C],
        haystack: [C],
        bound: Int
    ) -> Bool {
        guard !needle.isEmpty else { return true }
        guard haystack.count >= needle.count else { return false }
        // Each start searches only its 2*needle.count window. A greedy match inside
        // the window ends earliest for that start, so the minimum over starts is the
        // true minimum window. Never return false for one over-bound or missing
        // window: a later start can still succeed.
        for start in 0...(haystack.count - needle.count) {
            guard haystack[start] == needle[0] else { continue }
            let windowEnd = min(haystack.count, start + bound)
            guard windowEnd - start >= needle.count else { continue }
            var cursor = start
            var matched = true
            for element in needle {
                while cursor < windowEnd, haystack[cursor] != element {
                    cursor += 1
                }
                if cursor >= windowEnd {
                    matched = false
                    break
                }
                cursor += 1
            }
            if matched {
                return true
            }
        }
        return false
    }

    static func isSubsequence(_ needle: String, in haystack: String) -> Bool {
        guard !needle.isEmpty else { return true }
        // Normalized ASCII tokens have one byte per Character. Restrict the needle
        // to alphanumerics so raw CRLF grapheme clusters still use the Unicode path.
        if needle.utf8.allSatisfy({ (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) }),
           haystack.utf8.allSatisfy({ $0 < 0x80 }) {
            var remaining = haystack.utf8.makeIterator()
            for byte in needle.utf8 {
                var found = false
                while let candidate = remaining.next() {
                    if candidate == byte {
                        found = true
                        break
                    }
                }
                if !found { return false }
            }
            return true
        }
        var hayIndex = haystack.startIndex
        for character in needle {
            guard hayIndex < haystack.endIndex else { return false }
            while hayIndex < haystack.endIndex, haystack[hayIndex] != character {
                hayIndex = haystack.index(after: hayIndex)
            }
            guard hayIndex < haystack.endIndex else { return false }
            hayIndex = haystack.index(after: hayIndex)
        }
        return true
    }

    private static func fuzzyEditDistanceMatch(
        token: String,
        words: [String],
        normalizedHaystack: String
    ) -> Int? {
        guard token.count >= 3 else { return nil }
        // Short tokens get a tighter typo budget to keep search precise.
        let maxDistance = token.count >= 5 ? 2 : 1
        var best: Int?
        for word in words where abs(word.count - token.count) <= maxDistance {
            if let distance = boundedEditDistance(token, word, max: maxDistance) {
                let score = max(8, 24 - distance * 6)
                if best.map({ score > $0 }) ?? true {
                    best = score
                }
            }
        }
        if let best { return best }
        guard normalizedHaystack.count >= token.count else { return nil }
        // Compare against every prefix length within the typo budget: a single
        // n+m prefix only matches when the token is its subsequence, which the
        // bounded subsequence check has already accepted.
        var bestDistance: Int?
        let shortest = max(1, token.count - maxDistance)
        let longest = min(normalizedHaystack.count, token.count + maxDistance)
        for length in shortest...longest {
            if let distance = boundedEditDistance(token, String(normalizedHaystack.prefix(length)), max: maxDistance),
               bestDistance.map({ distance < $0 }) ?? true {
                bestDistance = distance
            }
        }
        if let bestDistance {
            return max(6, 20 - bestDistance * 6)
        }
        return nil
    }

    static func boundedEditDistance(_ lhs: String, _ rhs: String, max: Int) -> Int? {
        if lhs == rhs { return 0 }
        if max == 0 { return nil }
        let left = Array(lhs)
        let right = Array(rhs)
        if abs(left.count - right.count) > max { return nil }
        if left.isEmpty { return right.count <= max ? right.count : nil }
        if right.isEmpty { return left.count <= max ? left.count : nil }

        // Damerau-Levenshtein (optimal string alignment): treats a single adjacent
        // transposition as one edit, which matches the "typo" intuition callers rely on.
        var previous = Array(0...right.count)
        var current = Array(repeating: 0, count: right.count + 1)
        var beforePrevious = Array(repeating: 0, count: right.count + 1)
        for i in 1...left.count {
            current[0] = i
            var rowMin = current[0]
            for j in 1...right.count {
                let cost = left[i - 1] == right[j - 1] ? 0 : 1
                var cell = min(
                    previous[j] + 1,
                    current[j - 1] + 1,
                    previous[j - 1] + cost
                )
                if i > 1, j > 1,
                   left[i - 1] == right[j - 2],
                   left[i - 2] == right[j - 1] {
                    cell = min(cell, beforePrevious[j - 2] + 1)
                }
                current[j] = cell
                rowMin = min(rowMin, current[j])
            }
            if rowMin > max { return nil }
            beforePrevious = previous
            swap(&previous, &current)
        }
        let distance = previous[right.count]
        return distance <= max ? distance : nil
    }
}

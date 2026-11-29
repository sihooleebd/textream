import Foundation

/// One recognized word with its audio time span (seconds) and confidence.
struct TimedWord: Equatable, Sendable, Codable {
    var text: String
    var start: Double
    var end: Double
    /// 0…1, or negative when the recognizer didn't say (volatile results).
    var confidence: Double
    /// Which language's recognizer produced it.
    var stream: Int
}

/// Merges the per-language transcripts into one. Every recognizer hears the
/// same audio; for each stretch of time this keeps the words of whichever
/// recognizer heard it most confidently, so "리보솜은 ribosome …" comes out
/// in the language that was actually spoken.
struct TranscriptMerger {
    private var finals: [[TimedWord]] = []
    private var volatiles: [[TimedWord]] = []
    /// Words each language had in progress when the transcript started over;
    /// the recognizer repeats them in its next updates for that sentence.
    private var carriedOver: [[String]] = []

    /// Starts a fresh transcript (a new page) while the recognizers may be
    /// mid-sentence. Returns the in-progress words, which belong to the old
    /// page; their repeats in later updates are trimmed off.
    mutating func startOver() -> [TimedWord] {
        let pending = pendingWords
        carriedOver = volatiles.map { $0.map(\.text) }
        finals = finals.map { _ in [] }
        volatiles = volatiles.map { _ in [] }
        return pending
    }

    /// Adds a result and returns the words it kept.
    @discardableResult
    mutating func update(stream: Int, words incoming: [TimedWord], isFinal: Bool) -> [TimedWord] {
        while finals.count <= stream {
            finals.append([])
            volatiles.append([])
        }
        var words = incoming
        if stream < carriedOver.count, !carriedOver[stream].isEmpty {
            // Trim the old page's words; allow the recognizer to have revised
            // one of them.
            let old = carriedOver[stream]
            let common = zip(old, words.map(\.text)).prefix { $0 == $1 }.count
            words.removeFirst(min(words.count, max(common, old.count - 1)))
            if isFinal { carriedOver[stream] = [] }
        }
        if isFinal {
            finals[stream] += words
            volatiles[stream] = []
        } else {
            // In-progress words carry no confidence; assume this language is
            // doing as well as it has been lately.
            let recent = finals[stream].suffix(12).map(\.confidence).filter { $0 >= 0 }
            let typical = recent.isEmpty ? 0.5 : recent.reduce(0, +) / Double(recent.count)
            volatiles[stream] = words.map {
                var word = $0
                if word.confidence < 0 { word.confidence = typical }
                return word
            }
        }
        return words
    }

    /// Words not finalized yet, across all languages.
    var pendingWords: [TimedWord] { volatiles.flatMap { $0 } }

    mutating func clearPending() {
        for i in volatiles.indices { volatiles[i] = [] }
    }

    /// Latest audio time heard by any recognizer.
    var latestTime: Double {
        (finals + volatiles).compactMap { $0.last?.end }.max() ?? 0
    }

    /// The merged transcript for words ending after `since`.
    func merged(since: Double = -.infinity) -> [TimedWord] {
        var words: [TimedWord] = []
        for stream in finals.indices {
            words += finals[stream].reversed().prefix { $0.end > since }.reversed()
            words += volatiles[stream].filter { $0.end > since }
        }
        return Self.select(words)
    }

    /// Weighted interval scheduling: the set of non-overlapping words that
    /// carries the most confident speech (confidence × phones), in time order.
    static func select(_ words: [TimedWord]) -> [TimedWord] {
        // Recognizers disagree slightly about word edges.
        let tolerance = 0.08
        let sorted = words.sorted { $0.end < $1.end }
        let n = sorted.count
        guard n > 1 else { return sorted }
        let ends = sorted.map(\.end)
        var best = [Double](repeating: 0, count: n + 1)
        var taken = [Bool](repeating: false, count: n + 1)
        var previous = [Int](repeating: 0, count: n + 1)
        for i in 1...n {
            let word = sorted[i - 1]
            // Largest k < i whose first k words all end before this one starts.
            var lo = 0, hi = i - 1
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if ends[mid - 1] <= word.start + tolerance { lo = mid } else { hi = mid - 1 }
            }
            previous[i] = lo
            let phones = Double(max(1, Phonetics.transcribe(word.text).phones.count))
            let withWord = best[lo] + phones * max(0.01, word.confidence)
            if withWord > best[i - 1] {
                best[i] = withWord
                taken[i] = true
            } else {
                best[i] = best[i - 1]
            }
        }
        var result: [TimedWord] = []
        var i = n
        while i > 0 {
            if taken[i] {
                result.append(sorted[i - 1])
                i = previous[i]
            } else {
                i -= 1
            }
        }
        return result.reversed()
    }
}

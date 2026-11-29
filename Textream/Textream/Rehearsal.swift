import Foundation
import os

let rehearsalLogger = Logger(subsystem: "dev.fka.textream", category: "Rehearsal")

/// Everything captured during a rehearsal run.
struct RehearsalLog: Codable, Identifiable {
    struct Page: Codable {
        /// The page as written.
        var text: String
        /// Every recognizer's words, in seconds since the rehearsal began.
        var words: [TimedWord] = []
    }
    var id = UUID()
    var startedAt = Date()
    var pages: [Page] = []
    /// Moments (rehearsal seconds) where listening (re)started; silence
    /// across one is a stop, not a pause.
    var listeningStarts: [Double] = []
    /// Moments (≈20 per second) when the microphone heard a voice.
    var voiceActivity: [Double] = []
    var duration: Double = 0

    var hasSpeech: Bool { pages.contains { !$0.words.isEmpty } }

    /// The document's name, when the script was saved to a file.
    var documentName: String?

    /// The document's name, or the script's first words, for lists.
    var title: String {
        if let documentName, !documentName.isEmpty { return documentName }
        let first = pages.first?.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let words = splitTextIntoWords(first).filter { !$0.hasPrefix("[") && !$0.hasSuffix("]") }
        return words.isEmpty ? "Untitled" : words.prefix(8).joined(separator: " ")
    }
}

/// Saved rehearsals: an index for the list plus one JSON file per run in
/// Application Support/Rehearsals.
@Observable
final class RehearsalStore {
    static let shared = RehearsalStore()

    struct Entry: Codable, Identifiable {
        let id: UUID
        let title: String
        let startedAt: Date
        let duration: Double
        let averageWPM: Double
        let accuracy: Double
    }

    /// Newest first.
    private(set) var entries: [Entry] = []
    private let folder: URL

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        folder = support.appendingPathComponent("Rehearsals", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL),
           let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = saved
        }
    }

    private var indexURL: URL { folder.appendingPathComponent("index.json") }
    private func url(for id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString).json") }

    /// Where a rehearsal's recording is written.
    func audioURL(for id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString).m4a") }

    /// The recording, if one was made.
    func recording(for id: UUID) -> URL? {
        let url = audioURL(for: id)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    @discardableResult
    func save(_ log: RehearsalLog) -> Entry {
        let report = RehearsalReport(log)
        let entry = Entry(
            id: log.id, title: log.title, startedAt: log.startedAt, duration: log.duration,
            averageWPM: report.averageWPM, accuracy: report.accuracy
        )
        do {
            try JSONEncoder().encode(log).write(to: url(for: log.id), options: .atomic)
            entries.insert(entry, at: 0)
            try writeIndex()
            rehearsalLogger.notice("Saved rehearsal \(log.id, privacy: .public)")
        } catch {
            rehearsalLogger.error("Saving rehearsal failed: \(error.localizedDescription, privacy: .public)")
        }
        return entry
    }

    func log(for id: UUID) -> RehearsalLog? {
        guard let data = try? Data(contentsOf: url(for: id)) else { return nil }
        return try? JSONDecoder().decode(RehearsalLog.self, from: data)
    }

    func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: url(for: id))
        try? FileManager.default.removeItem(at: audioURL(for: id))
        entries.removeAll { $0.id == id }
        try? writeIndex()
    }

    private func writeIndex() throws {
        try JSONEncoder().encode(entries).write(to: indexURL, options: .atomic)
    }
}

/// Pace, pauses and script deviations computed from a rehearsal.
struct RehearsalReport {
    enum Status { case read, unclear, skipped, notReached, cue }

    struct Word: Identifiable {
        let id: Int
        let text: String
        var status: Status
        /// What the recognizer heard instead, for unclear words.
        var heard: String?
        /// When it was spoken (seconds since start).
        var time: Double?
        var end: Double?
        var startsParagraph = false
    }

    enum Marker {
        case pause(seconds: Double)
        case adlib(String)
        case cue(honored: Bool, seconds: Double?)
    }

    struct Page {
        var words: [Word]
        /// Markers shown after a word (index -1 = before the first word).
        var markers: [Int: [Marker]]
    }

    struct PacePoint: Identifiable {
        var id: Double { time }
        let time: Double
        let wpm: Double
    }

    struct SlideTiming: Identifiable {
        /// 1-based slide number.
        let id: Int
        /// Time spent on the slide; nil when none of it was read.
        let seconds: Double?
        /// The slide's first words.
        let preview: String
    }

    struct Pause: Identifiable {
        var id: Double { time }
        let time: Double
        let seconds: Double
        /// The last few script words before the pause.
        let context: String
    }

    var id: UUID
    var title: String
    var startedAt: Date
    var duration: Double
    var pages: [Page] = []
    var pace: [PacePoint] = []
    var pauses: [Pause] = []
    var slides: [SlideTiming] = []
    var averageWPM: Double = 0
    var read = 0, unclear = 0, skipped = 0, adlibs = 0
    /// Script words with the time they were spoken, for the chart readout.
    var timeline: [(time: Double, text: String)] = []

    /// Share of the reached script that wasn't skipped. Unclear words count
    /// as on script: they're usually the recognizer's miss, not the reader's.
    var accuracy: Double {
        let total = read + unclear + skipped
        return total == 0 ? 0 : Double(read + unclear) / Double(total)
    }

    /// Silence at least this long counts as a pause.
    static let pauseThreshold = 0.8
    /// A [pause] cue counts as honored with this much silence.
    static let cueThreshold = 0.5

    init(_ log: RehearsalLog) {
        id = log.id
        title = log.title
        startedAt = log.startedAt
        duration = log.duration
        var spokenTimes: [Double] = []
        for page in log.pages {
            let review = Self.review(page, listeningStarts: log.listeningStarts, voice: log.voiceActivity)
            pages.append(review.page)
            pauses += review.pauses
            for word in review.page.words {
                switch word.status {
                case .read: read += 1
                case .unclear: unclear += 1
                case .skipped: skipped += 1
                default: break
                }
                if let time = word.time, word.status == .read || word.status == .unclear {
                    spokenTimes.append(time)
                    timeline.append((time, word.text))
                }
            }
            adlibs += review.page.markers.values.joined().filter {
                if case .adlib = $0 { return true } else { return false }
            }.count
        }
        spokenTimes.sort()
        timeline.sort { $0.time < $1.time }
        slides = Self.slideTimings(pages, texts: log.pages.map(\.text))
        pace = Self.paceSeries(spokenTimes)
        if let first = spokenTimes.first, let last = spokenTimes.last, last - first >= 10 {
            averageWPM = Double(spokenTimes.count) / ((last - first) / 60)
        }
    }

    /// Time on each slide: from its first spoken word to the next slide's.
    /// Slides turn at [page turn]-style cues, or at each page without them.
    private static func slideTimings(_ pages: [Page], texts: [String]) -> [SlideTiming] {
        let usesCues = texts.contains { !SlideSync.cueOffsets(inPage: $0).isEmpty }
        var slides: [(start: Double?, end: Double?, preview: [String])] = []
        for (pageIndex, page) in pages.enumerated() {
            if !usesCues || slides.isEmpty { slides.append((nil, nil, [])) }
            var w = 0
            while w < page.words.count {
                let word = page.words[w]
                if word.status == .cue {
                    var end = w
                    while end + 1 < page.words.count, page.words[end + 1].status == .cue { end += 1 }
                    let cue = page.words[w...end].map(\.text).joined(separator: " ")
                    if usesCues, SlideSync.isSlideCue(cue), !(pageIndex == 0 && slides.count == 1 && slides[0].preview.isEmpty) {
                        slides.append((nil, nil, []))
                    }
                    w = end + 1
                    continue
                }
                let last = slides.count - 1
                if slides[last].preview.count < 6 { slides[last].preview.append(word.text) }
                if let time = word.time, word.status == .read || word.status == .unclear {
                    slides[last].start = min(slides[last].start ?? time, time)
                    slides[last].end = max(slides[last].end ?? time, word.end ?? time)
                }
                w += 1
            }
        }
        return slides.enumerated().map { i, slide in
            var seconds: Double?
            if let start = slide.start {
                let next = slides[(i + 1)...].first { $0.start != nil }?.start
                seconds = (next ?? slide.end ?? start) - start
            }
            return SlideTiming(id: i + 1, seconds: seconds, preview: slide.preview.joined(separator: " "))
        }
    }

    /// Words per minute over a trailing 20 s window, sampled every second.
    private static func paceSeries(_ times: [Double]) -> [PacePoint] {
        guard let first = times.first, let last = times.last, last > first else { return [] }
        var points: [PacePoint] = []
        var lo = 0, hi = 0
        var t = first + 5
        while t <= last + 0.5 {
            while hi < times.count, times[hi] <= t { hi += 1 }
            while lo < hi, times[lo] <= t - 20 { lo += 1 }
            let window = min(20, t - first)
            points.append(PacePoint(time: t, wpm: Double(hi - lo) / window * 60))
            t += 1
        }
        return points
    }

    private static func review(
        _ page: RehearsalLog.Page, listeningStarts: [Double], voice: [Double]
    ) -> (page: Page, pauses: [Pause]) {
        let scriptWords = splitTextIntoWords(page.text)
        let breaks = paragraphBreakWordIndices(in: page.text)
        let cueFlags = SpeechTextAlignment.annotationFlags(for: scriptWords)
        var words = scriptWords.enumerated().map { i, text in
            Word(id: i, text: text, status: cueFlags[i] ? .cue : .notReached, startsParagraph: breaks.contains(i))
        }
        var markers: [Int: [Marker]] = [:]
        guard !scriptWords.isEmpty else { return (Page(words: words, markers: markers), []) }

        // Script phones → script word.
        let script = scriptWords.joined(separator: " ")
        var wordOfChar: [Int] = []
        for (i, word) in scriptWords.enumerated() {
            wordOfChar += Array(repeating: i, count: word.count + 1)
        }
        let source = Phonetics.transcribe(script)
        let sourceWord = source.ends.map { wordOfChar[$0 - 1] }

        // The merged transcript and its phones → transcript word.
        let heard = TranscriptMerger.select(page.words)
        let transcript = heard.map(\.text).joined(separator: " ")
        var heardOfChar: [Int] = []
        for (i, word) in heard.enumerated() {
            heardOfChar += Array(repeating: i, count: word.text.count + 1)
        }
        let spoken = Phonetics.transcribe(transcript, skipAnnotations: false)
        let spokenWord = spoken.ends.map { heardOfChar[$0 - 1] }
        let wordStarts = sourceWord.indices.map { $0 == 0 || sourceWord[$0] != sourceWord[$0 - 1] }
        let (sourceToSpoken, spokenToSource) = PhoneticAlignment.global(
            spoken: spoken.phones, source: source.phones, wordStarts: wordStarts
        )

        // Grade every script word by how well its sounds were matched.
        var phonesOfWord = [[Int]](repeating: [], count: scriptWords.count)
        for (p, w) in sourceWord.enumerated() { phonesOfWord[w].append(p) }
        for w in words.indices.reversed() where words[w].status != .cue {
            let phones = phonesOfWord[w]
            guard !phones.isEmpty else {
                // No sounds of its own (punctuation, or a vowel merged into
                // its neighbour): share the next word's fate if it was skipped.
                let next = words[(w + 1)...].first { $0.status != .cue }
                words[w].status = next?.status == .skipped ? .skipped : .read
                continue
            }
            var earned: Float = 0, possible: Float = 0
            var heardWords: [Int] = []
            for p in phones {
                let target = source.phones[p]
                possible += Phone.isVowel(target) ? 1 : 2
                let s = sourceToSpoken[p]
                guard s >= 0 else { continue }
                earned += max(0, PhoneticAlignment.substitution(spoken.phones[s], target))
                if heardWords.last != spokenWord[s] { heardWords.append(spokenWord[s]) }
            }
            if heardWords.isEmpty {
                words[w].status = .skipped
                continue
            }
            words[w].time = heard[heardWords[0]].start
            words[w].end = heard[heardWords[heardWords.count - 1]].end
            if earned >= possible * 0.5 {
                words[w].status = .read
            } else {
                words[w].status = .unclear
                words[w].heard = heardWords.map { heard[$0].text }.joined(separator: " ")
            }
        }
        // Before the first and after the last read word is "not reached".
        if let first = words.firstIndex(where: { $0.status == .read }),
           let last = words.lastIndex(where: { $0.status == .read }) {
            for w in words.indices where (w < first || w > last) && words[w].status != .cue {
                words[w].status = .notReached
                words[w].heard = nil
            }
        } else {
            for w in words.indices where words[w].status != .cue { words[w].status = .notReached }
        }

        var phonesOfHeard = [[Int]](repeating: [], count: heard.count)
        for (p, h) in spokenWord.enumerated() { phonesOfHeard[h].append(p) }
        let unmatchedHeard = heard.indices.map { h in
            let phones = phonesOfHeard[h]
            return !phones.isEmpty && phones.filter { spokenToSource[$0] < 0 }.count * 2 >= phones.count
        }

        // Unmatched script words were spoken but not recognized if the
        // recognizer produced unmatched words there, or a voice filled the
        // time they take; only silence there means skipped.
        let timed = words.filter { $0.time != nil && $0.status == .read }
        let readPhones = timed.reduce(0) { $0 + phonesOfWord[$1.id].count }
        if let first = timed.first?.time, let last = timed.last?.end, readPhones > 0 {
            let secondsPerPhone = (last - first) / Double(readPhones)
            func voiceSeconds(_ a: Double, _ b: Double) -> Double {
                guard !voice.isEmpty else { return b - a }
                return Double(voice.filter { $0 >= a && $0 < b }.count) / 20
            }
            var w = 0
            while w < words.count {
                guard words[w].status == .skipped else { w += 1; continue }
                var end = w
                while end + 1 < words.count, words[end + 1].status == .skipped || words[end + 1].status == .cue { end += 1 }
                // Recognizers stretch a neighbouring word over audio they
                // missed, so measure from the start of the word before.
                if let before = (0..<w).last(where: { words[$0].time != nil }),
                   let a = words[before].time,
                   let next = (end + 1..<words.count).first(where: { words[$0].time != nil }).flatMap({ words[$0].time }) {
                    let b = max(next, words[before].end ?? next)
                    let phones = (before...end).reduce(0) { $0 + phonesOfWord[$1].count }
                    let garbled = heard.indices.contains { unmatchedHeard[$0] && heard[$0].start >= a && heard[$0].start <= b }
                    if garbled || voiceSeconds(a, b) >= Double(phones) * secondsPerPhone * 0.6 {
                        for k in w...end where words[k].status == .skipped { words[k].status = .unclear }
                    }
                }
                w = end + 1
            }
        }

        // Script word just before each spoken phone (for placing markers).
        var wordBeforePhone = [Int](repeating: -1, count: spoken.phones.count)
        var lastWord = -1
        for p in spoken.phones.indices {
            if spokenToSource[p] >= 0 { lastWord = sourceWord[spokenToSource[p]] }
            wordBeforePhone[p] = lastWord
        }
        func anchor(afterHeard h: Int) -> Int {
            phonesOfHeard[h].last.map { wordBeforePhone[$0] } ?? (h > 0 ? anchor(afterHeard: h - 1) : -1)
        }

        // Ad-libs: runs of transcript words that are mostly unmatched sound.
        var run: [Int] = []
        func flushRun() {
            defer { run = [] }
            let phoneCount = run.reduce(0) { $0 + phonesOfHeard[$1].count }
            guard phoneCount >= 5, let first = run.first else { return }
            let at = first > 0 ? anchor(afterHeard: first - 1) : -1
            markers[at, default: []].append(.adlib(run.map { heard[$0].text }.joined(separator: " ")))
        }
        for h in heard.indices {
            let phones = phonesOfHeard[h]
            let inserted = phones.filter { spokenToSource[$0] < 0 }.count
            if !phones.isEmpty, Double(inserted) >= Double(phones.count) * 0.7 {
                run.append(h)
            } else {
                flushRun()
            }
        }
        flushRun()

        // Pauses: silence between consecutive words within one listening run.
        var pauses: [Pause] = []
        var gaps: [(after: Int, seconds: Double)] = []
        for h in heard.indices.dropFirst() {
            let before = heard[h - 1], after = heard[h]
            let gap = after.start - before.end
            guard gap >= cueThreshold,
                  !listeningStarts.contains(where: { $0 > before.end && $0 <= after.start }) else { continue }
            let at = anchor(afterHeard: h - 1)
            gaps.append((at, gap))
            guard gap >= pauseThreshold else { continue }
            markers[at, default: []].append(.pause(seconds: gap))
            let context = at < 0 ? "" : (0...at).reversed().filter { !cueFlags[$0] }
                .prefix(3).reversed().map { scriptWords[$0] }.joined(separator: " ")
            pauses.append(Pause(time: before.end, seconds: gap, context: context))
        }

        // [pause] cues: was there silence right there?
        var w = 0
        while w < words.count {
            guard cueFlags[w] else { w += 1; continue }
            var end = w
            while end + 1 < words.count, cueFlags[end + 1] { end += 1 }
            let cue = scriptWords[w...end].joined(separator: " ").lowercased()
            let before = (0..<w).last { !cueFlags[$0] } ?? -1
            if cue.contains("pause") || cue.contains("쉼") || cue.contains("쉬"),
               before >= 0, words[before].status != .notReached {
                let silence = gaps.filter { abs($0.after - before) <= 1 }.map(\.seconds).max()
                markers[end, default: []].append(.cue(honored: silence != nil, seconds: silence))
            }
            w = end + 1
        }
        return (Page(words: words, markers: markers), pauses)
    }
}

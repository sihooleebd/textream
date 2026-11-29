import Foundation

// MARK: - Cross-script phonetic alphabet
//
// Korean and English text both map into one small "phone" alphabet so that
// a Korean recognizer writing "프로틴 신서시스" lines up with a script that says
// "Protein synthesis", and an English recognizer writing "protein" lines up
// with it too. Consonants collapse into articulation classes, vowels into five
// loose classes (vowel mismatches are cheap), digits stay exact, and any other
// script falls back to exact per-character symbols.

enum Phone {
    static let p: Int32 = 1, t: Int32 = 2, k: Int32 = 3, s: Int32 = 4, j: Int32 = 5
    static let r: Int32 = 6, m: Int32 = 7, n: Int32 = 8, h: Int32 = 9
    static let a: Int32 = 20, e: Int32 = 21, i: Int32 = 22, o: Int32 = 23, u: Int32 = 24

    @inline(__always) static func isVowel(_ x: Int32) -> Bool { x >= 20 && x <= 24 }
    @inline(__always) static func isConsonant(_ x: Int32) -> Bool { x >= 1 && x <= 9 }
}

struct PhoneticText {
    var phones: [Int32] = []
    /// Character offset (into the transcribed string) just past the
    /// character that produced `phones[i]`.
    var ends: [Int] = []
    /// Set when a space or punctuation separates the next phone from the
    /// previous one.
    fileprivate var atBoundary = false
}

enum Phonetics {
    // Hangul jamo → phones. Initial ㅇ and medial ㅡ are silent: ㅡ is the
    // vowel Korean inserts into English consonant clusters (프-로-틴).
    private static let initials: [Int32] = [
        Phone.k, Phone.k, Phone.n, Phone.t, Phone.t, Phone.r, Phone.m, Phone.p, Phone.p,
        Phone.s, Phone.s, 0, Phone.j, Phone.j, Phone.j, Phone.k, Phone.t, Phone.p, Phone.h,
    ]
    private static let medials: [Int32] = [
        Phone.a, Phone.e, Phone.a, Phone.e, Phone.o, Phone.e, Phone.o, Phone.e, Phone.o,
        Phone.a, Phone.e, Phone.e, Phone.o, Phone.u, Phone.o, Phone.e, Phone.i, Phone.u,
        0, Phone.i, Phone.i,
    ]
    private static let finals: [Int32] = [
        0, Phone.k, Phone.k, Phone.k, Phone.n, Phone.n, Phone.n, Phone.t, Phone.r, Phone.k,
        Phone.m, Phone.r, Phone.r, Phone.r, Phone.p, Phone.r, Phone.m, Phone.p, Phone.p,
        Phone.t, Phone.t, Phone.n, Phone.t, Phone.t, Phone.k, Phone.t, Phone.p, Phone.t,
    ]
    /// How a Korean speaker says each Latin letter when spelling an acronym.
    private static let letterNames: [Character: String] = [
        "a": "에이", "b": "비", "c": "씨", "d": "디", "e": "이", "f": "에프", "g": "지",
        "h": "에이치", "i": "아이", "j": "제이", "k": "케이", "l": "엘", "m": "엠",
        "n": "엔", "o": "오", "p": "피", "q": "큐", "r": "알", "s": "에스", "t": "티",
        "u": "유", "v": "브이", "w": "더블유", "x": "엑스", "y": "와이", "z": "제트",
    ]

    private enum Kind { case hangul, latin, digit, other, separator }

    private static func kind(of c: Character) -> Kind {
        guard let scalar = c.unicodeScalars.first else { return .separator }
        let v = scalar.value
        if v >= 0xAC00 && v <= 0xD7A3 { return .hangul }
        if c.isASCII {
            if c.isLetter { return .latin }
            if c.isNumber { return .digit }
            return .separator
        }
        if c.isNumber { return .digit }
        if c.isLetter {
            // Accented Latin (é, ü …) folds to ASCII below.
            return scalar.properties.isAlphabetic && v < 0x0250 ? .latin : .other
        }
        return .separator
    }

    /// Converts `text` into phones. Bracketed cues like `[pause]` produce no
    /// phones when `skipAnnotations` is true.
    static func transcribe(_ text: String, skipAnnotations: Bool = true) -> PhoneticText {
        let chars = Array(text)
        var out = PhoneticText()
        out.phones.reserveCapacity(chars.count * 2)
        out.ends.reserveCapacity(chars.count * 2)

        var i = 0
        while i < chars.count {
            let c = chars[i]
            if skipAnnotations, c == "[", let close = chars[i...].firstIndex(of: "]") {
                out.atBoundary = true
                i = close + 1
                continue
            }
            let k = kind(of: c)
            if k == .separator { out.atBoundary = true; i += 1; continue }
            var runEnd = i + 1
            while runEnd < chars.count, kind(of: chars[runEnd]) == k { runEnd += 1 }
            switch k {
            case .hangul:
                for x in i..<runEnd { emitHangul(chars[x], end: x + 1, into: &out) }
            case .latin:
                emitLatin(Array(chars[i..<runEnd]), startOffset: i, into: &out)
            case .digit:
                for x in i..<runEnd {
                    let d = Int32(chars[x].wholeNumberValue ?? 0)
                    append(30 + d, end: x + 1, into: &out)
                }
            case .other:
                for x in i..<runEnd {
                    let scalar = String(chars[x]).lowercased().unicodeScalars.first!.value
                    append(1000 + Int32(truncatingIfNeeded: scalar), end: x + 1, into: &out)
                }
            case .separator:
                break
            }
            i = runEnd
        }
        return out
    }

    /// Appends a phone, collapsing runs: doubled consonants ("ss", 헬+릭) and
    /// vowel clusters ("ei", 아이) become one phone so spelling and spacing
    /// differences between scripts don't cost alignment score. A run that
    /// spans two words keeps the first word's end, so matching it never
    /// reports progress into the next word.
    @inline(__always)
    private static func append(_ p: Int32, end: Int, into out: inout PhoneticText) {
        guard p != 0 else { return }
        defer { out.atBoundary = false }
        if let last = out.phones.last,
           (last == p && p < 30) || (Phone.isVowel(last) && Phone.isVowel(p)) {
            if !out.atBoundary { out.ends[out.ends.count - 1] = end }
            return
        }
        out.phones.append(p)
        out.ends.append(end)
    }

    private static func emitHangul(_ c: Character, end: Int, into out: inout PhoneticText) {
        let s = Int(c.unicodeScalars.first!.value) - 0xAC00
        append(initials[s / 588], end: end, into: &out)
        append(medials[(s % 588) / 28], end: end, into: &out)
        append(finals[s % 28], end: end, into: &out)
    }

    private static func emitLatin(_ original: [Character], startOffset: Int, into out: inout PhoneticText) {
        let upperCount = original.filter(\.isUppercase).count
        let folded: [Character] = original.map {
            let f = String($0).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            return f.first ?? $0
        }
        // Acronyms (mRNA, PTC, 23S) and lone letters (A가, domain V) are spoken
        // letter by letter.
        if folded.count == 1 || (upperCount >= 2 && (upperCount == folded.count || folded.count <= 5)) {
            for (x, ch) in folded.enumerated() {
                let end = startOffset + x + 1
                for syllable in letterNames[ch] ?? "" { emitHangul(syllable, end: end, into: &out) }
            }
            return
        }

        let w = folded
        let n = w.count
        func at(_ x: Int) -> Character { x >= 0 && x < n ? w[x] : " " }
        func isV(_ ch: Character) -> Bool { "aeiouy".contains(ch) }
        var x = 0
        while x < n {
            let c = w[x], next = at(x + 1)
            let end = startOffset + x + 1
            func emit(_ phones: Int32..., consumed: Int) {
                let e = startOffset + x + consumed
                for p in phones { append(p, end: e, into: &out) }
                x += consumed
            }
            // Multi-letter graphemes first.
            if (c == "t" || c == "s"), next == "i", at(x + 2) == "o", at(x + 3) == "n" {
                emit(Phone.s, Phone.o, Phone.n, consumed: 4); continue
            }
            if c == "p", next == "h" { emit(Phone.p, consumed: 2); continue }
            if c == "s", next == "h" { emit(Phone.s, consumed: 2); continue }
            if c == "t", next == "h" { emit(Phone.s, consumed: 2); continue }
            if c == "c", next == "h" {
                emit("rl".contains(at(x + 2)) ? Phone.k : Phone.j, consumed: 2); continue
            }
            if c == "c", next == "k" { emit(Phone.k, consumed: 2); continue }
            if c == "q", next == "u" { emit(Phone.k, Phone.u, consumed: 2); continue }
            if c == "g", next == "h" { emit(consumed: 2); continue }
            if c == "w", next == "h" { emit(Phone.u, consumed: 2); continue }
            if c == "n", next == "g", x + 2 == n { emit(Phone.n, consumed: 2); continue }
            if x == 0, c == "k", next == "n" { emit(Phone.n, consumed: 2); continue }
            if x == 0, c == "w", next == "r" { emit(Phone.r, consumed: 2); continue }
            if x == 0, c == "p", next == "s" { emit(Phone.s, consumed: 2); continue }

            switch c {
            case "a": emit(Phone.a, consumed: 1)
            case "e":
                // Silent final e (ribosome → 리보솜).
                if x == n - 1, n > 3, !isV(at(x - 1)) { x += 1 } else { emit(Phone.e, consumed: 1) }
            case "i": emit(Phone.i, consumed: 1)
            case "o": emit(Phone.o, consumed: 1)
            case "u": emit(Phone.u, consumed: 1)
            case "y":
                if x == 0, isV(next) { x += 1 } else { emit(Phone.i, consumed: 1) }
            case "w": emit(Phone.u, consumed: 1)
            case "b", "p", "f", "v": emit(Phone.p, consumed: 1)
            case "d", "t": emit(Phone.t, consumed: 1)
            case "k", "q": emit(Phone.k, consumed: 1)
            case "c": emit("eiy".contains(next) ? Phone.s : Phone.k, consumed: 1)
            case "g": emit("eiy".contains(next) ? Phone.j : Phone.k, consumed: 1)
            case "s", "z": emit(Phone.s, consumed: 1)
            case "x": emit(Phone.k, Phone.s, consumed: 1)
            case "j": emit(Phone.j, consumed: 1)
            case "l": emit(Phone.r, consumed: 1)
            case "r":
                // Non-rhotic Konglish: computer → 컴퓨터, large → 라지.
                if isV(at(x - 1)), !isV(next) { x += 1 } else { emit(Phone.r, consumed: 1) }
            case "m": emit(Phone.m, consumed: 1)
            case "n": emit(Phone.n, consumed: 1)
            case "h": emit(Phone.h, consumed: 1)
            default:
                _ = end
                x += 1
            }
        }
    }
}

// MARK: - Alignment

enum PhoneticAlignment {
    @inline(__always)
    static func substitution(_ a: Int32, _ b: Int32) -> Float {
        if a == b { return Phone.isVowel(a) ? 1 : 2 }
        // Vowels drift across scripts (protein → 프로틴), so a mismatch is
        // cheap — but still negative, or random speech would accumulate score.
        if Phone.isVowel(a) && Phone.isVowel(b) { return -0.3 }
        if Phone.isConsonant(a) && Phone.isConsonant(b) {
            // Sibilant/affricate/stop confusions are common across scripts
            // (트렌즐레이션 vs translation, th → ㅅ/ㄷ).
            let lo = min(a, b), hi = max(a, b)
            if (lo == Phone.s && hi == Phone.j) || (lo == Phone.t && hi == Phone.s)
                || (lo == Phone.t && hi == Phone.j) { return 0 }
        }
        return -1
    }

    @inline(__always)
    static func gap(_ a: Int32) -> Float {
        if Phone.isVowel(a) { return 0.4 }
        if a == Phone.h { return 0.5 }
        return 1
    }

    struct Row {
        /// Best score of an alignment whose last spoken phone lands at or
        /// before `source[lo + j - 1]` (index 0 = nothing consumed).
        var scores: [Float]
        /// Window column where that alignment begins.
        var starts: [Int]
        /// The alignment's score just before it first consumed column
        /// `unreadColumn` — so `scores[j] - bases[j]` is what the unread
        /// part of the script earned.
        var bases: [Float]
    }

    /// Smith–Waterman style local alignment that must end on the last spoken
    /// phone, over the window `source[lo..<hi]`.
    static func finalRow(
        spoken: ArraySlice<Int32>, source: [Int32], lo: Int, hi: Int, unreadColumn: Int
    ) -> Row {
        let width = hi - lo
        var prev = [Float](repeating: 0, count: width + 1)
        var cur = prev
        var prevBase = prev
        var curBase = prev
        var prevStart = Array(0...max(0, width))
        var curStart = prevStart
        guard width > 0 else { return Row(scores: prev, starts: prevStart, bases: prevBase) }
        source.withUnsafeBufferPointer { src in
            for sp in spoken {
                let gapSpoken = gap(sp)
                cur[0] = max(0, prev[0] - gapSpoken)
                curStart[0] = 0
                curBase[0] = cur[0]
                for j in 1...width {
                    let s = src[lo + j - 1]
                    let diag = prev[j - 1] + substitution(sp, s)
                    let up = prev[j] - gapSpoken
                    let left = cur[j - 1] - gap(s)
                    var best: Float = 0
                    var start = j
                    var base: Float = 0
                    if diag > best {
                        best = diag
                        start = prev[j - 1] > 0 ? prevStart[j - 1] : j - 1
                        base = j - 1 < unreadColumn ? prev[j - 1] : prevBase[j - 1]
                    }
                    if up > best { best = up; start = prevStart[j]; base = prevBase[j] }
                    if left > best {
                        best = left
                        start = curStart[j - 1]
                        base = j - 1 < unreadColumn ? cur[j - 1] : curBase[j - 1]
                    }
                    cur[j] = best
                    curStart[j] = start
                    curBase[j] = j < unreadColumn ? best : base
                }
                swap(&prev, &cur)
                swap(&prevStart, &curStart)
                swap(&prevBase, &curBase)
            }
        }
        return Row(scores: prev, starts: prevStart, bases: prevBase)
    }
}

extension PhoneticAlignment {
    /// Whole-transcript alignment for rehearsal review: every spoken phone is
    /// either matched to a script phone or inserted (ad-lib); script before
    /// the first and after the last matched phone is free (not reached).
    /// Returns the spoken phone index for each script phone (-1 = not
    /// spoken) and the script phone index for each spoken phone (-1 =
    /// inserted). Empty mappings if the problem is too large.
    /// `wordStarts[j]` marks script phones that begin a word; skips that
    /// start or end mid-word cost a little more, so a skipped sentence
    /// doesn't borrow a shared ending like "-니다" from its neighbour.
    static func global(
        spoken: [Int32], source: [Int32], wordStarts: [Bool]? = nil
    ) -> (sourceToSpoken: [Int], spokenToSource: [Int]) {
        let n = spoken.count, m = source.count
        var sourceToSpoken = [Int](repeating: -1, count: m)
        var spokenToSource = [Int](repeating: -1, count: n)
        // ponytail: O(n·m) traceback bytes; 150 MB ≈ a 25-minute page. Split
        // long pages by tracker anchors if that ever matters.
        guard n > 0, m > 0, n * m <= 150_000_000 else { return (sourceToSpoken, spokenToSource) }

        // Gotoh affine gaps: opening a gap costs extra, so skipping one whole
        // sentence beats two fragmentary skips when phrases repeat
        // ("두 번째 문장" / "세 번째 문장"). States: 0 matched, 1 spoken
        // phone inserted, 2 script phone skipped.
        let open: Float = 2
        let width = m + 1
        // Per cell: bits 0–1 = predecessor of the matched state, 2–3 = of
        // the inserted state, 4–5 = of the skipped state.
        var trace = [UInt8](repeating: 0, count: (n + 1) * width)
        let none = -Float.greatestFiniteMagnitude / 4
        var pm = [Float](repeating: 0, count: width)        // free leading script
        var px = [Float](repeating: none, count: width)
        var py = [Float](repeating: none, count: width)
        var cm = pm, cx = px, cy = py
        func best(_ a: Float, _ b: Float, _ c: Float) -> (Float, UInt8) {
            a >= b && a >= c ? (a, 0) : (b >= c ? (b, 1) : (c, 2))
        }
        for i in 1...n {
            let sp = spoken[i - 1]
            let gapSpoken = gap(sp)
            cm[0] = none
            cy[0] = none
            cx[0] = (i == 1 ? -open : px[0]) - gapSpoken
            trace[i * width] = i == 1 ? 0 : 1 << 2
            for j in 1...m {
                let src = source[j - 1]
                let gapSource = gap(src)
                // Unlike live tracking, review must not slide speech onto
                // unrelated script: a mismatch costs a bit more than
                // skipping one sound and inserting the other.
                var match = substitution(sp, src)
                if match < 0 { match = min(match, -(gapSpoken + gapSource) - 0.1) }
                let midWord: Float = wordStarts.map { $0[j - 1] ? 0 : 0.3 } ?? 0
                let (m0, mFrom) = best(pm[j - 1], px[j - 1], py[j - 1] - midWord)
                cm[j] = m0 + match
                let (x0, xFrom) = best(pm[j] - open, px[j], py[j] - open)
                cx[j] = x0 - gapSpoken
                let (y0, yFrom) = best(cm[j - 1] - open - midWord, cx[j - 1] - open - midWord, cy[j - 1])
                cy[j] = y0 - gapSource
                trace[i * width + j] = mFrom | (xFrom << 2) | (yFrom << 4)
            }
            swap(&pm, &cm); swap(&px, &cx); swap(&py, &cy)
        }

        var j = 0
        var state: UInt8 = 0
        var bestScore = none
        for col in 0...m {
            let (score, s) = best(pm[col], px[col], py[col])
            if score > bestScore { bestScore = score; j = col; state = s }
        }
        var i = n
        while i > 0 {
            let cell = trace[i * width + j]
            switch state {
            case 0:
                sourceToSpoken[j - 1] = i - 1
                spokenToSource[i - 1] = j - 1
                state = cell & 3
                i -= 1; j -= 1
            case 1:
                state = (cell >> 2) & 3
                i -= 1
            default:
                state = (cell >> 4) & 3
                j -= 1
            }
        }
        return (sourceToSpoken, spokenToSource)
    }
}

// MARK: - Tracker

/// Follows a reader through a script from live (possibly multilingual)
/// transcripts. Each recognizer stream calls `advance(transcript:)` with its
/// latest text; the tracker only ever moves forward on its own.
struct PhoneticTracker {
    private(set) var source = PhoneticText()
    /// Index of the first source phone not yet read.
    private(set) var nextPhone = 0

    /// Spoken phones considered per update (≈ 6–8 s of Korean speech).
    var tailLength = 90
    /// How far behind the read position the alignment may anchor.
    var lookBehind = 80
    /// How far ahead a single update may move the highlight.
    var lookAhead = 700
    /// A match that connects back to the read position is normal reading;
    /// one that starts further ahead is a jump (skipped text, dropped
    /// recognition) and needs `jumpScore` plus a per-phone distance penalty.
    var minimumScore: Float = 7
    var jumpScore: Float = 30
    /// How much better than every other reading a jump must score.
    var jumpMargin: Float = 10
    var jumpPenaltyPerPhone: Float = 0.1
    /// Phones a reader may skip and still count as continuing.
    var continuitySlack = 4
    /// Right after a page start or a tap the first words are often lost
    /// (or the reader starts a little later); allow picking up within
    /// the first line.
    var startSlack = 30
    private var freshStart = true
    /// Score the newly read stretch must earn per phone. Real reading earns
    /// ~1–1.5; an ad-lib smeared across unread text (helped by shared
    /// endings like -습니다) earns far less.
    var minimumGainPerPhone: Float = 0.4
    /// …and at least this much in total (≈ two clearly matched syllables),
    /// so a single chance match can't creep the highlight forward.
    var minimumGain: Float = 4

    init() {}

    init(text: String) {
        source = Phonetics.transcribe(text)
    }

    var phoneCount: Int { source.phones.count }
    /// Script sounds not read yet.
    var remainingPhones: Int { source.phones.count - nextPhone }

    /// Moves the read position to `charOffset` (taps, page changes).
    mutating func jump(toCharOffset charOffset: Int) {
        nextPhone = firstPhone(endingAfter: charOffset)
        freshStart = true
    }

    /// Index of the first phone whose character lies at or after `offset`.
    func firstPhone(endingAfter offset: Int) -> Int {
        var lo = 0, hi = source.ends.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if source.ends[mid] <= offset { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// Aligns the tail of `transcript` against the script near the current
    /// position. Returns the new character offset when the reader advanced.
    mutating func advance(transcript: String) -> Int? {
        let spokenText = transcript.suffix(tailLength * 2)
        let spoken = Phonetics.transcribe(String(spokenText), skipAnnotations: false).phones
        guard spoken.count >= 3, !source.phones.isEmpty else { return nil }
        let tail = spoken.suffix(tailLength)

        let lo = max(0, nextPhone - lookBehind)
        let hi = min(source.phones.count, nextPhone + lookAhead)
        guard hi > lo else { return nil }
        let alignment = PhoneticAlignment.finalRow(
            spoken: tail, source: source.phones, lo: lo, hi: hi,
            unreadColumn: nextPhone - lo + 1
        )
        let row = alignment.scores

        // Every end, discounted when far ahead of the read position.
        var adjusted = [Float](repeating: -.infinity, count: row.count)
        for j in 1..<row.count {
            adjusted[j] = row[j] - Float(max(0, lo + j - 1 - nextPhone)) * jumpPenaltyPerPhone
        }

        // Moving must explain the speech better than staying put.
        var stay: Float = 0
        for j in 1..<row.count where lo + j - 1 < nextPhone { stay = max(stay, row[j]) }

        // Best acceptable continuation and best acceptable jump.
        var bestContinue = -1, bestJump = -1
        for j in 1..<row.count {
            let endPhone = lo + j - 1
            guard endPhone >= nextPhone, adjusted[j] > stay else { continue }
            let alignStart = lo + alignment.starts[j]
            let gained = row[j] - alignment.bases[j]
            let newPhones = endPhone - max(nextPhone, alignStart) + 1
            guard gained >= minimumGain,
                  gained >= minimumGainPerPhone * Float(newPhones) else { continue }
            if alignStart <= nextPhone + (freshStart ? startSlack : continuitySlack) {
                if row[j] >= minimumScore, bestContinue < 0 || adjusted[j] > adjusted[bestContinue] {
                    bestContinue = j
                }
            } else if row[j] >= jumpScore, bestJump < 0 || adjusted[j] > adjusted[bestJump] {
                bestJump = j
            }
        }
        // A jump must clearly beat every other reading of the transcript,
        // including staying put — context almost always wins otherwise.
        if bestJump > 0 {
            for j in 1..<row.count where abs(j - bestJump) > 20 {
                if adjusted[j] >= adjusted[bestJump] - jumpMargin { bestJump = -1; break }
            }
        }
        let bestJ = bestJump > 0 && (bestContinue < 0 || adjusted[bestJump] > adjusted[bestContinue])
            ? bestJump : bestContinue
        guard bestJ > 0 else { return nil }
        let endPhone = lo + bestJ - 1

        nextPhone = endPhone + 1
        freshStart = false
        return source.ends[endPhone]
    }
}

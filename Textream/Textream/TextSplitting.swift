import Foundation

// MARK: - CJK-aware word splitting

extension Unicode.Scalar {
    var isCJK: Bool {
        let v = value
        return (v >= 0x4E00 && v <= 0x9FFF)    // CJK Unified Ideographs
            || (v >= 0x3400 && v <= 0x4DBF)    // CJK Extension A
            || (v >= 0x20000 && v <= 0x2A6DF)  // CJK Extension B
            || (v >= 0xF900 && v <= 0xFAFF)    // CJK Compatibility Ideographs
            || (v >= 0x3040 && v <= 0x309F)    // Hiragana
            || (v >= 0x30A0 && v <= 0x30FF)    // Katakana
    }
}

/// Splits text into display-ready words. Chinese and Japanese characters
/// are split individually so the flow layout can wrap them; Korean keeps its
/// space-separated words.
func splitTextIntoWords(_ text: String) -> [String] {
    let tokens = text.replacingOccurrences(of: "\n", with: " ")
        .split(omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
        .map { String($0) }

    var result: [String] = []
    for token in tokens {
        guard token.unicodeScalars.contains(where: { $0.isCJK }) else {
            result.append(token)
            continue
        }
        // Token contains CJK characters — split each CJK char individually;
        // consecutive non-CJK chars (e.g. Latin letters, digits) stay grouped.
        var buffer = ""
        for char in token {
            if char.unicodeScalars.first.map({ $0.isCJK }) == true {
                if !buffer.isEmpty {
                    result.append(buffer)
                    buffer = ""
                }
                result.append(String(char))
            } else {
                buffer.append(char)
            }
        }
        if !buffer.isEmpty {
            result.append(buffer)
        }
    }
    return result
}

/// Returns the word indices that begin a new paragraph. Consecutive and
/// whitespace-only lines collapse into a single visual separator.
func paragraphBreakWordIndices(in text: String) -> Set<Int> {
    let normalizedLineEndings = text
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
    let lines = normalizedLineEndings.split(
        separator: "\n",
        omittingEmptySubsequences: false
    )

    var result = Set<Int>()
    var wordCount = 0
    var hasContent = false
    var hasPendingBreak = false

    for (index, line) in lines.enumerated() {
        let lineWords = splitTextIntoWords(String(line))
        if !lineWords.isEmpty {
            if hasContent && hasPendingBreak {
                result.insert(wordCount)
            }
            wordCount += lineWords.count
            hasContent = true
            hasPendingBreak = false
        }

        if index < lines.count - 1, hasContent {
            hasPendingBreak = true
        }
    }

    return result
}

// MARK: - Slides

/// Which slide belongs to a reading position. A script that marks slide
/// changes with cues like `[page turn]` or `[next slide]` turns a slide at
/// each cue (across pages); otherwise every teleprompter page is a slide.
enum SlideSync {
    static func isSlideCue(_ cue: String) -> Bool {
        let cue = cue.lowercased()
        return ["page", "slide", "next", "넘", "슬라이드", "장"].contains { cue.contains($0) }
    }

    /// Where slide cues start in a page's collapsed text.
    static func cueOffsets(inPage text: String) -> [Int] {
        let collapsed = splitTextIntoWords(text).joined(separator: " ")
        let characters = Array(collapsed)
        return SpeechTextAlignment.annotationRanges(in: collapsed)
            .filter { isSlideCue(String(characters[$0])) }
            .map(\.lowerBound)
    }

    /// The 0-based slide for page `pageIndex` read up to `charOffset`.
    static func slideIndex(pages: [String], pageIndex: Int, charOffset: Int) -> Int {
        guard pageIndex < pages.count else { return 0 }
        var cues = pages.map(cueOffsets(inPage:))
        // A cue before any words on the first page doesn't turn anything.
        cues[0].removeAll { $0 == 0 }
        if cues.allSatisfy(\.isEmpty) {
            return pages[..<pageIndex].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        }
        return cues[..<pageIndex].reduce(0) { $0 + $1.count }
            + cues[pageIndex].filter { $0 < charOffset }.count
    }
}

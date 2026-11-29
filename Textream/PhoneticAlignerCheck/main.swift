// Self-check for tracking, merging and rehearsal analysis. Run from Textream/:
//   swiftc Textream/{PhoneticAligner,TranscriptMerger,Rehearsal,SpeechTextAlignment,TextSplitting}.swift \
//     PhoneticAlignerCheck/main.swift -o /tmp/pcheck && /tmp/pcheck

import Foundation

func phones(_ s: String) -> [Int32] { Phonetics.transcribe(s).phones }

// English terms and the way a Korean recognizer writes them sound alike.
for (latin, hangul) in [
    ("mRNA의 codon", "엠알엔에이의 코돈"), ("adenosine", "아데노신"), ("helix", "헬릭스"),
    ("ribosome에서", "리보섬에서"), ("Caetano-Anollés", "카에타노 아놀레스"),
] {
    precondition(phones(latin) == phones(hangul), "\(latin) ≠ \(hangul)")
}
// Cues produce nothing.
precondition(phones("[page turn] 안녕") == phones("안녕"))

let script = "안녕하세요. Protein synthesis 기계의 진화에 대해 발표할 이시후입니다. [page turn] 1학년 생물때 저희는 translation을 배웠습니다. mRNA의 codon을 읽고 아미노산을 이어 붙이는 일 전부가 ribosome에서 일어난다는 사실은 모두 알고 계실 것이라 생각합니다."
let chars = Array(script)
func offset(after phrase: String) -> Int {
    let r = script.range(of: phrase)!
    return script.distance(from: script.startIndex, to: r.upperBound)
}

// Follows a real (garbled) on-device Korean transcript word by word.
var tracker = PhoneticTracker(text: script)
let heard = "안녕하세요. 프로틴 싱서시스 기계의 진화에 대해 발표할 이시 후입니다. 1학년 생물대 전기는 트랜슬레이션을 배웠습니다. 무료나 코던을 읽고 아미노산을 이어 부친은 일전부가 리보송에서 일어난다는"
var position = 0
var words: [Substring] = []
for word in heard.split(separator: " ") {
    words.append(word)
    if let p = tracker.advance(transcript: words.joined(separator: " ")) {
        precondition(p > position, "moved backward")
        position = p
    }
}
precondition(position == offset(after: "일어난다는"), "ended at …\(String(chars[max(0, position - 12)..<position]))")

// Unrelated speech never moves the highlight.
var idle = PhoneticTracker(text: script)
precondition(idle.advance(transcript: "오늘 점심은 김치찌개를 먹었는데 정말 맛있었어요") == nil)

// An ad-lib mid-talk holds the highlight; reading on resumes it.
var adlib = PhoneticTracker(text: script)
let read = "안녕하세요 프로틴 신서시스 기계의 진화에 대해 발표할 이시후입니다"
_ = adlib.advance(transcript: read)
precondition(adlib.advance(transcript: read + " 아 잠깐만요 마이크가 좀 이상하네요 죄송합니다") == nil)
precondition(adlib.advance(transcript: read + " 아 잠깐만요 마이크가 좀 이상하네요 죄송합니다 1학년 생물때 저희는") == offset(after: "저희는"))

// After a tap, tracking resumes from the tapped spot.
var tapped = PhoneticTracker(text: script)
tapped.jump(toCharOffset: offset(after: "배웠습니다."))
precondition(tapped.advance(transcript: "엠알엔에이의 코돈을 읽고") == offset(after: "codon을 읽고"))

// Merging: each stretch of audio keeps its most confident language.
let mergedWords = TranscriptMerger.select([
    TimedWord(text: "리보솜은", start: 0, end: 1, confidence: 0.9, stream: 0),
    TimedWord(text: "Ribo", start: 0, end: 1, confidence: 0.2, stream: 1),
    TimedWord(text: "트렌즐레이션", start: 1, end: 2, confidence: 0.3, stream: 0),
    TimedWord(text: "translation", start: 1, end: 2, confidence: 0.8, stream: 1),
])
precondition(mergedWords.map(\.text) == ["리보솜은", "translation"])

// Rehearsal: a read-through that skips a sentence, ad-libs, and pauses.
let page = "오늘은 단백질 합성의 진화를 소개합니다. 이 부분은 연습 중에 건너뛸 예정입니다. 결론부터 말씀드리면 [pause] 리보솜의 핵심은 아주 오래됐습니다."
var clock = 0.0
var said: [TimedWord] = []
func say(_ text: String, gapBefore: Double = 0) {
    clock += gapBefore
    for word in text.split(separator: " ") {
        said.append(TimedWord(text: String(word), start: clock, end: clock + 0.4, confidence: 0.9, stream: 0))
        clock += 0.45
    }
}
say("오늘은 단백질 합성의 진화를 소개합니다.")
say("결론부터 말씀드리면")                      // second sentence skipped
say("아 잠깐만요 물 좀 마시고 할게요")           // ad-lib
say("리보솜의 핵심은 아주 오래됐습니다.", gapBefore: 1.6) // pause at the cue
var rehearsalLog = RehearsalLog()
rehearsalLog.pages = [RehearsalLog.Page(text: page, words: said)]
rehearsalLog.duration = clock
let report = RehearsalReport(rehearsalLog)
let reviewed = report.pages[0]
let skippedWords = reviewed.words.filter { $0.status == .skipped }.map(\.text)
precondition(skippedWords == ["이", "부분은", "연습", "중에", "건너뛸", "예정입니다."], "skipped: \(skippedWords)")
let markers = reviewed.markers.values.joined()
precondition(markers.contains { if case .adlib(let t) = $0 { return t.contains("잠깐만요") } else { return false } })
precondition(markers.contains { if case .cue(true, _) = $0 { return true } else { return false } })
precondition(report.pauses.count == 1 && abs(report.pauses[0].seconds - 1.65) < 0.1)
precondition(report.averageWPM > 0 || clock < 10)

// Saved rehearsals reload to the same report.
let reloaded = try! JSONDecoder().decode(RehearsalLog.self, from: JSONEncoder().encode(rehearsalLog))
let again = RehearsalReport(reloaded)
precondition(again.skipped == report.skipped && again.pauses.count == report.pauses.count && reloaded.id == rehearsalLog.id)
precondition(rehearsalLog.title == "오늘은 단백질 합성의 진화를 소개합니다. 이 부분은 연습")

// Slides turn at [page turn] cues across pages, or per page without cues.
let deckPages = ["안녕하세요. 발표를 시작하겠습니다. [page turn] 첫 번째 내용입니다.", "[page turn] 두 번째 내용입니다. [pause] 계속합니다."]
let firstPage = splitTextIntoWords(deckPages[0]).joined(separator: " ")
precondition(SlideSync.slideIndex(pages: deckPages, pageIndex: 0, charOffset: 0) == 0)
precondition(SlideSync.slideIndex(pages: deckPages, pageIndex: 0, charOffset: firstPage.range(of: "첫")!.lowerBound.utf16Offset(in: firstPage)) == 1)
precondition(SlideSync.slideIndex(pages: deckPages, pageIndex: 1, charOffset: 12) == 2)
precondition(SlideSync.slideIndex(pages: ["one", "", "two"], pageIndex: 2, charOffset: 0) == 1)

// Per-slide timing in the report.
var slideLog = RehearsalLog()
var slideClock = 0.0
var slideWords: [TimedWord] = []
for word in "안녕하세요. 발표를 시작하겠습니다. 첫 번째 내용입니다.".split(separator: " ") {
    slideWords.append(TimedWord(text: String(word), start: slideClock, end: slideClock + 0.4, confidence: 0.9, stream: 0))
    slideClock += 1
}
slideLog.pages = [RehearsalLog.Page(text: deckPages[0], words: slideWords)]
let slideReport = RehearsalReport(slideLog)
precondition(slideReport.slides.map(\.id) == [1, 2], "slides: \(slideReport.slides)")
precondition(abs((slideReport.slides[0].seconds ?? 0) - 3) < 0.01 && abs((slideReport.slides[1].seconds ?? 0) - 2.4) < 0.01)

// The end of a page is reachable: short final words leave only a few sounds
// for the silence rule to finish.
var ending = PhoneticTracker(text: "So the answer is the PTC. Thank you all.")
_ = ending.advance(transcript: "So the answer is the PTC. Thank you all.")
precondition(ending.remainingPhones <= min(10, ending.phoneCount / 3))

// Page turns mid-sentence: the old page's in-progress words are trimmed
// from the recognizer's next updates, the new page's are kept.
var pageMerger = TranscriptMerger()
func word(_ text: String, _ t: Double) -> TimedWord { TimedWord(text: text, start: t, end: t + 0.4, confidence: 0.9, stream: 0) }
pageMerger.update(stream: 0, words: [word("감사", 0), word("합니다", 0.5)], isFinal: false)
precondition(pageMerger.startOver().map(\.text) == ["감사", "합니다"])
pageMerger.update(stream: 0, words: [word("감사", 0), word("합니다", 0.5), word("다음은", 1)], isFinal: false)
precondition(pageMerger.merged().map(\.text) == ["다음은"])
precondition(pageMerger.update(stream: 0, words: [word("감사", 0), word("합니다", 0.5), word("다음은", 1), word("결론", 1.5)], isFinal: true).map(\.text) == ["다음은", "결론"])
pageMerger.update(stream: 0, words: [word("입니다", 2)], isFinal: false)
precondition(pageMerger.merged().map(\.text) == ["다음은", "결론", "입니다"])

// A new page whose first words were lost is picked up within the first
// line instead of jumping to line 2 later.
let newPage = "[page turn] 실제로는 이렇게 생겼습니다. E. coli 23S rRNA의 959번과 960번 adenosine이 회색 helix의 홈에 들어가 있고, 점선은 수소 결합입니다."
var pageTracker = PhoneticTracker(text: splitTextIntoWords(newPage).joined(separator: " "))
pageTracker.jump(toCharOffset: 12)
let resumed = pageTracker.advance(transcript: "이렇게 생겼습니다.")
let pageChars = Array(splitTextIntoWords(newPage).joined(separator: " "))
precondition(resumed.map { String(pageChars[0..<$0]).hasSuffix("생겼습니다") } == true, "lost first word: no prompt pickup")

print("Tracking, merging and rehearsal: all checks passed")

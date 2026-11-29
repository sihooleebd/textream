@preconcurrency import AVFoundation
import Foundation
import Speech

/// On-device transcription in several languages at once: one SpeechAnalyzer
/// hosting a SpeechTranscriber per language, all fed the same microphone
/// audio. Each language reports into its own stream index (0 = primary).
@available(macOS 26.0, *)
final class MultilingualTranscription {
    private let analyzer: SpeechAnalyzer
    private let transcribers: [SpeechTranscriber]
    private let format: AVAudioFormat
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let inputStream: AsyncStream<AnalyzerInput>
    private var tasks: [Task<Void, Never>] = []
    // Touched only from the audio tap thread.
    nonisolated(unsafe) private var converter: AVAudioConverter?
    nonisolated(unsafe) private var converterSource: AVAudioFormat?

    private init(analyzer: SpeechAnalyzer, transcribers: [SpeechTranscriber], format: AVAudioFormat) {
        self.analyzer = analyzer
        self.transcribers = transcribers
        self.format = format
        (inputStream, input) = AsyncStream<AnalyzerInput>.makeStream()
    }

    /// The languages to listen in: the selected speech language plus a second
    /// one — chosen explicitly, or (`"auto"`) inferred from the scripts used
    /// in the text (Hangul → Korean, Latin → English, kana → Japanese,
    /// Han → Chinese). Empty when the primary language isn't supported
    /// on-device.
    static func locales(primary: String, secondary: String, script: String) async -> [Locale] {
        guard let first = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: primary)) else {
            return []
        }
        var result = [first]
        var candidates: [String] = []
        if secondary == "auto" {
            candidates = scriptLanguages(in: script)
        } else if !secondary.isEmpty {
            candidates = [secondary]
        }
        for identifier in candidates {
            guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: identifier)),
                  !result.contains(where: { $0.language.languageCode == locale.language.languageCode }) else { continue }
            result.append(locale)
        }
        return result
    }

    private static func scriptLanguages(in text: String) -> [String] {
        var hangul = 0, latin = 0, kana = 0, han = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0xAC00...0xD7A3: hangul += 1
            case 0x41...0x5A, 0x61...0x7A: latin += 1
            case 0x3040...0x30FF: kana += 1
            case 0x4E00...0x9FFF: han += 1
            default: break
            }
        }
        var languages: [String] = []
        if hangul >= 2 { languages.append("ko-KR") }
        if latin >= 8 { languages.append("en-US") }
        if kana >= 2 { languages.append("ja-JP") } else if han >= 2 { languages.append("zh-CN") }
        return languages
    }

    /// Downloads any missing language models, then builds the analyzer.
    static func make(locales: [Locale], contextualStrings: [String]) async throws -> MultilingualTranscription {
        // Progressive (volatile + fast) results, plus per-word timing and
        // confidence so languages can be merged word by word.
        let transcribers = locales.map {
            SpeechTranscriber(
                locale: $0,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults, .fastResults],
                attributeOptions: [.audioTimeRange, .transcriptionConfidence]
            )
        }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: transcribers) {
            try await request.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: transcribers) else {
            throw CocoaError(.featureUnsupported)
        }
        let analyzer = SpeechAnalyzer(
            modules: transcribers,
            options: .init(priority: .userInitiated, modelRetention: .lingering)
        )
        try await analyzer.prepareToAnalyze(in: format)
        if !contextualStrings.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = contextualStrings
            try? await analyzer.setContext(context)
        }
        return MultilingualTranscription(analyzer: analyzer, transcribers: transcribers, format: format)
    }

    func start(
        onResult: @escaping (_ stream: Int, _ words: [TimedWord], _ isFinal: Bool) -> Void,
        onError: @escaping (Error) -> Void
    ) {
        for (index, transcriber) in transcribers.enumerated() {
            tasks.append(Task {
                do {
                    for try await result in transcriber.results {
                        onResult(index, Self.words(in: result, stream: index), result.isFinal)
                    }
                } catch where !(error is CancellationError) {
                    onError(error)
                } catch {}
            })
        }
        let analyzer = analyzer, inputStream = inputStream
        tasks.append(Task {
            do {
                try await analyzer.start(inputSequence: inputStream)
            } catch where !(error is CancellationError) {
                onError(error)
            } catch {}
        })
    }

    /// Splits a result into timed words (one attributed run per word; runs
    /// without timing share the result's range).
    private static func words(in result: SpeechTranscriber.Result, stream: Int) -> [TimedWord] {
        var words: [TimedWord] = []
        for run in result.text.runs {
            let pieces = String(result.text[run.range].characters)
                .split(whereSeparator: \.isWhitespace)
                .filter { $0.contains { $0.isLetter || $0.isNumber } }
            guard !pieces.isEmpty else { continue }
            let range = run.audioTimeRange ?? result.range
            let start = range.start.seconds, end = range.end.seconds
            let step = (end - start) / Double(pieces.count)
            for (i, piece) in pieces.enumerated() {
                words.append(TimedWord(
                    text: String(piece),
                    start: start + step * Double(i),
                    end: start + step * Double(i + 1),
                    confidence: run.transcriptionConfidence ?? -1,
                    stream: stream
                ))
            }
        }
        return words
    }

    /// Called from the audio tap thread with microphone buffers.
    nonisolated func append(_ buffer: AVAudioPCMBuffer) {
        if converterSource != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
            converterSource = buffer.format
        }
        guard let converter else { return }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var consumed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, output.frameLength > 0 {
            input.yield(AnalyzerInput(buffer: output))
        }
    }

    func stop() {
        input.finish()
        tasks.forEach { $0.cancel() }
        tasks = []
        let analyzer = analyzer
        Task { await analyzer.cancelAndFinishNow() }
    }
}

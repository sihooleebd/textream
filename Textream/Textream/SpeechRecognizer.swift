//
//  SpeechRecognizer.swift
//  Textream
//
//  Created by Fatih Kadir Akın on 8.02.2026.
//

import AppKit
import Foundation
import Speech
import AVFoundation
import CoreAudio
import os

private let waveformUpdatesPerSecond = 20.0
private let speechCaptureBuffersPerSecond = 40.0

func speechCaptureFormat(for hardwareFormat: AVAudioFormat) -> AVAudioFormat? {
    guard hardwareFormat.channelCount > 1 else { return hardwareFormat }

    // An input-node tap must use the hardware sample rate. AVAudioEngine can
    // downmix channels here, but requesting a different rate raises an
    // uncaught AVFAudio format-mismatch exception on high-rate USB devices.
    return AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: hardwareFormat.sampleRate,
        channels: 1,
        interleaved: false
    )
}

func speechCaptureBufferSize(for format: AVAudioFormat) -> AVAudioFrameCount {
    AVAudioFrameCount(max(1024, format.sampleRate / speechCaptureBuffersPerSecond))
}

struct AudioInputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String

    static func allInputDevices() -> [AudioInputDevice] {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize) == noErr else { return [] }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize, &deviceIDs) == noErr else { return [] }

        var result: [AudioInputDevice] = []
        for deviceID in deviceIDs {
            // Check if device has input streams
            var inputAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(deviceID, &inputAddress, 0, nil, &streamSize) == noErr, streamSize > 0 else { continue }

            // Get UID
            var uidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var uid: CFString = "" as CFString
            var uidSize = UInt32(MemoryLayout<CFString>.size)
            let uidStatus = withUnsafeMutablePointer(to: &uid) { uidPointer in
                AudioObjectGetPropertyData(deviceID, &uidAddress, 0, nil, &uidSize, uidPointer)
            }
            guard uidStatus == noErr else { continue }

            // Get name
            var nameAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceNameCFString,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var name: CFString = "" as CFString
            var nameSize = UInt32(MemoryLayout<CFString>.size)
            let nameStatus = withUnsafeMutablePointer(to: &name) { namePointer in
                AudioObjectGetPropertyData(deviceID, &nameAddress, 0, nil, &nameSize, namePointer)
            }
            guard nameStatus == noErr else { continue }

            result.append(AudioInputDevice(id: deviceID, uid: uid as String, name: name as String))
        }
        return result
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        allInputDevices().first(where: { $0.uid == uid })?.id
    }
}

@Observable
class SpeechRecognizer {
    var recognizedCharCount: Int = 0
    var isListening: Bool = false
    var isStarting: Bool = false
    var error: String?
    var audioLevels: [CGFloat] = Array(repeating: 0, count: 30)
    var lastSpokenText: String = ""
    var shouldDismiss: Bool = false
    var shouldAdvancePage: Bool = false

    /// True when recent audio levels indicate the user is actively speaking
    var isSpeaking: Bool {
        voiceActivityDetector.isActive(at: ProcessInfo.processInfo.systemUptime)
    }

    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var audioEngine = AVAudioEngine()
    private var sourceText: String = ""
    private var sourceCharacters: [Character] = []
    private var annotationRanges: [Range<Int>] = []
    private var voiceActivityDetector = VoiceActivityDetector()
    private var matchStartOffset: Int = 0  // char offset to start matching from
    private var retryCount: Int = 0
    private let maxRetries: Int = 10
    private var configurationChangeObserver: Any?
    private var pendingRestart: DispatchWorkItem?
    private var sessionGeneration: Int = 0
    private var recognitionGeneration: Int = 0
    private var shouldListen: Bool = false
    private var suppressConfigChange: Bool = false
    private var requestLock = NSLock()
    private var preemptiveRestartTimer: Timer?
    /// Cross-script phonetic tracker: aligns live transcripts (in any of the
    /// listened languages) against the script and only moves forward.
    private var tracker = PhoneticTracker()
    /// On-device multi-language transcription (macOS 26+), type-erased so the
    /// class still deploys to macOS 15. `transcriptionFeed` is read from the
    /// audio thread under `requestLock`.
    private var transcription: AnyObject?
    private var transcriptionFeed: ((AVAudioPCMBuffer) -> Void)?
    /// A session built asynchronously and waiting for beginRecognition().
    private var preparedTranscription: AnyObject?
    /// Merges the per-language transcripts word by word.
    private var merger = TranscriptMerger()
    /// Uptime when the current analyzer session's audio began (word times
    /// are relative to it).
    private var transcriptionClock: TimeInterval = 0
    /// Set while rehearsing; collects every recognized word.
    private var rehearsal: RehearsalLog?
    private var rehearsalClock: TimeInterval = 0
    /// Records the microphone while rehearsing; used from the audio thread
    /// under `requestLock`.
    private var audioRecorder: RehearsalAudioRecorder?
    var isRehearsing: Bool { rehearsal != nil }
    /// Results computed before a jump can be delivered after it; matching
    /// ignores results for a short window so pre-jump speech isn't matched
    /// against the text at the new offset.
    private var lastJumpAt: Date = .distantPast
    /// When a voice was last heard, and when the current page began (uptime).
    private var lastVoiceAt: TimeInterval = 0
    private var pageStartedAt: TimeInterval = 0

    /// Update the source text while preserving the current recognized char count.
    /// Used by Director Mode to live-edit unread text without resetting read progress.
    func updateText(_ text: String, preservingCharCount: Int) {
        loadSource(text)
        recognizedCharCount = min(preservingCharCount, sourceText.count)
        recognizedCharCount = advancePastAnnotations(from: recognizedCharCount)
        matchStartOffset = recognizedCharCount
        tracker.jump(toCharOffset: recognizedCharCount)
    }

    private func loadSource(_ text: String) {
        let collapsed = splitTextIntoWords(text).joined(separator: " ")
        sourceText = collapsed
        sourceCharacters = Array(collapsed)
        annotationRanges = SpeechTextAlignment.annotationRanges(in: collapsed)
        tracker = PhoneticTracker(text: collapsed)
    }

    /// Jump highlight to a specific char offset (e.g. when user taps a word).
    /// The phonetic tracker re-anchors at the new offset, so recognition keeps
    /// running and tracking resumes on the first re-spoken word. The legacy
    /// engine restarts on far jumps to refresh its contextualStrings.
    /// retryCount is deliberately not touched here — resetting it on every
    /// tap would let a user keep a failing availability-retry loop alive
    /// forever.
    func jumpTo(charOffset: Int) {
        let clampedOffset = max(0, min(charOffset, sourceText.count))
        let targetOffset = advancePastAnnotations(from: clampedOffset)
        let distance = abs(targetOffset - recognizedCharCount)
        recognizedCharCount = targetOffset
        matchStartOffset = targetOffset
        tracker.jump(toCharOffset: targetOffset)
        lastJumpAt = Date()
        if isListening && (!audioEngine.isRunning || (transcription == nil && distance > 500)) {
            restartRecognition(resetRetryCount: false)
        }
    }

    /// True when a new page can be loaded without restarting the microphone.
    var canSwitchPagesInPlace: Bool {
        isListening && transcription != nil && NotchSettings.shared.listeningMode == .wordTracking
    }

    func start(with text: String) {
        pageStartedAt = ProcessInfo.processInfo.systemUptime
        if canSwitchPagesInPlace {
            // Keep listening across pages: restarting the recognizer would
            // drop the first words of the new page.
            // Words mid-sentence at the turn belong to the old page.
            recordRehearsal(merger.startOver())
            rehearsal?.pages.append(RehearsalLog.Page(text: text))
            lastSpokenText = ""
            loadSource(text)
            recognizedCharCount = advancePastAnnotations(from: 0)
            matchStartOffset = recognizedCharCount
            tracker.jump(toCharOffset: recognizedCharCount)
            return
        }
        // Clean up any previous session immediately so pending restarts
        // and stale taps are removed before the async auth callback fires.
        cleanupRecognition()
        flushRehearsalWords()
        rehearsal?.pages.append(RehearsalLog.Page(text: text))

        loadSource(text)
        recognizedCharCount = advancePastAnnotations(from: 0)
        matchStartOffset = recognizedCharCount
        tracker.jump(toCharOffset: recognizedCharCount)
        retryCount = 0
        error = nil
        sessionGeneration &+= 1
        shouldListen = true
        isListening = false
        isStarting = true
        requestMicrophoneAccessAndBegin(for: sessionGeneration)
    }

    private func requestMicrophoneAccessAndBegin(for generation: Int) {
        guard shouldListen, sessionGeneration == generation else { return }

        // Check microphone permission first
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .denied, .restricted:
            failListening("Microphone access denied. Open System Settings → Privacy & Security → Microphone to allow Textream.")
            openMicrophoneSettings()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self,
                          self.shouldListen,
                          self.sessionGeneration == generation else { return }
                    if granted {
                        self.beginAfterMicrophoneAccess(for: generation)
                    } else {
                        self.failListening("Microphone access denied. Open System Settings → Privacy & Security → Microphone to allow Textream.")
                    }
                }
            }
        case .authorized:
            beginAfterMicrophoneAccess(for: generation)
        @unknown default:
            failListening("Microphone authorization is unavailable.")
        }
    }

    private func beginAfterMicrophoneAccess(for generation: Int) {
        guard shouldListen, sessionGeneration == generation else { return }
        guard NotchSettings.shared.listeningMode == .wordTracking else {
            beginRecognition()
            return
        }
        // Prefer on-device SpeechAnalyzer: it runs several languages at once,
        // has no one-minute task limit, and needs no speech authorization.
        if #available(macOS 26.0, *), SpeechTranscriber.isAvailable {
            Task { [weak self] in
                let locales = await MultilingualTranscription.locales(
                    primary: NotchSettings.shared.speechLocale,
                    secondary: NotchSettings.shared.secondarySpeechLocale,
                    script: self?.sourceText ?? ""
                )
                guard let self, self.shouldListen, self.sessionGeneration == generation else { return }
                if locales.isEmpty {
                    self.analyzerLocales = nil
                    self.requestSpeechAuthAndBegin(for: generation)
                } else {
                    self.analyzerLocales = locales
                    self.beginRecognition()
                }
            }
            return
        }
        requestSpeechAuthAndBegin(for: generation)
    }

    /// Languages for the on-device analyzer; nil means use SFSpeechRecognizer.
    private var analyzerLocales: [Locale]?

    private func requestSpeechAuthAndBegin(for generation: Int) {
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self,
                      self.shouldListen,
                      self.sessionGeneration == generation else { return }
                switch status {
                case .authorized:
                    self.beginRecognition()
                default:
                    self.failListening("Speech recognition not authorized. Open System Settings → Privacy & Security → Speech Recognition to allow Textream.")
                    self.openSpeechRecognitionSettings()
                }
            }
        }
    }

    private func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    private func openSpeechRecognitionSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition") {
            NSWorkspace.shared.open(url)
        }
    }

    private func failListening(_ message: String) {
        voiceActivityDetector.reset()
        shouldListen = false
        isListening = false
        isStarting = false
        error = message
        cleanupRecognition()
    }

    func stop() {
        shouldListen = false
        sessionGeneration &+= 1
        isListening = false
        isStarting = false
        cleanupRecognition()
    }

    func forceStop() {
        shouldListen = false
        sessionGeneration &+= 1
        isListening = false
        isStarting = false
        sourceText = ""
        annotationRanges = []
        retryCount = maxRetries
        cleanupRecognition()
    }

    func resume() {
        guard !sourceText.isEmpty else { return }
        cleanupRecognition()
        retryCount = 0
        recognizedCharCount = advancePastAnnotations(from: recognizedCharCount)
        matchStartOffset = recognizedCharCount
        tracker.jump(toCharOffset: recognizedCharCount)
        shouldDismiss = false
        error = nil
        sessionGeneration &+= 1
        shouldListen = true
        isListening = false
        isStarting = true
        requestMicrophoneAccessAndBegin(for: sessionGeneration)
    }

    private func cleanupRecognitionTask() {
        recognitionGeneration &+= 1
        // Cancel any pending restart to prevent overlapping beginRecognition calls
        pendingRestart?.cancel()
        pendingRestart = nil

        stopPreemptiveTimer()

        if let observer = configurationChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configurationChangeObserver = nil
        }
        requestLock.lock()
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        transcriptionFeed = nil
        requestLock.unlock()
        recognitionTask?.cancel()
        recognitionTask = nil
        if #available(macOS 26.0, *) {
            (transcription as? MultilingualTranscription)?.stop()
        }
        transcription = nil
    }

    private func cleanupAudioEngine() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
    }

    private func cleanupRecognition() {
        cleanupRecognitionTask()
        cleanupAudioEngine()
        voiceActivityDetector.reset()
    }

    /// Coalesces all delayed beginRecognition() calls into a single pending work item.
    /// Any previously scheduled restart is cancelled before the new one is queued.
    private func scheduleBeginRecognition(after delay: TimeInterval) {
        pendingRestart?.cancel()
        guard shouldListen, !sourceText.isEmpty else { return }
        isListening = false
        isStarting = true
        let expectedSessionGeneration = sessionGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.shouldListen,
                  self.sessionGeneration == expectedSessionGeneration,
                  !self.sourceText.isEmpty else { return }
            self.pendingRestart = nil
            self.beginRecognition()
        }
        pendingRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func beginRecognition() {
        guard shouldListen, !sourceText.isEmpty else {
            isListening = false
            isStarting = false
            return
        }
        let expectedSessionGeneration = sessionGeneration
        let requiresSpeechRecognition = NotchSettings.shared.listeningMode == .wordTracking
        let prepared = preparedTranscription
        preparedTranscription = nil
        // Ensure clean state
        cleanupRecognition()
        guard shouldListen, sessionGeneration == expectedSessionGeneration else {
            if #available(macOS 26.0, *) { (prepared as? MultilingualTranscription)?.stop() }
            isListening = false
            isStarting = false
            return
        }
        isListening = false
        isStarting = true
        // New session = fresh transcripts
        resetTranscripts()

        // The on-device analyzer is built asynchronously (model assets,
        // audio format); come back here once it is ready.
        var analyzerSession: AnyObject?
        if requiresSpeechRecognition, #available(macOS 26.0, *), let locales = analyzerLocales {
            guard let session = prepared as? MultilingualTranscription else {
                prepareTranscription(locales: locales, generation: expectedSessionGeneration)
                return
            }
            analyzerSession = session
        }

        // Create a fresh engine so it picks up the current hardware format.
        // AVAudioEngine caches the device format internally and reset() alone
        // does not reliably flush it after a mic switch.
        audioEngine = AVAudioEngine()
        suppressConfigChange = false

        // Set selected microphone if configured
        let micUID = NotchSettings.shared.selectedMicUID
        if !micUID.isEmpty, let deviceID = AudioInputDevice.deviceID(forUID: micUID) {
            // Suppress config-change observer during our own device switch
            suppressConfigChange = true
            let inputUnit = audioEngine.inputNode.audioUnit
            if let audioUnit = inputUnit {
                var devID = deviceID
                AudioUnitSetProperty(
                    audioUnit,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &devID,
                    UInt32(MemoryLayout<AudioDeviceID>.size)
                )
                // Re-initialize audio unit so it picks up the new device's format
                AudioUnitUninitialize(audioUnit)
                AudioUnitInitialize(audioUnit)
            }
            // Allow config changes again after a settle period
            let expectedSessionGeneration = sessionGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self,
                      self.sessionGeneration == expectedSessionGeneration else { return }
                self.suppressConfigChange = false
            }
        }

        if let analyzerSession {
            speechRecognizer = nil
            recognitionRequest = nil
            transcription = analyzerSession
            transcriptionClock = ProcessInfo.processInfo.systemUptime
            rehearsal?.listeningStarts.append(transcriptionClock - rehearsalClock)
            if #available(macOS 26.0, *), let session = analyzerSession as? MultilingualTranscription {
                requestLock.lock()
                transcriptionFeed = { session.append($0) }
                requestLock.unlock()
            }
        } else if requiresSpeechRecognition {
            speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: NotchSettings.shared.speechLocale))
            guard let speechRecognizer else {
                // nil means the locale isn't supported for speech recognition —
                // that's permanent, so fail immediately instead of retrying.
                failListening("Speech recognition isn't supported for the selected language.")
                return
            }
            guard speechRecognizer.isAvailable else {
                // Unavailability is often transient (the recognition service
                // churns briefly after a task cancellation or device change).
                // Giving up here leaves the engine stopped and the app deaf —
                // retry like the invalid-format guard below does.
                if retryCount < maxRetries {
                    retryCount += 1
                    scheduleBeginRecognition(after: 0.5)
                } else {
                    failListening("Speech recognizer is not available.")
                }
                return
            }

            recognitionRequest = SFSpeechAudioBufferRecognitionRequest()
            guard let recognitionRequest else {
                failListening("Unable to create a speech recognition request.")
                return
            }
            recognitionRequest.shouldReportPartialResults = true
            recognitionRequest.taskHint = .dictation

            // Add contextual strings from the source text to improve STT accuracy
            let upcoming = String(sourceText.dropFirst(matchStartOffset))
            let contextWords = upcoming.split(separator: " ")
                .map { String($0).lowercased().filter { $0.isLetter || $0.isNumber } }
                .filter { $0.count >= 5 }
            let uniqueContextWords = Array(Set(contextWords).prefix(50))
            if !uniqueContextWords.isEmpty {
                recognitionRequest.contextualStrings = uniqueContextWords
            }
        } else {
            speechRecognizer = nil
            recognitionRequest = nil
        }

        let inputNode = audioEngine.inputNode
        let hardwareFormat = inputNode.outputFormat(forBus: 0)

        // Guard against invalid format during device transitions (e.g. mic switch)
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
            // Retry after a longer delay to let the audio system settle
            if retryCount < maxRetries {
                retryCount += 1
                scheduleBeginRecognition(after: 0.5)
            } else {
                failListening("Audio input is unavailable.")
            }
            return
        }

        // SFSpeechRecognizer expects mono voice audio. Downmix multi-channel
        // devices without changing the input node's hardware sample rate.
        guard let tapFormat = speechCaptureFormat(for: hardwareFormat) else {
            failListening("Audio input format is unsupported.")
            return
        }

        // Observe audio configuration changes (e.g. mic switched externally) to restart gracefully
        configurationChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            guard let self,
                  self.shouldListen,
                  !self.suppressConfigChange,
                  !self.sourceText.isEmpty else { return }
            self.restartRecognition()
        }

        // Belt-and-suspenders: ensure no stale tap exists before installing
        inputNode.removeTap(onBus: 0)

        let waveformFrameInterval = AVAudioFrameCount(
            max(1, tapFormat.sampleRate / waveformUpdatesPerSecond)
        )
        var framesSinceWaveformUpdate = waveformFrameInterval

        inputNode.installTap(
            onBus: 0,
            bufferSize: speechCaptureBufferSize(for: tapFormat),
            format: tapFormat
        ) { [weak self] buffer, _ in
            self?.appendBufferToRequest(buffer)

            framesSinceWaveformUpdate &+= buffer.frameLength
            guard framesSinceWaveformUpdate >= waveformFrameInterval else { return }
            framesSinceWaveformUpdate %= waveformFrameInterval

            guard let channelData = buffer.floatChannelData?[0] else { return }
            let frameLength = Int(buffer.frameLength)
            var sum: Float = 0
            for i in 0..<frameLength {
                sum += channelData[i] * channelData[i]
            }
            let rms = sqrt(sum / Float(max(frameLength, 1)))
            let level = CGFloat(min(rms * 5, 1.0))

            DispatchQueue.main.async {
                guard let self,
                      self.shouldListen,
                      self.sessionGeneration == expectedSessionGeneration else { return }
                self.recordAudioLevel(level)
            }
        }

        if let speechRecognizer, let recognitionRequest {
            recognitionGeneration &+= 1
            let currentRecognitionGeneration = recognitionGeneration
            let currentGeneration = sessionGeneration
            recognitionTask = speechRecognizer.recognitionTask(with: recognitionRequest) { [weak self] result, error in
                guard let self else { return }
                if let result {
                    let spoken = result.bestTranscription.formattedString
                    DispatchQueue.main.async {
                        // Ignore stale results from a previous session
                        guard self.sessionGeneration == currentGeneration,
                              self.recognitionGeneration == currentRecognitionGeneration else { return }
                        self.retryCount = 0 // Reset on success
                        self.lastSpokenText = spoken
                        self.advanceTracking(transcript: spoken)
                    }
                }
                if let error {
                    DispatchQueue.main.async {
                        guard self.sessionGeneration == currentGeneration,
                              self.recognitionGeneration == currentRecognitionGeneration else { return }
                        // If recognitionRequest is nil, cleanup already ran (intentional cancel) — don't retry
                        guard self.recognitionRequest != nil else { return }
                        guard self.shouldListen && !self.shouldDismiss && !self.sourceText.isEmpty else {
                            self.isListening = false
                            self.isStarting = false
                            return
                        }

                        self.matchStartOffset = self.recognizedCharCount

                        // Distinguish timeout errors (expected every ~60s) from real errors.
                        // SFSpeechRecognizer timeout is error code 1110 in kAFAssistantErrorDomain,
                        // or 216 (kAudioConverterErr_FormatNotSupported). Retry immediately for
                        // timeouts with no retry limit; use backoff for real errors.
                        let nsError = error as NSError
                        let isTimeout = nsError.code == 1110 || nsError.code == 216

                        if isTimeout {
                            // Expected timeout — restart immediately, no retry limit
                            self.retryCount = 0
                            if self.audioEngine.isRunning {
                                self.restartTask()
                            } else {
                                self.scheduleBeginRecognition(after: 0.1)
                            }
                        } else if self.retryCount < self.maxRetries {
                            self.retryCount += 1
                            let delay = min(Double(self.retryCount) * 0.5, 1.5)
                            self.scheduleBeginRecognition(after: delay)
                        } else {
                            self.failListening("Speech recognition stopped: \(error.localizedDescription)")
                        }
                    }
                }
            }
        }

        if #available(macOS 26.0, *), let session = transcription as? MultilingualTranscription {
            recognitionGeneration &+= 1
            let currentRecognitionGeneration = recognitionGeneration
            let currentGeneration = sessionGeneration
            let isCurrent = { [weak self] in
                self?.sessionGeneration == currentGeneration
                    && self?.recognitionGeneration == currentRecognitionGeneration
            }
            session.start(
                onResult: { [weak self] stream, words, isFinal in
                    guard let self, isCurrent() else { return }
                    self.retryCount = 0
                    self.handleTranscription(stream: stream, words: words, isFinal: isFinal)
                },
                onError: { [weak self] error in
                    guard let self, isCurrent(), self.shouldListen, !self.shouldDismiss else { return }
                    if self.retryCount < self.maxRetries {
                        self.retryCount += 1
                        self.scheduleBeginRecognition(after: min(Double(self.retryCount) * 0.5, 1.5))
                    } else {
                        self.failListening("Speech recognition stopped: \(error.localizedDescription)")
                    }
                }
            )
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
            guard shouldListen, sessionGeneration == expectedSessionGeneration else {
                cleanupRecognition()
                return
            }
            error = nil
            isStarting = false
            isListening = true
            if requiresSpeechRecognition && transcription == nil {
                startPreemptiveTimer()
            }
        } catch {
            // Transient failure after a device switch — retry with longer delay
            if retryCount < maxRetries {
                retryCount += 1
                scheduleBeginRecognition(after: 0.5)
            } else {
                failListening("Audio engine failed: \(error.localizedDescription)")
            }
        }
    }

    private func restartRecognition(resetRetryCount: Bool = true) {
        guard shouldListen, !sourceText.isEmpty else {
            isListening = false
            isStarting = false
            return
        }
        if resetRetryCount {
            retryCount = 0
        }
        isListening = false
        isStarting = true
        cleanupRecognition()
        scheduleBeginRecognition(after: 0.5)
    }

    // MARK: - Thread-safe buffer appending

    private func recordAudioLevel(_ level: CGFloat) {
        audioLevels.append(level)
        if audioLevels.count > 30 {
            audioLevels.removeFirst()
        }
        let now = ProcessInfo.processInfo.systemUptime
        voiceActivityDetector.process(level: level, at: now)
        if isSpeaking {
            lastVoiceAt = now
            if rehearsal != nil { rehearsal?.voiceActivity.append(now - rehearsalClock) }
        }
        finishPageIfReaderStopped(now)
    }

    /// Short final words ("Thank you all.", "네.") can be too faint to match.
    /// Once only the last word or two remain and the reader has gone quiet,
    /// the page is finished.
    private func finishPageIfReaderStopped(_ now: TimeInterval) {
        guard isListening,
              NotchSettings.shared.listeningMode == .wordTracking,
              recognizedCharCount < sourceText.count,
              tracker.nextPhone > 0,
              lastVoiceAt > pageStartedAt,
              now - lastVoiceAt > 1.2,
              tracker.remainingPhones <= min(10, tracker.phoneCount / 3) else { return }
        recognizedCharCount = sourceText.count
    }

    private func appendBufferToRequest(_ buffer: AVAudioPCMBuffer) {
        requestLock.lock()
        audioRecorder?.write(buffer)
        if let transcriptionFeed {
            transcriptionFeed(buffer)
        } else {
            recognitionRequest?.append(buffer)
        }
        requestLock.unlock()
    }

    // MARK: - Soft restart (task only, keeps audio engine running)

    private func restartTask() {
        guard shouldListen, isListening, audioEngine.isRunning, !sourceText.isEmpty else {
            isListening = false
            if shouldListen, !sourceText.isEmpty {
                cleanupRecognition()
                scheduleBeginRecognition(after: 0.5)
            }
            return
        }
        recognitionGeneration &+= 1
        let currentRecognitionGeneration = recognitionGeneration
        // Update match offset before restarting
        matchStartOffset = recognizedCharCount
        resetTranscripts()

        // Cancel any pending restart to avoid stale beginRecognition clobbering this session
        pendingRestart?.cancel()
        pendingRestart = nil

        // Cancel the old task and atomically swap to a new request under lock.
        // The lock prevents the audio tap from appending to the old request
        // between endAudio() and the new assignment.
        let newRequest = SFSpeechAudioBufferRecognitionRequest()
        newRequest.shouldReportPartialResults = true
        newRequest.taskHint = .dictation

        // Add contextual strings for the remaining text
        let upcoming = String(sourceText.dropFirst(matchStartOffset))
        let contextWords = upcoming.split(separator: " ")
            .map { String($0).lowercased().filter { $0.isLetter || $0.isNumber } }
            .filter { $0.count >= 5 }
        let uniqueWords = Array(Set(contextWords).prefix(50))
        if !uniqueWords.isEmpty {
            newRequest.contextualStrings = uniqueWords
        }

        // Nil out recognitionRequest before cancelling the old task so the
        // old task's error callback sees nil and skips retry logic. Then set
        // the new request after cancellation.
        requestLock.lock()
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        requestLock.unlock()
        recognitionTask?.cancel()
        recognitionTask = nil

        requestLock.lock()
        recognitionRequest = newRequest
        requestLock.unlock()

        // Start new recognition task
        guard let speechRecognizer, speechRecognizer.isAvailable else {
            // Transient unavailability — fall back to a full session restart
            // with retries rather than going permanently deaf.
            if retryCount < maxRetries {
                retryCount += 1
                scheduleBeginRecognition(after: 0.5)
            } else {
                // Don't leave the mic hot with no session consuming it
                failListening("Speech recognizer is not available.")
            }
            return
        }

        let currentGeneration = sessionGeneration
        recognitionTask = speechRecognizer.recognitionTask(with: newRequest) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let spoken = result.bestTranscription.formattedString
                DispatchQueue.main.async {
                    guard self.sessionGeneration == currentGeneration,
                          self.recognitionGeneration == currentRecognitionGeneration else { return }
                    self.retryCount = 0
                    self.lastSpokenText = spoken
                    self.advanceTracking(transcript: spoken)
                }
            }
            if let error {
                DispatchQueue.main.async {
                    guard self.sessionGeneration == currentGeneration,
                          self.recognitionGeneration == currentRecognitionGeneration else { return }
                    guard self.recognitionRequest != nil else { return }
                    guard self.shouldListen && !self.shouldDismiss && !self.sourceText.isEmpty else {
                        self.isListening = false
                        self.isStarting = false
                        return
                    }

                    self.matchStartOffset = self.recognizedCharCount

                    let nsError = error as NSError
                    let isTimeout = nsError.code == 1110 || nsError.code == 216

                    if isTimeout {
                        self.retryCount = 0
                        if self.audioEngine.isRunning {
                            self.restartTask()
                        } else {
                            self.scheduleBeginRecognition(after: 0.1)
                        }
                    } else if self.retryCount < self.maxRetries {
                        self.retryCount += 1
                        let delay = min(Double(self.retryCount) * 0.5, 1.5)
                        self.scheduleBeginRecognition(after: delay)
                    } else {
                        self.failListening("Speech recognition stopped: \(error.localizedDescription)")
                    }
                }
            }
        }

        startPreemptiveTimer()
    }

    // MARK: - Pre-emptive restart timer

    private func startPreemptiveTimer() {
        preemptiveRestartTimer?.invalidate()
        preemptiveRestartTimer = Timer.scheduledTimer(withTimeInterval: 55.0, repeats: true) { [weak self] _ in
            guard let self, self.isListening, !self.sourceText.isEmpty else { return }
            self.restartTask()
        }
    }

    private func stopPreemptiveTimer() {
        preemptiveRestartTimer?.invalidate()
        preemptiveRestartTimer = nil
    }

    // MARK: - Phonetic tracking

    private func resetTranscripts() {
        flushRehearsalWords()
        merger = TranscriptMerger()
        lastSpokenText = ""
    }

    /// One analyzer result for language `stream`. The languages are merged
    /// word by word; the teleprompter shows and tracks the merged words.
    private func handleTranscription(stream: Int, words: [TimedWord], isFinal: Bool) {
        let kept = merger.update(stream: stream, words: words, isFinal: isFinal)
        if isFinal { recordRehearsal(kept) }
        let recent = merger.merged(since: merger.latestTime - 30)
        let transcript = recent.map(\.text).joined(separator: " ")
        lastSpokenText = transcript
        advanceTracking(transcript: transcript)
    }

    // MARK: - Rehearsal

    func beginRehearsal(documentName: String? = nil) {
        rehearsalClock = ProcessInfo.processInfo.systemUptime
        rehearsal = RehearsalLog()
        rehearsal?.documentName = documentName
        let recorder = RehearsalAudioRecorder(
            url: RehearsalStore.shared.audioURL(for: rehearsal!.id),
            startUptime: rehearsalClock
        )
        requestLock.lock()
        audioRecorder = recorder
        requestLock.unlock()
        rehearsalLogger.notice("Rehearsal started")
    }

    /// Ends the rehearsal and returns what was captured.
    func endRehearsal() -> RehearsalLog? {
        flushRehearsalWords()
        requestLock.lock()
        audioRecorder?.finish()
        audioRecorder = nil
        requestLock.unlock()
        defer { rehearsal = nil }
        rehearsal?.duration = ProcessInfo.processInfo.systemUptime - rehearsalClock
        if let log = rehearsal {
            let words = log.pages.reduce(0) { $0 + $1.words.count }
            rehearsalLogger.notice("Rehearsal ended: \(log.pages.count) pages, \(words) words, \(Int(log.duration))s, analyzer \(self.analyzerLocales != nil)")
        }
        return rehearsal
    }

    private func recordRehearsal(_ words: [TimedWord]) {
        guard let count = rehearsal?.pages.count, count > 0, !words.isEmpty else { return }
        let offset = transcriptionClock - rehearsalClock
        rehearsal!.pages[count - 1].words += words.map {
            var word = $0
            word.start += offset
            word.end += offset
            return word
        }
    }

    /// Words still volatile when listening stops would otherwise be lost.
    private func flushRehearsalWords() {
        recordRehearsal(merger.pendingWords)
        merger.clearPending()
    }

    @discardableResult
    private func advanceTracking(transcript: String) -> Bool {
        // Results computed before a jump can be delivered just after it —
        // don't match pre-jump speech against the text at the new offset.
        guard Date().timeIntervalSince(lastJumpAt) > 0.3,
              let offset = tracker.advance(transcript: transcript) else { return false }
        let candidate = skipToNextWord(from: offset)
        guard candidate > recognizedCharCount else { return false }
        recognizedCharCount = candidate
        return true
    }

    /// Moves past trailing punctuation, spaces and [cues] so a finished
    /// sentence (and page) counts as fully read.
    private func skipToNextWord(from offset: Int) -> Int {
        var current = offset
        while current < sourceCharacters.count {
            if let range = annotationRanges.first(where: { $0.lowerBound == current }) {
                current = range.upperBound
                continue
            }
            let c = sourceCharacters[current]
            if c.isLetter || c.isNumber { break }
            current += 1
        }
        return current
    }

    @available(macOS 26.0, *)
    private func prepareTranscription(locales: [Locale], generation: Int) {
        // Bias recognition toward the script's English terms — the words a
        // Korean model is most likely to mangle.
        let terms = Set(sourceText.split(separator: " ").map {
            String($0).filter { $0.isASCII && $0.isLetter }
        }.filter { $0.count >= 4 })
        Task { [weak self] in
            do {
                let session = try await MultilingualTranscription.make(
                    locales: locales,
                    contextualStrings: Array(terms.prefix(100))
                )
                guard let self, self.shouldListen, self.sessionGeneration == generation else {
                    session.stop()
                    return
                }
                (self.preparedTranscription as? MultilingualTranscription)?.stop()
                self.preparedTranscription = session
                self.beginRecognition()
            } catch {
                // Assets unavailable (offline first run, etc.): use the
                // classic recognizer instead of going deaf.
                guard let self, self.shouldListen, self.sessionGeneration == generation else { return }
                self.analyzerLocales = nil
                self.requestSpeechAuthAndBegin(for: generation)
            }
        }
    }

    private func advancePastAnnotations(from offset: Int) -> Int {
        SpeechTextAlignment.advancePastAnnotations(
            in: sourceText,
            ranges: annotationRanges,
            from: offset
        )
    }
}

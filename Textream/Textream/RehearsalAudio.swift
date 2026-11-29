@preconcurrency import AVFoundation
import Foundation

/// Records the microphone during a rehearsal into an AAC file whose timeline
/// matches the rehearsal clock: silence is padded in wherever listening was
/// off (page changes, pauses), so word times double as playback positions.
/// `write` is called from the audio tap thread.
final class RehearsalAudioRecorder: @unchecked Sendable {
    private let url: URL
    private let startUptime: TimeInterval
    private let lock = NSLock()
    private var file: AVAudioFile?

    init(url: URL, startUptime: TimeInterval) {
        self.url = url
        self.startUptime = startUptime
    }

    nonisolated func write(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        if file == nil {
            file = try? AVAudioFile(
                forWriting: url,
                settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: buffer.format.sampleRate,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 64_000,
                ],
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
        }
        guard let file, buffer.format == file.processingFormat else { return }
        let rate = file.processingFormat.sampleRate
        let elapsed = ProcessInfo.processInfo.systemUptime - startUptime
        let bufferStart = AVAudioFramePosition((elapsed * rate).rounded()) - AVAudioFramePosition(buffer.frameLength)
        var missing = bufferStart - file.length
        if missing > AVAudioFramePosition(rate / 4),
           let silence = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate)) {
            while missing > 0 {
                let frames = AVAudioFrameCount(min(missing, AVAudioFramePosition(rate)))
                silence.frameLength = frames
                memset(silence.floatChannelData![0], 0, Int(frames) * MemoryLayout<Float>.size)
                try? file.write(from: silence)
                missing -= AVAudioFramePosition(frames)
            }
        }
        try? file.write(from: buffer)
    }

    /// Closes the file.
    nonisolated func finish() {
        lock.lock()
        file = nil
        lock.unlock()
    }
}

/// Plays a rehearsal recording from any moment.
@Observable
final class RehearsalPlayer {
    private var audio: AVAudioPlayer?
    private var timer: Timer?
    /// Playback position in seconds while playing or paused mid-way.
    private(set) var time: Double?
    private(set) var isPlaying = false

    var isAvailable: Bool { audio != nil }
    var duration: Double { audio?.duration ?? 0 }

    func load(_ url: URL?) {
        stop()
        audio = url.flatMap { try? AVAudioPlayer(contentsOf: $0) }
        audio?.prepareToPlay()
    }

    func play(from seconds: Double) {
        guard let audio else { return }
        audio.currentTime = max(0, min(seconds, audio.duration))
        audio.play()
        isPlaying = true
        time = audio.currentTime
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func toggle() {
        if isPlaying {
            audio?.pause()
            isPlaying = false
            timer?.invalidate()
        } else {
            play(from: time ?? 0)
        }
    }

    func stop() {
        audio?.stop()
        timer?.invalidate()
        isPlaying = false
        time = nil
    }

    private func tick() {
        guard let audio else { return }
        time = audio.currentTime
        if !audio.isPlaying {
            isPlaying = false
            timer?.invalidate()
        }
    }
}

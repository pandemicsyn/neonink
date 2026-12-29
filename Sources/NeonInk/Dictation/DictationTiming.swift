import Foundation

/// Keep the onset of quiet words while ignoring leading silence. Once open, preserve
/// all pauses for the recognizer. Only frames from an explicitly started capture enter here.
struct SpeechOnset<Frame> {
    private var pending: [(frame: Frame, duration: Double)] = []
    private var buffered = 0.0
    private var audible = 0.0
    private(set) var opened = false

    mutating func accept(_ frame: Frame, duration: Double, rms: Float, send: (Frame) -> Void) {
        guard !opened else { send(frame); return }
        guard duration > 0 else { return }
        pending.append((frame, duration))
        buffered += duration
        while let first = pending.first, buffered - first.duration >= 0.45 {
            buffered -= pending.removeFirst().duration
        }
        // Conservative floor (about -70 dBFS). Reject digital silence without
        // requiring a particular microphone gain or a language-specific detector.
        audible = rms >= 0.0003 ? audible + duration : 0
        guard audible >= 0.06 else { return }
        opened = true
        for item in pending { send(item.frame) }
        pending.removeAll()
    }
}

struct ReleaseTail {
    private var lastSound: ContinuousClock.Instant?
    mutating func observe(level: Double, now: ContinuousClock.Instant = .now) {
        if level >= 0.13 { lastSound = now }
    }

    func finished(since release: ContinuousClock.Instant, now: ContinuousClock.Instant = .now) -> Bool {
        let elapsed = now - release
        if elapsed >= .milliseconds(600) { return true }
        return elapsed >= .milliseconds(200) && lastSound.map { now - $0 >= .milliseconds(120) } != false
    }
}

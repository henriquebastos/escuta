/// Keeps a speaker capture's timeline moving while Core Audio delivers nothing. A
/// process tap calls its IOProc only while a tapped process runs output, so when the
/// source stops, the engine would hear nothing after the last word and hold the open
/// utterance until the next sound or Ctrl-C. The clock tells the capture to deliver
/// silence for that span instead.
///
/// Silence never reaches closer than `margin` to now, so a real buffer that arrives late
/// with a host time a little in the past still starts after the silence before it. A
/// buffer older than that loses the frames that the silence already covered, so the
/// capture never yields audio that overlaps what it yielded before. The resampler would
/// otherwise move such a buffer later, and the speaker timeline would stay that much
/// behind host time for the rest of the session.
struct SilenceClock {
    /// Where a real buffer goes after the silence already delivered.
    struct Admission: Equatable {
        /// Frames to drop from the start of the buffer.
        let dropFrames: Int
        /// Host time of the first frame kept.
        let hostTime: Double
    }

    /// Seconds without a real buffer before silence is delivered.
    let idle: Double
    /// Seconds that silence stays behind now.
    let margin: Double
    /// Host time up to which audio or silence was delivered.
    private(set) var deliveredEnd: Double
    private var lastRealDelivery: Double
    // True while the audio delivered last is silence, so an overlap covers only
    // silence and can be dropped. An overlap of two real buffers stays the resampler's.
    private var silenceLast = false

    init(start: Double, idle: Double = 0.25, margin: Double = 0.1) {
        self.idle = idle
        self.margin = margin
        self.deliveredEnd = start
        self.lastRealDelivery = start
    }

    /// Records a real buffer of `frames` at `hostTime`. Returns the frames to drop and the
    /// host time to stamp on the rest, or nil when the silence already covered all of it.
    @discardableResult
    mutating func admit(hostTime: Double, frames: Int, sampleRate: Double, now: Double) -> Admission? {
        lastRealDelivery = now
        guard sampleRate > 0, silenceLast, hostTime < deliveredEnd else {
            if sampleRate > 0 { deliveredEnd = max(deliveredEnd, hostTime + Double(frames) / sampleRate) }
            silenceLast = false
            return Admission(dropFrames: 0, hostTime: hostTime)
        }
        let drop = Int(((deliveredEnd - hostTime) * sampleRate).rounded())
        guard drop < frames else { return nil }
        let start = deliveredEnd
        deliveredEnd += Double(frames - drop) / sampleRate
        silenceLast = false
        return Admission(dropFrames: drop, hostTime: start)
    }

    /// The silence to deliver at `now`, as its start host time and whole frames at
    /// `sampleRate`, or nil while real buffers still come. The delivered end advances by
    /// the frames, not the seconds, so rounding never drifts the timeline.
    mutating func silence(now: Double, sampleRate: Double) -> (hostTime: Double, frames: Int)? {
        guard sampleRate > 0, now - lastRealDelivery >= idle else { return nil }
        let frames = Int(((now - margin - deliveredEnd) * sampleRate).rounded(.down))
        guard frames > 0 else { return nil }
        let start = deliveredEnd
        deliveredEnd += Double(frames) / sampleRate
        silenceLast = true
        return (start, frames)
    }
}

/// Splits `frames` of silence into buffers of at most one second, each with its offset
/// in frames from the start.
func silenceChunks(frames: Int, sampleRate: Double) -> [(offset: Int, frames: Int)] {
    let chunk = max(1, Int(sampleRate.rounded()))
    return stride(from: 0, to: max(0, frames), by: chunk).map { ($0, min(chunk, frames - $0)) }
}

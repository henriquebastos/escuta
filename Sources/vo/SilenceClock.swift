/// Keeps a speaker capture's timeline moving while Core Audio delivers nothing. A
/// process tap calls its IOProc only while a tapped process runs output, so when the
/// source stops, the engine would hear nothing after the last word and hold the open
/// utterance until the next sound or Ctrl-C. The clock tells the capture to deliver
/// silence for that span instead.
///
/// Silence never reaches closer than `margin` to now, so a real buffer that arrives late
/// with a host time a little in the past still starts after the silence before it.
struct SilenceClock {
    /// Seconds without a real buffer before silence is delivered.
    let idle: Double
    /// Seconds that silence stays behind now.
    let margin: Double
    /// Host time up to which audio or silence was delivered.
    private(set) var deliveredEnd: Double
    private var lastRealDelivery: Double

    init(start: Double, idle: Double = 0.25, margin: Double = 0.1) {
        self.idle = idle
        self.margin = margin
        self.deliveredEnd = start
        self.lastRealDelivery = start
    }

    /// Records a real buffer. Returns the seconds by which it starts before the audio
    /// already delivered, which is 0 unless silence ran ahead of it.
    @discardableResult
    mutating func delivered(hostTime: Double, seconds: Double, now: Double) -> Double {
        let overlap = max(0, deliveredEnd - hostTime)
        deliveredEnd = max(deliveredEnd, hostTime + seconds)
        lastRealDelivery = now
        return overlap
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
        return (start, frames)
    }
}

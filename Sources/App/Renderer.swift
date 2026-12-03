import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Wall-clock + audio-stream timing metadata attached to a finalized chunk.
struct ChunkTiming: Sendable {
    /// Wall-clock instant the chunk represents. For live channels (.mic / .spk)
    /// this is when the pipeline received the finalized result. For .file (escuta
    /// --input) it is anchored to the file's own timeline (local-TZ
    /// 1970-01-01T00:00:00 + audio.start), so two runs of the same file in the
    /// same local timezone produce the same value.
    let timestamp: Date
    /// Start offset (seconds) on the shared session timeline, whose origin is common to
    /// mic + speaker. Nil when the transcriber range was invalid/non-finite.
    let audioStart: Double?
    /// End offset (seconds) on the shared session timeline. Nil when unavailable.
    let audioEnd: Double?
}

/// Aggregated transcription confidence for a finalized chunk. `mean` is weighted by
/// run length, `min` is the worst run. A chunk with no per-run confidence is carried
/// as a nil `ChunkConfidence`, never as zeros.
struct ChunkConfidence: Sendable {
    let mean: Double
    let min: Double
}

/// Events fed into Renderer from the pipeline.
///
/// `srcLangOverride` / `dstLangOverride` exist for multi-source (auto-detect)
/// mode, where each finalized chunk's locale is decided per-utterance rather
/// than fixed by the renderer's constructor. Single-locale callers leave them
/// nil and the renderer's `sourceLang` / `targetLang` defaults apply.
///
/// `awaitsTranslation` is false for a chunk no translation will ever arrive for, such
/// as one in a language that has no translation lane. With translation enabled it
/// still commits in source order, but as soon as it reaches the head of the queue,
/// so it never holds back the chunks behind it until EOF.
enum RenderEvent: Sendable {
    case volatile(channel: AudioChannel, text: String)
    case finalized(channel: AudioChannel, seq: Int, source: String, timing: ChunkTiming, confidence: ChunkConfidence?, srcLangOverride: String? = nil, dstLangOverride: String? = nil, awaitsTranslation: Bool = true)
    case translated(seq: Int, target: String)
    case eof
}

protocol Renderer: Sendable {
    func handle(_ event: RenderEvent) async
    func flush() async
}

/// Renderer that keeps source order strict and supports multiple audio channels.
///
/// Algorithm overview:
///   - A FIFO commitQueue holds (seq, channel, source, translation?) pairs in arrival order.
///   - Translations may arrive out of order; we buffer them on the matching pair
///     but only commit (= print to scrollback) starting from the queue head, while
///     the head pair's translation is already filled in.
///   - Each channel keeps its own volatile text in the live region at the bottom.
///
/// TTY mode redraws the live region in place using ANSI cursor control. Non-TTY
/// (piped) mode emits one JSON line per committed pair and ignores volatile updates.
actor StreamRenderer: Renderer {
    struct Pair {
        let seq: Int
        let channel: AudioChannel
        let source: String
        let timing: ChunkTiming
        let confidence: ChunkConfidence?
        /// Per-chunk source-locale override (multi-source auto-detect mode). nil
        /// means fall back to the renderer's constructor-time `sourceLang`.
        let srcLangOverride: String?
        /// Per-chunk target-locale override. nil → renderer's `targetLang`.
        let dstLangOverride: String?
        let awaitsTranslation: Bool
        var target: String?
    }

    private let mode: Mode
    private let out: FileHandle
    /// Name of the engine that produced every chunk of this run, for the JSONL
    /// `engine` field. One engine serves the whole run, so it is set once here
    /// rather than carried on each event.
    private let engineName: String
    private let sourceLang: String
    private let targetLang: String
    private let translationEnabled: Bool
    private let showChannelLabel: Bool
    private let sourceColumnPad: String
    private let sinks: [any TranscriptSink]
    private let isSummaryView: Bool
    /// Where JSONL mode writes its segment and partial records.
    private let events: EventReporter
    /// True for the reporter the renderer built for itself. Only that one is flushed
    /// here. The run's reporter is flushed after `end`, and waiting for a slow stdout
    /// reader inside this actor would hold every later event, the drain's included.
    private let ownsEvents: Bool

    private var commitQueue: [Pair] = []
    private var volatileTexts: [AudioChannel: String] = [:]
    private var liveRegionLines: Int = 0   // how many lines we currently own at the bottom
    private var finalizedCount: Int = 0    // total utterances finalized (for exit summary)
    private var isShuttingDown: Bool = false

    /// Total utterances finalized so far (across all channels).
    var utteranceCount: Int { finalizedCount }

    enum Mode {
        case tty
        case jsonl
    }

    init(
        mode: Mode,
        engineName: String,
        sourceLang: String,
        targetLang: String,
        translationEnabled: Bool = true,
        showChannelLabel: Bool = true,
        out: FileHandle = .standardOutput,
        sinks: [any TranscriptSink] = [],
        isSummaryView: Bool = false,
        events: EventReporter? = nil
    ) {
        self.mode = mode
        self.out = out
        // A renderer without the run's reporter (a test) writes its records to `out`.
        self.ownsEvents = events == nil
        self.events = events ?? EventReporter(
            output: mode == .jsonl ? FileDescriptorEventOutput(descriptor: out.fileDescriptor) : nil,
            gates: .none,
            holdsUntilSession: false,
            stderr: { _ in }
        )
        self.engineName = engineName
        self.sourceLang = sourceLang
        self.targetLang = targetLang
        self.translationEnabled = translationEnabled
        self.showChannelLabel = showChannelLabel
        // With label: "HH:MM:SS" (8) + " " (1) + "[mic]" (5) + "  " (2) = 16.
        // Without:    "HH:MM:SS" (8) + "   " (3)                        = 11.
        self.sourceColumnPad = String(repeating: " ", count: showChannelLabel ? 16 : 11)
        self.sinks = sinks
        self.isSummaryView = isSummaryView
    }

    func handle(_ event: RenderEvent) async {
        if isShuttingDown { return }
        switch event {
        case .volatile(let channel, let text):
            if isSummaryView { return }
            volatileTexts[channel] = text
            if mode == .tty { redrawLiveRegion() }
            if events.selects(.partial) {
                events.report(Event(type: .partial, channel: channel, fields: ["text": .string(text)]))
            }

        case .finalized(let channel, let seq, let source, let timing, let confidence, let srcLangOverride, let dstLangOverride, let awaitsTranslation):
            volatileTexts[channel] = ""
            finalizedCount += 1
            if translationEnabled {
                commitQueue.append(Pair(seq: seq, channel: channel, source: source, timing: timing, confidence: confidence, srcLangOverride: srcLangOverride, dstLangOverride: dstLangOverride, awaitsTranslation: awaitsTranslation, target: nil))
                // Drain before redrawing. drainCommitQueue clears the live region
                // as a side effect, so the reverse order would blank the pending
                // "(translating…)" lines until the next event arrives.
                drainCommitQueue()
                if mode == .tty && !isSummaryView { redrawLiveRegion() }
            } else {
                // No translation: commit immediately, source-only.
                if mode == .tty && !isSummaryView { clearLiveRegion() }
                emitSourceOnly(channel: channel, seq: seq, source: source, timing: timing, confidence: confidence, srcLangOverride: srcLangOverride)
                if mode == .tty && !isSummaryView { redrawLiveRegion() }
            }

        case .translated(let seq, let target):
            if let idx = commitQueue.firstIndex(where: { $0.seq == seq }) {
                commitQueue[idx].target = target
            }
            drainCommitQueue()
            if mode == .tty && !isSummaryView { redrawLiveRegion() }

        case .eof:
            drainCommitQueue(forceUntranslated: true)
            if mode == .tty && !isSummaryView {
                clearLiveRegion()
            }
            // After eof, ignore any straggler events so audio threads can't redraw
            // over the exit prompt/summary that follows.
            isShuttingDown = true
        }
    }

    func flush() async {
        for sink in sinks { await sink.flush() }
        if ownsEvents { events.finish() }
        try? out.synchronize()
    }

    // MARK: - Commit

    private func drainCommitQueue(forceUntranslated: Bool = false) {
        guard !commitQueue.isEmpty else { return }
        if mode == .tty && !isSummaryView { clearLiveRegion() }

        while let head = commitQueue.first {
            if let target = head.target {
                emitCommittedPair(pair: head, target: target)
                commitQueue.removeFirst()
            } else if forceUntranslated || !head.awaitsTranslation {
                emitCommittedPair(pair: head, target: nil)
                commitQueue.removeFirst()
            } else {
                break
            }
        }
    }

    /// Display initial notification when summary mode is active.
    func renderInitialSummaryView() {
        guard isSummaryView, mode == .tty else { return }
        writeLine("\u{001B}[38;5;244m(Real-time summary enabled. Summary chunks will be appended as audio progresses...)\u{001B}[0m\n")
    }

    /// Append a newly generated summary chunk to the terminal.
    func appendSummaryChunk(_ chunk: Summarizer.ChunkSummary) {
        guard isSummaryView, mode == .tty else { return }
        var header = "\u{001B}[1;36m"
        if !chunk.startTime.isEmpty && !chunk.endTime.isEmpty {
            header += "[\(chunk.startTime) - \(chunk.endTime)]"
        } else {
            header += "[Summary]"
        }
        header += "\u{001B}[0m \u{001B}[38;5;244mPart \(chunk.index + 1) (\(chunk.utteranceCount) utterances)\u{001B}[0m"

        writeLine(header)
        writeLine(chunk.summaryText + "\n")
    }

    /// True when stdout or a sink reads the JSONL record of a chunk.
    private var needsRecord: Bool {
        (mode == .jsonl && events.selects(.segment)) || sinks.contains { $0.needsRecord }
    }

    private func commitToSinks(_ chunk: CommittedChunk) {
        for sink in sinks { sink.commit(chunk) }
    }

    private func emitSourceOnly(channel: AudioChannel, seq: Int, source: String, timing: ChunkTiming, confidence: ChunkConfidence?, srcLangOverride: String?) {
        // Skip the JSONSerialization unless someone is going to consume it. In TTY
        // mode with no transcript sink (e.g. `escuta < /dev/null` where stdout is a TTY
        // but stdin isn't, so SessionLog is never opened) the serialized bytes
        // would just be thrown away.
        let record: Event? = needsRecord
            ? segmentEvent(seq: seq, channel: channel, source: source, target: nil, timing: timing, confidence: confidence, includeTarget: false, srcLangOverride: srcLangOverride, dstLangOverride: nil)
            : nil

        commitToSinks(CommittedChunk(seq: seq, channel: channel, timestamp: timing.timestamp, source: source, target: nil, record: record?.jsonLine))

        if isSummaryView {
            return
        }

        switch mode {
        case .tty:
            writeLine("\(ttyHeader(timing.timestamp, channel))\(source)")
        case .jsonl:
            if let record { events.report(record) }
        }
    }

    private func emitCommittedPair(pair: Pair, target: String?) {
        let record: Event? = needsRecord
            ? segmentEvent(seq: pair.seq, channel: pair.channel, source: pair.source, target: target, timing: pair.timing, confidence: pair.confidence, includeTarget: translationEnabled, srcLangOverride: pair.srcLangOverride, dstLangOverride: pair.dstLangOverride)
            : nil

        commitToSinks(CommittedChunk(seq: pair.seq, channel: pair.channel, timestamp: pair.timing.timestamp, source: pair.source, target: target, record: record?.jsonLine))

        if isSummaryView {
            return
        }

        switch mode {
        case .tty:
            writeLine("\(ttyHeader(pair.timing.timestamp, pair.channel))\(pair.source)")
            if let target {
                // Skip the translation line in TTY when the (src → dst) is a
                // passthrough: same language on both sides and identical text.
                // Compare language subtags so this matches Pipeline.isSameLanguage,
                // which decides upstream passthrough by language code only.
                // Otherwise --src ja-JP --dst ja (same language, different region)
                // would be a passthrough in the translator (text echoed) but the
                // TTY would still print the redundant line. JSONL still emits the
                // redundant `dst` because downstream readers may rely on the
                // schema being uniform across chunks.
                let srcLang = pair.srcLangOverride ?? self.sourceLang
                let dstLang = pair.dstLangOverride ?? self.targetLang
                let isPassthrough = sameLanguageSubtag(srcLang, dstLang) && target == pair.source
                if !isPassthrough {
                    writeLine("\(sourceColumnPad)\u{001B}[38;5;244m\(target)\u{001B}[0m")
                }
            } else {
                writeLine("\(sourceColumnPad)\u{001B}[38;5;240m(no translation)\u{001B}[0m")
            }
        case .jsonl:
            if let record { events.report(record) }
        }
    }

    /// True when two BCP-47 strings name the same primary language regardless of
    /// region or script (e.g. `ja-JP` matches `ja`). Used to decide TTY passthrough
    /// suppression consistently with `Pipeline.isSameLanguage`. Returns false when
    /// either side has no parseable language subtag, so a malformed identifier
    /// never suppresses output silently.
    private func sameLanguageSubtag(_ a: String, _ b: String) -> Bool {
        let aCode = Locale(identifier: a).language.languageCode?.identifier
        let bCode = Locale(identifier: b).language.languageCode?.identifier
        guard let aCode, let bCode else { return false }
        return aCode == bCode
    }

    private func segmentEvent(
        seq: Int,
        channel: AudioChannel,
        source: String,
        target: String?,
        timing: ChunkTiming,
        confidence: ChunkConfidence?,
        includeTarget: Bool,
        srcLangOverride: String?,
        dstLangOverride: String?
    ) -> Event {
        var fields: [String: EventValue] = ["seq": .int(seq), "engine": .string(engineName)]
        if let start = timing.audioStart, let end = timing.audioEnd {
            fields["audio"] = .object(["start": .seconds(start), "end": .seconds(end)])
        }
        let srcLang = srcLangOverride ?? self.sourceLang
        let dstLang = dstLangOverride ?? self.targetLang
        var srcObject: [String: EventValue] = ["lang": .string(srcLang), "text": .string(source)]
        if let confidence {
            srcObject["confidence"] = .object([
                "mean": .number(confidence.mean, places: 3),
                "min": .number(confidence.min, places: 3),
            ])
        }
        fields["src"] = .object(srcObject)
        if includeTarget {
            fields["dst"] = .object(["lang": .string(dstLang), "text": .optional(target)])
        }
        return Event(type: .segment, timestamp: timing.timestamp, channel: channel, fields: fields)
    }

    // MARK: - TTY formatting helpers

    /// Pad to where [mic]/[spk] starts on volatile lines (no timestamp). Only used
    /// when channel labels are shown.
    private static let channelColumnPad = String(repeating: " ", count: 9)

    /// 256-color palette code for the given channel. Shared by the timestamp and
    /// the [mic]/[spk] label so the eye reads both as the same channel.
    private func channelColor(_ channel: AudioChannel) -> Int {
        channel.tint256
    }

    private func ttyTimestamp(_ date: Date, channel: AudioChannel) -> String {
        let s = StreamRenderer.ttyTime.string(from: date)
        return "\u{001B}[38;5;\(channelColor(channel))m\(s)\u{001B}[0m"
    }

    private func ttyChannel(_ channel: AudioChannel) -> String {
        let label: String
        switch channel {
        case .mic:     label = "[mic]"
        case .speaker: label = "[spk]"
        case .file:    label = "[file]"
        }
        return "\u{001B}[38;5;\(channelColor(channel))m\(label)\u{001B}[0m"
    }

    /// Build the leading "<timestamp> [mic]  " (or "<timestamp>   " when only one
    /// channel is active and the label is suppressed) segment.
    private func ttyHeader(_ timestamp: Date, _ channel: AudioChannel) -> String {
        showChannelLabel
            ? "\(ttyTimestamp(timestamp, channel: channel)) \(ttyChannel(channel))  "
            : "\(ttyTimestamp(timestamp, channel: channel))   "
    }

    // 24-hour HH:mm:ss formatter for TTY timestamps, in local timezone. The summary
    // sink labels its lines with it too.
    static let ttyTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        return f
    }()

    // MARK: - TTY live region

    private func redrawLiveRegion() {
        // Pending pairs (translation not yet arrived) plus per-channel volatile lines.
        var lines: [String] = []
        for pair in commitQueue where pair.target == nil {
            let status = pair.awaitsTranslation ? "(translating…)" : "(no translation)"
            lines.append("\(ttyHeader(pair.timing.timestamp, pair.channel))\(pair.source)")
            lines.append("\(sourceColumnPad)\u{001B}[38;5;240m\(status)\u{001B}[0m")
        }
        for channel in AudioChannel.allCases {
            if let v = volatileTexts[channel], !v.isEmpty {
                // In-progress fragment is rendered in the same dim 244 the
                // translation lines use, so the eye knows it's not committed yet.
                // The "… " leader stays at 240 (darker) so it reads as a leader
                // rather than as the start of the fragment text itself.
                let leader = "\u{001B}[38;5;240m… \u{001B}[0m"
                let body = "\u{001B}[38;5;244m\(v)\u{001B}[0m"
                if showChannelLabel {
                    lines.append("\(Self.channelColumnPad)\(ttyChannel(channel))  \(leader)\(body)")
                } else {
                    lines.append("\(sourceColumnPad)\(leader)\(body)")
                }
            }
        }

        clearLiveRegion()

        // Count *physical* terminal rows so the next clear knows how far to move up.
        // Long source text wraps across multiple rows on narrow terminals.
        let termWidth = terminalWidth()
        var totalRows = 0
        for line in lines {
            writeLine(line)
            totalRows += rowsNeeded(forLine: line, termWidth: termWidth)
        }
        liveRegionLines = totalRows
    }

    private func clearLiveRegion() {
        guard liveRegionLines > 0 else { return }
        var buf = "\r"  // ensure cursor at column 0 before moving up
        for _ in 0..<liveRegionLines {
            buf += "\u{001B}[A"   // up one
            buf += "\u{001B}[2K"  // clear entire line
        }
        write(buf)
        liveRegionLines = 0
    }

    // MARK: - Terminal width and display width

    private func terminalWidth() -> Int {
        var ws = winsize()
        let fd = out.fileDescriptor
        if ioctl(fd, UInt(TIOCGWINSZ), &ws) == 0, ws.ws_col > 0 {
            return Int(ws.ws_col)
        }
        return 80
    }

    /// How many physical terminal rows the given (possibly ANSI-colored) line occupies.
    private func rowsNeeded(forLine line: String, termWidth: Int) -> Int {
        let w = displayWidth(stripANSI(line))
        guard termWidth > 0 else { return 1 }
        return max(1, (w + termWidth - 1) / termWidth)
    }

    /// Strip ANSI CSI escapes (e.g. \e[38;5;208m) for accurate width measurement.
    private func stripANSI(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        var i = s.unicodeScalars.startIndex
        let end = s.unicodeScalars.endIndex
        while i < end {
            let c = s.unicodeScalars[i]
            if c == "\u{001B}" {
                let nextIdx = s.unicodeScalars.index(after: i)
                if nextIdx < end && s.unicodeScalars[nextIdx] == "[" {
                    // Skip until a final byte (any letter or @ etc., range 0x40-0x7E).
                    var j = s.unicodeScalars.index(after: nextIdx)
                    while j < end {
                        let ch = s.unicodeScalars[j].value
                        if ch >= 0x40 && ch <= 0x7E { break }
                        j = s.unicodeScalars.index(after: j)
                    }
                    i = (j < end) ? s.unicodeScalars.index(after: j) : end
                    continue
                }
            }
            out.append(c)
            i = s.unicodeScalars.index(after: i)
        }
        return String(out)
    }

    /// Display width counted in monospace cells (East Asian Wide = 2).
    private func displayWidth(_ s: String) -> Int {
        var width = 0
        for scalar in s.unicodeScalars {
            width += isWideScalar(scalar) ? 2 : 1
        }
        return width
    }

    private func isWideScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x1100...0x115F).contains(v)   // Hangul Jamo
            || (0x2E80...0x303E).contains(v)   // CJK Radicals / Kangxi
            || (0x3041...0x33FF).contains(v)   // Hiragana, Katakana, CJK Symbols
            || (0x3400...0x4DBF).contains(v)   // CJK Extension A
            || (0x4E00...0x9FFF).contains(v)   // CJK Unified
            || (0xA000...0xA4CF).contains(v)   // Yi
            || (0xAC00...0xD7A3).contains(v)   // Hangul Syllables
            || (0xF900...0xFAFF).contains(v)   // CJK Compatibility
            || (0xFE30...0xFE4F).contains(v)   // CJK Compatibility Forms
            || (0xFF00...0xFF60).contains(v)   // Fullwidth Forms
            || (0xFFE0...0xFFE6).contains(v)   // Fullwidth signs
            || (0x1F300...0x1F6FF).contains(v) // Emoji misc
            || (0x1F900...0x1F9FF).contains(v) // Emoji extras
    }

    // MARK: - IO

    private func writeLine(_ s: String) { write(s + "\n") }

    private func write(_ s: String) {
        if let data = s.data(using: .utf8) {
            try? out.write(contentsOf: data)
        }
    }
}

/// Decide which mode to use. If `jsonForced` is true, always JSONL; otherwise auto-detect via isatty.
func detectRenderMode(jsonForced: Bool) -> StreamRenderer.Mode {
    if jsonForced { return .jsonl }
    return isatty(fileno(stdout)) != 0 ? .tty : .jsonl
}

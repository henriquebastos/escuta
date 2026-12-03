import Foundation
import Testing
@testable import vo

/// Drives a `StreamRenderer` in JSONL mode against an in-memory pipe and returns the
/// emitted lines parsed back into dictionaries, so tests can assert on the wire format
/// without touching any audio / Speech / Translation framework.
private func renderJSONL(
    translationEnabled: Bool,
    showChannelLabel: Bool = true,
    _ body: (StreamRenderer) async -> Void
) async -> [[String: Any]] {
    let pipe = Pipe()
    let renderer = StreamRenderer(
        mode: .jsonl,
        engineName: "test-engine",
        sourceLang: "en-US",
        targetLang: translationEnabled ? "ja-JP" : "",
        translationEnabled: translationEnabled,
        showChannelLabel: showChannelLabel,
        out: pipe.fileHandleForWriting
    )

    await body(renderer)
    await renderer.handle(.eof)
    await renderer.flush()

    try? pipe.fileHandleForWriting.close()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    try? pipe.fileHandleForReading.close()
    let text = String(decoding: data, as: UTF8.self)
    return text
        .split(separator: "\n")
        .compactMap {
            guard let d = $0.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
        }
}

/// Same driver as `renderJSONL` but returns the raw emitted lines, so tests can assert
/// on the exact wire text (e.g. that a number is not leaking binary-float artifacts).
private func renderJSONLLines(
    translationEnabled: Bool,
    _ body: (StreamRenderer) async -> Void
) async -> [String] {
    let pipe = Pipe()
    let renderer = StreamRenderer(
        mode: .jsonl,
        engineName: "test-engine",
        sourceLang: "en-US",
        targetLang: translationEnabled ? "ja-JP" : "",
        translationEnabled: translationEnabled,
        showChannelLabel: true,
        out: pipe.fileHandleForWriting
    )

    await body(renderer)
    await renderer.handle(.eof)
    await renderer.flush()

    try? pipe.fileHandleForWriting.close()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    try? pipe.fileHandleForReading.close()
    return String(decoding: data, as: UTF8.self)
        .split(separator: "\n")
        .map(String.init)
}

private let timing = ChunkTiming(
    timestamp: Date(timeIntervalSince1970: 1_700_000_000),
    audioStart: 0.124,
    audioEnd: 1.582
)

private func src(_ obj: [String: Any]) -> [String: Any]? { obj["src"] as? [String: Any] }
private func dst(_ obj: [String: Any]) -> [String: Any]? { obj["dst"] as? [String: Any] }

@Suite("StreamRenderer JSONL")
struct RendererTests {
    /// Invariant: strict source-order commit. A translation that arrives early for a
    /// later chunk must not jump ahead of an untranslated earlier chunk.
    @Test func commitsInSourceOrderDespiteOutOfOrderTranslations() async {
        let objs = await renderJSONL(translationEnabled: true) { r in
            await r.handle(.finalized(channel: .mic, seq: 0, source: "Hello", timing: timing, confidence: nil))
            await r.handle(.finalized(channel: .speaker, seq: 1, source: "World", timing: timing, confidence: nil))
            // seq 1 finishes translating first, but seq 0 is still pending.
            await r.handle(.translated(seq: 1, target: "世界"))
            await r.handle(.translated(seq: 0, target: "こんにちは"))
        }

        #expect(objs.count == 2)
        #expect(objs.compactMap { $0["seq"] as? Int } == [0, 1])
        #expect(src(objs[0])?["text"] as? String == "Hello")
        #expect(dst(objs[0])?["text"] as? String == "こんにちは")
        #expect(src(objs[1])?["text"] as? String == "World")
        #expect(dst(objs[1])?["text"] as? String == "世界")
    }

    /// Every record names the engine the renderer was built with, whether it commits
    /// source-only or as a translated pair.
    @Test(arguments: [false, true])
    func engineNamedOnEveryRecord(translationEnabled: Bool) async {
        let objs = await renderJSONL(translationEnabled: translationEnabled) { r in
            await r.handle(.finalized(channel: .mic, seq: 0, source: "one", timing: timing, confidence: nil))
            await r.handle(.finalized(channel: .speaker, seq: 1, source: "two", timing: timing, confidence: nil))
            if translationEnabled {
                await r.handle(.translated(seq: 0, target: "一"))
            }
        }

        #expect(objs.count == 2)
        #expect(objs.map { $0["engine"] as? String } == ["test-engine", "test-engine"])
    }

    /// The transcript file gets the same records as stdout, `engine` included.
    @Test func engineNamedInTranscriptFile() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vo-renderer-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("transcript.jsonl").path
        let log = try SessionLog.open(explicitPath: path)

        let pipe = Pipe()
        let renderer = StreamRenderer(
            mode: .tty,
            engineName: "test-engine",
            sourceLang: "en-US",
            targetLang: "",
            translationEnabled: false,
            showChannelLabel: true,
            out: pipe.fileHandleForWriting,
            sinks: [log]
        )
        await renderer.handle(.finalized(channel: .mic, seq: 0, source: "logged", timing: timing, confidence: nil))
        await renderer.handle(.eof)
        await renderer.flush()
        log.close()
        try? pipe.fileHandleForWriting.close()

        let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
        try #require(lines.count == 1)
        let obj = try #require((try JSONSerialization.jsonObject(with: Data(lines[0].utf8))) as? [String: Any])
        #expect(obj["engine"] as? String == "test-engine")
        #expect(src(obj)?["text"] as? String == "logged")
    }

    /// Invariant: volatile (partial) updates never reach JSONL.
    @Test func volatileUpdatesAreNotEmitted() async {
        let objs = await renderJSONL(translationEnabled: true) { r in
            await r.handle(.volatile(channel: .mic, text: "in prog"))
            await r.handle(.finalized(channel: .mic, seq: 0, source: "final", timing: timing, confidence: nil))
            await r.handle(.translated(seq: 0, target: "確定"))
        }

        #expect(objs.count == 1)
        #expect(src(objs[0])?["text"] as? String == "final")
    }

    /// Without a target locale the renderer is transcribe-only: no `dst` key, and the
    /// chunk commits immediately (no translation gate).
    @Test func transcribeOnlyOmitsDst() async {
        let objs = await renderJSONL(translationEnabled: false, showChannelLabel: false) { r in
            await r.handle(.finalized(channel: .mic, seq: 0, source: "no translation", timing: timing, confidence: nil))
        }

        #expect(objs.count == 1)
        #expect(objs[0]["dst"] == nil)
        #expect(src(objs[0])?["text"] as? String == "no translation")
    }

    /// On EOF, a chunk whose translation never arrived is force-committed with an
    /// explicit JSON null `dst.text`.
    @Test func eofForceCommitsUntranslatedWithNullTarget() async {
        let objs = await renderJSONL(translationEnabled: true) { r in
            await r.handle(.finalized(channel: .mic, seq: 0, source: "lonely", timing: timing, confidence: nil))
        }

        #expect(objs.count == 1)
        #expect(dst(objs[0])?["lang"] as? String == "ja-JP")
        #expect(dst(objs[0])?["text"] is NSNull)
    }

    /// A chunk no translation will arrive for commits untranslated as soon as it heads
    /// the queue, before EOF, so the translated chunk behind it is not held back either.
    @Test func chunkWithoutTranslationCommitsWithoutWaitingForEOF() async throws {
        let pipe = Pipe()
        let renderer = StreamRenderer(
            mode: .jsonl,
            engineName: "test-engine",
            sourceLang: "en-US",
            targetLang: "ja-JP",
            translationEnabled: true,
            out: pipe.fileHandleForWriting
        )
        await renderer.handle(.finalized(channel: .mic, seq: 0, source: "bonjour", timing: timing, confidence: nil, srcLangOverride: "fr-FR", awaitsTranslation: false))
        await renderer.handle(.finalized(channel: .mic, seq: 1, source: "hello", timing: timing, confidence: nil))
        await renderer.handle(.translated(seq: 1, target: "こんにちは"))
        await renderer.flush()

        // No .eof, so only what committed on its own is in the pipe.
        try pipe.fileHandleForWriting.close()
        let objs = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n")
            .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        try #require(objs.count == 2)
        #expect(objs.map { $0["seq"] as? Int } == [0, 1])
        #expect(src(objs[0])?["lang"] as? String == "fr-FR")
        #expect(dst(objs[0])?["text"] is NSNull)
        #expect(dst(objs[1])?["text"] as? String == "こんにちは")
    }

    /// A chunk that waits for no translation still keeps source order behind an earlier
    /// chunk whose translation is pending.
    @Test func chunkWithoutTranslationKeepsSourceOrder() async {
        let objs = await renderJSONL(translationEnabled: true) { r in
            await r.handle(.finalized(channel: .mic, seq: 0, source: "first", timing: timing, confidence: nil))
            await r.handle(.finalized(channel: .mic, seq: 1, source: "second", timing: timing, confidence: nil, awaitsTranslation: false))
            await r.handle(.translated(seq: 0, target: "一"))
        }
        #expect(objs.map { $0["seq"] as? Int } == [0, 1])
        #expect(dst(objs[0])?["text"] as? String == "一")
        #expect(dst(objs[1])?["text"] is NSNull)
    }

    /// Audio range from the transcriber is echoed into the JSONL `audio` object.
    @Test func audioRangeIsEmitted() async {
        let objs = await renderJSONL(translationEnabled: false) { r in
            await r.handle(.finalized(channel: .speaker, seq: 0, source: "x", timing: timing, confidence: nil))
        }

        let audio = objs[0]["audio"] as? [String: Any]
        #expect(audio?["start"] as? Double == 0.124)
        #expect(audio?["end"] as? Double == 1.582)
        #expect(objs[0]["channel"] as? String == "speaker")
    }

    /// Audio offsets are serialized as a base-10 Decimal at three places, so a CMTime
    /// like 21.54s does not leak as 21.539999999999999 onto the wire.
    @Test func audioRangeSerializesWithoutFloatArtifacts() async {
        let t = ChunkTiming(timestamp: Date(timeIntervalSince1970: 1_700_000_000), audioStart: 19.32, audioEnd: 21.54)
        let lines = await renderJSONLLines(translationEnabled: false) { r in
            await r.handle(.finalized(channel: .speaker, seq: 0, source: "x", timing: t, confidence: nil))
        }

        #expect(lines.count == 1)
        #expect(lines[0].contains("\"start\":19.32"))
        #expect(lines[0].contains("\"end\":21.54"))
        #expect(!lines[0].contains("21.539999999999999"))
    }

    /// Confidence, when present, is emitted as a nested `{mean, min}` object under `src`.
    @Test func confidenceEmittedUnderSrc() async {
        let objs = await renderJSONL(translationEnabled: false) { r in
            await r.handle(.finalized(channel: .mic, seq: 0, source: "x", timing: timing, confidence: ChunkConfidence(mean: 0.73, min: 0.28)))
        }

        let conf = src(objs[0])?["confidence"] as? [String: Any]
        #expect(conf?["mean"] as? Double == 0.73)
        #expect(conf?["min"] as? Double == 0.28)
    }

    /// Confidence is serialized as a base-10 Decimal at three places, not a raw Double,
    /// so values like 0.948 do not leak as 0.94799999999999995 onto the wire.
    @Test func confidenceSerializesWithoutFloatArtifacts() async {
        let lines = await renderJSONLLines(translationEnabled: false) { r in
            await r.handle(.finalized(channel: .mic, seq: 0, source: "x", timing: timing, confidence: ChunkConfidence(mean: 0.948, min: 0.511)))
        }

        #expect(lines.count == 1)
        #expect(lines[0].contains("\"mean\":0.948"))
        #expect(lines[0].contains("\"min\":0.511"))
        #expect(!lines[0].contains("0.94799999999999995"))
    }

    /// A chunk with no per-run confidence omits the `confidence` key entirely.
    @Test func confidenceOmittedWhenNil() async {
        let objs = await renderJSONL(translationEnabled: false) { r in
            await r.handle(.finalized(channel: .mic, seq: 0, source: "x", timing: timing, confidence: nil))
        }

        #expect(src(objs[0])?["confidence"] == nil)
    }

    /// Per-chunk `srcLangOverride` takes precedence over the renderer's
    /// constructor `sourceLang`. This is how the multi-source reconciler
    /// surfaces the detected locale per utterance; without the override
    /// JSONL would always show the constructor default.
    @Test func srcLangOverrideOverridesConstructorDefault() async {
        let objs = await renderJSONL(translationEnabled: false) { r in
            await r.handle(.finalized(channel: .mic, seq: 0, source: "Bonjour", timing: timing, confidence: nil, srcLangOverride: "fr-FR", dstLangOverride: nil))
        }

        #expect(objs.count == 1)
        #expect(src(objs[0])?["lang"] as? String == "fr-FR")
    }

    /// Per-chunk `dstLangOverride` takes precedence over the renderer's
    /// constructor `targetLang`. Mirrors `srcLangOverride`; both knobs are
    /// how the bidi pipeline tells the renderer which `(src → dst)` pair the
    /// per-utterance winner belongs to.
    @Test func dstLangOverrideOverridesConstructorDefault() async {
        let objs = await renderJSONL(translationEnabled: true) { r in
            await r.handle(.finalized(channel: .mic, seq: 0, source: "Hello", timing: timing, confidence: nil, srcLangOverride: nil, dstLangOverride: "zh-CN"))
            await r.handle(.translated(seq: 0, target: "你好"))
        }

        #expect(objs.count == 1)
        #expect(dst(objs[0])?["lang"] as? String == "zh-CN")
    }

    /// Bidi scenario: a single renderer handles two utterances whose detected
    /// source / destination locales swap. Each chunk's `src.lang` and
    /// `dst.lang` reflects its own per-event overrides, not the constructor
    /// defaults, so a downstream reader sees the actual routing per chunk.
    @Test func perChunkOverridesSupportBidirectionalRouting() async {
        let objs = await renderJSONL(translationEnabled: true) { r in
            await r.handle(.finalized(channel: .mic, seq: 0, source: "Hello", timing: timing, confidence: nil, srcLangOverride: "en-US", dstLangOverride: "ja-JP"))
            await r.handle(.translated(seq: 0, target: "こんにちは"))
            await r.handle(.finalized(channel: .speaker, seq: 1, source: "元気ですか", timing: timing, confidence: nil, srcLangOverride: "ja-JP", dstLangOverride: "en-US"))
            await r.handle(.translated(seq: 1, target: "How are you"))
        }

        #expect(objs.count == 2)
        #expect(src(objs[0])?["lang"] as? String == "en-US")
        #expect(dst(objs[0])?["lang"] as? String == "ja-JP")
        #expect(src(objs[1])?["lang"] as? String == "ja-JP")
        #expect(dst(objs[1])?["lang"] as? String == "en-US")
    }

    /// When neither override is set, the renderer falls back to its
    /// constructor `sourceLang` / `targetLang`. Single-source mode relies on
    /// this fallback; spelling it out as a test guards against a future
    /// refactor that always emits the override values.
    @Test func nilOverridesFallBackToConstructorDefaults() async {
        let objs = await renderJSONL(translationEnabled: true) { r in
            await r.handle(.finalized(channel: .mic, seq: 0, source: "Hello", timing: timing, confidence: nil))
            await r.handle(.translated(seq: 0, target: "こんにちは"))
        }

        #expect(objs.count == 1)
        #expect(src(objs[0])?["lang"] as? String == "en-US")
        #expect(dst(objs[0])?["lang"] as? String == "ja-JP")
    }
}

/// Keeps the records a sink gets.
private final class RecordSink: TranscriptSink, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [String] = []
    var needsRecord: Bool { true }
    func commit(_ chunk: CommittedChunk) { if let record = chunk.record { lock.withLock { kept.append(record) } } }
    var records: [String] { lock.withLock { kept } }
}

@Suite("StreamRenderer records")
struct RendererEventTests {
    private func render(
        mode: StreamRenderer.Mode = .jsonl,
        selection: Set<EventType>,
        _ body: (StreamRenderer) async -> Void
    ) async -> (stdout: RecordingEventOutput, sink: RecordSink) {
        let output = RecordingEventOutput()
        let sink = RecordSink()
        let reporter = EventReporter(output: mode == .jsonl ? output : nil, selection: selection, gates: .none, holdsUntilSession: false, stderr: { _ in })
        let renderer = StreamRenderer(
            mode: mode,
            engineName: "test-engine",
            sourceLang: "en-US",
            targetLang: "ja-JP",
            translationEnabled: true,
            out: FileHandle(forWritingAtPath: "/dev/null")!,
            sinks: [sink],
            events: reporter
        )
        await body(renderer)
        await renderer.handle(.eof)
        await renderer.flush()
        // The renderer leaves the run's reporter to its owner.
        reporter.finish()
        return (output, sink)
    }

    @Test func aSegmentKeepsItsFieldsAndGetsTheVersionAndType() async throws {
        let (stdout, sink) = await render(selection: EventType.defaultSelection) { renderer in
            await renderer.handle(.finalized(channel: .mic, seq: 0, source: "Hello.", timing: timing, confidence: ChunkConfidence(mean: 0.948, min: 0.5)))
            await renderer.handle(.translated(seq: 0, target: "こんにちは。"))
        }
        let record = try #require(stdout.records.first)
        #expect(stdout.records.count == 1)
        #expect(record["v"] as? Int == 1)
        #expect(record["type"] as? String == "segment")
        #expect(record["seq"] as? Int == 0)
        #expect(record["engine"] as? String == "test-engine")
        #expect(record["channel"] as? String == "mic")
        #expect(record["timestamp"] as? String == formatEventTimestamp(timing.timestamp))
        #expect((record["audio"] as? [String: Any])?["start"] as? Double == 0.124)
        #expect(src(record)?["text"] as? String == "Hello.")
        #expect((src(record)?["confidence"] as? [String: Any])?["mean"] as? Double == 0.948)
        #expect(dst(record)?["text"] as? String == "こんにちは。")
        // The transcript file gets the stdout line itself.
        #expect(sink.records == stdout.lines)
    }

    @Test func theTranscriptKeepsSegmentsThatStdoutDoesNotSelect() async {
        let (stdout, sink) = await render(selection: [.level]) { renderer in
            await renderer.handle(.finalized(channel: .mic, seq: 0, source: "Hello.", timing: timing, confidence: nil))
        }
        #expect(stdout.lines.isEmpty)
        #expect(sink.records.count == 1)
        #expect(sink.records.first?.contains("\"type\":\"segment\"") == true)
    }

    @Test func aPartialIsARecordOnlyWhenSelected() async {
        let preview = { (renderer: StreamRenderer) async in
            await renderer.handle(.volatile(channel: .speaker, text: "hel"))
        }
        let unselected = await render(selection: EventType.defaultSelection, preview)
        #expect(unselected.stdout.lines.isEmpty)
        let selected = await render(selection: [.partial], preview)
        #expect(selected.stdout.types == ["partial"])
        #expect(selected.stdout.records.first?["text"] as? String == "hel")
        #expect(selected.stdout.records.first?["channel"] as? String == "speaker")
        #expect(selected.sink.records.isEmpty)
    }

    @Test func flushDoesNotWaitForAStalledReaderOfTheRunsReporter() async throws {
        let output = RecordingEventOutput(blocked: true)
        let reporter = EventReporter(output: output, gates: .none, holdsUntilSession: false, stderr: { _ in })
        let renderer = StreamRenderer(
            mode: .jsonl, engineName: "test-engine", sourceLang: "en-US", targetLang: "",
            translationEnabled: false, out: FileHandle(forWritingAtPath: "/dev/null")!, events: reporter
        )
        await renderer.handle(.finalized(channel: .mic, seq: 0, source: "Hello.", timing: timing, confidence: nil))
        final class Done: @unchecked Sendable {
            let lock = NSLock()
            var value = false
        }
        let done = Done()
        let flushed = Task.detached {
            await renderer.flush()
            done.lock.withLock { done.value = true }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while !done.lock.withLock({ done.value }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let flushedInTime = done.lock.withLock { done.value }
        #expect(reporter.finish(timeout: .milliseconds(10)) == false)
        // Unblocked either way, so a flush that waits for the reader still ends.
        output.unblock()
        await flushed.value
        #expect(flushedInTime)
        #expect(reporter.finish(timeout: .seconds(5)))
    }

    @Test func theTTYViewWritesNoRecord() async {
        let (stdout, sink) = await render(mode: .tty, selection: Set(EventType.allCases)) { renderer in
            await renderer.handle(.volatile(channel: .mic, text: "hel"))
            await renderer.handle(.finalized(channel: .mic, seq: 0, source: "Hello.", timing: timing, confidence: nil))
        }
        #expect(stdout.lines.isEmpty)
        #expect(sink.records.count == 1)
    }
}

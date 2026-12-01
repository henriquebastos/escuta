import Foundation
@preconcurrency import AVFoundation
import Speech

/// Transcription engine over Apple's on-device SpeechAnalyzer + SpeechTranscriber.
///
/// With more than one source locale, every channel runs one SpeechTranscriber per
/// locale on the same audio, and `ChunkReconciler` picks one winner per utterance
/// (see ChunkReconciler for the algorithm). The winner's locale becomes the segment's
/// `lang`, so the pipeline routes it to that locale's translation pair.
struct AppleEngine: TranscriptionEngine {
    static let optionSchema: [EngineOptionSpec] = []
    let sourceLocales: [Locale]
    let name = EngineKind.apple.rawValue

    /// Resolve the speech model for every source locale before any channel starts. The
    /// asset can be fetched headlessly, so a first run downloads it with one progress
    /// line per locale rather than failing.
    func prepare() async throws {
        for locale in sourceLocales {
            try await ensureSpeechAsset(locale: locale)
        }
    }

    /// The check `ensureSpeechAsset` makes before it downloads. The input format is
    /// asked for only after `prepare()`, so the pipeline queues capture in the device
    /// format until then.
    func preparesWithoutDownload() async -> Bool {
        let installed = Set(await SpeechTranscriber.installedLocales.map { $0.identifier(.bcp47) })
        return sourceLocales.allSatisfy { installed.contains($0.identifier(.bcp47)) }
    }

    func inputFormat() async throws -> AVAudioFormat {
        try await bestAvailableAudioFormat(for: sourceLocales.map { makeTranscriber(for: $0) })
    }

    func transcribe(channel: AudioChannel, input: PCMInput) -> AsyncThrowingStream<EngineEvent, Error> {
        AsyncThrowingStream { events in
            let session = Task {
                do {
                    try await runSession(input: input, events: events)
                    events.finish()
                } catch {
                    events.finish(throwing: error)
                }
            }
            events.onTermination = { _ in session.cancel() }
        }
    }

    // MARK: - Session

    /// Per source-locale stack: one transcriber + analyzer + analyzer input. The channel's
    /// PCM fans out to every entry's `input`; the transcribers run independently and their
    /// finalized chunks meet at the `ChunkReconciler`.
    private struct LocaleStack {
        let locale: Locale
        let transcriber: SpeechTranscriber
        let analyzer: SpeechAnalyzer
        let input: AudioInputBuffer<AnalyzerInput>
    }

    private func runSession(
        input: PCMInput,
        events: AsyncThrowingStream<EngineEvent, Error>.Continuation
    ) async throws {
        // With a single locale this collapses to one entry and the ChunkReconciler
        // fast-paths straight through, so the auto-detect machinery costs nothing then.
        // Each analyzer input takes the bound of the channel input, so file mode stays
        // paced end to end by the slowest analyzer and live mode never blocks the fan-out.
        let stacks: [LocaleStack] = sourceLocales.map { locale in
            let transcriber = makeTranscriber(for: locale)
            return LocaleStack(
                locale: locale,
                transcriber: transcriber,
                analyzer: SpeechAnalyzer(modules: [transcriber]),
                input: AudioInputBuffer<AnalyzerInput>(capacity: input.capacity)
            )
        }
        let format = try await bestAvailableAudioFormat(for: stacks.map { $0.transcriber })

        // Warm each model / ANE concurrently across locales, so the first finalized chunk
        // comes back in ~1.45 s instead of ~2.2 s and adding source locales does not
        // multiply startup latency by ANE compile time. The pipeline started capture
        // before calling transcribe, so speech during this window queues in `input`.
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for stack in stacks {
                    group.addTask {
                        try await stack.analyzer.prepareToAnalyze(in: format)
                        try await stack.analyzer.start(inputSequence: stack.input)
                    }
                }
                try await group.waitForAll()
            }
        } catch {
            for stack in stacks { await stack.input.finish() }
            throw error
        }
        events.yield(.ready)

        let volatileGate = VolatileGate(nLocales: stacks.count, events: events)

        // Picks one winner per utterance across locales and nudges the VolatileGate's
        // sticky preference toward it, so the next utterance's live region defaults to
        // the same language unless a competing locale clearly outscores it.
        let reconciler = ChunkReconciler(nLocales: stacks.count) { winner in
            let lang = winner.locale.identifier(.bcp47)
            events.yield(.finalized(TranscriptSegment(
                text: winner.text,
                start: winner.audioStart,
                end: winner.audioEnd,
                lang: lang,
                confidence: winner.confidence
            )))
            await volatileGate.setStickyWinner(lang)
        }

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for stack in stacks {
                    group.addTask {
                        try await drainResults(
                            transcriber: stack.transcriber,
                            locale: stack.locale,
                            reconciler: reconciler,
                            volatileGate: volatileGate
                        )
                    }
                }
                group.addTask {
                    try await feedThenFinish(input: input, stacks: stacks)
                }
                try await group.waitForAll()
            }
        } catch {
            for stack in stacks { await stack.input.finish() }
            // Emit pending reconciler winners before the stream fails, so the pipeline
            // still renders and translates them ahead of the error.
            await reconciler.finish()
            throw error
        }
        await reconciler.finish()
    }

    /// Fan the channel's PCM out to every locale's analyzer and, once `input` ends,
    /// finish each analysis session. The end of an analyzer's input sequence does not
    /// end its session, so without the explicit finish the results streams never close;
    /// it also finalizes the trailing utterance, which would otherwise stay volatile and
    /// never reach the output.
    private func feedThenFinish(input: PCMInput, stacks: [LocaleStack]) async throws {
        await withTaskCancellationHandler {
            for await chunk in input {
                if Task.isCancelled { break }
                // Each analyzer needs its own AnalyzerInput so they iterate the same PCM
                // buffer independently.
                for stack in stacks { await stack.input.send(AnalyzerInput(buffer: chunk.buffer)) }
            }
        } onCancel: {
            // When a drain throws, the group cancels this child and then waits for it.
            // A fan-out parked in a full analyzer input's `send`, or on a live input that
            // may never end, only wakes on finish(), so close both here or the group
            // waits forever.
            Task {
                await input.finish()
                for stack in stacks { await stack.input.finish() }
            }
        }
        for stack in stacks { await stack.input.finish() }
        try Task.checkCancellation()
        for stack in stacks {
            try await stack.analyzer.finalizeAndFinishThroughEndOfInput()
        }
    }

    /// Drain one transcriber's result stream. Volatile previews go through the
    /// per-channel `VolatileGate` (which arbitrates between locales so the live
    /// region does not flicker); finalized chunks become candidates fed to the
    /// per-channel `ChunkReconciler`, which picks one winner per utterance across
    /// every source-locale transcriber sharing the channel.
    private func drainResults(
        transcriber: SpeechTranscriber,
        locale: Locale,
        reconciler: ChunkReconciler,
        volatileGate: VolatileGate
    ) async throws {
        for try await result in transcriber.results {
            // SpeechTranscriber emits every chunk after the first with a leading
            // space (stream-concatenation artifact). Trim so TTY columns stay
            // aligned and the space doesn't leak into JSONL or translation input.
            let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            if result.isFinal {
                // Whitespace-only finals carry no content; skip them so they
                // don't burn a seq or emit blank lines.
                guard !text.isEmpty else { continue }
                // The pipeline has already aligned this channel's input timeline to
                // the shared session axis (silence padding at the start and across
                // rebinds), so the range is the offset directly. A CMTime can be valid
                // yet infinite/indefinite (open-ended ranges); its `.seconds` is then
                // non-finite. Leave the offset nil in that case so `audio` is omitted
                // rather than backfilled with an approximation, mirroring how a nil
                // confidence is dropped rather than zero-filled. A consumer that needs
                // a timecode for every chunk (e.g. an SRT writer) reconstructs the
                // missing one from `timestamp` and neighbours.
                func sessionSeconds(_ t: CMTime) -> Double? {
                    guard t.isValid else { return nil }
                    let s = t.seconds
                    return s.isFinite ? s : nil
                }
                await reconciler.receive(ChunkReconciler.Candidate(
                    locale: locale,
                    text: text,
                    audioStart: sessionSeconds(result.range.start),
                    audioEnd: sessionSeconds(result.range.end),
                    confidence: aggregateConfidence(result.text)
                ))
            } else {
                // Volatile partials may not always carry transcriptionConfidence
                // (the attribute is requested but Apple does not guarantee per-run
                // values mid-recognition); a nil aggregate falls back to mean 0 so
                // the gate at worst degrades to "first arrival wins" without
                // crashing the leaderboard comparison. Skip the aggregation
                // entirely in single-source mode where the gate ignores the value
                // (volatile partials are a ~50/sec hot path on live capture).
                let mean: Double = volatileGate.nLocales > 1
                    ? (aggregateConfidence(result.text)?.mean ?? 0)
                    : 0
                await volatileGate.update(locale: locale, text: text, mean: mean)
            }
        }
    }

    // MARK: - Helpers

    private func makeTranscriber(for locale: Locale) -> SpeechTranscriber {
        // `.fastResults` biases the transcriber toward a shorter context window so
        // both volatile and finalized chunks arrive with lower latency. Apple
        // documents an accuracy trade-off but it is acceptable here: the live
        // region is a preview that gets replaced by the finalized line, and the
        // finalized line still benefits from the lower latency. This pair of
        // options (volatileResults + fastResults) is what
        // `SpeechTranscriber.Preset.timeIndexedProgressiveTranscription` would
        // give us; we spell it out explicitly to keep the trade-off readable.
        // Request per-run transcription confidence alongside the time range. It is
        // aggregated per chunk (mean + min) and emitted under `src.confidence`. Note
        // the value is acoustic per-character confidence, not word correctness, but
        // for multi-source auto-detect mode the mean is also the primary signal
        // ChunkReconciler uses to pick a winner across locales.
        SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange, .transcriptionConfidence]
        )
    }

    private func bestAvailableAudioFormat(for transcribers: [SpeechTranscriber]) async throws -> AVAudioFormat {
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: transcribers) else {
            throw VoError.noCompatibleAudioFormat
        }
        return format
    }

    private func ensureSpeechAsset(locale: Locale) async throws {
        let supportedIDs = (await SpeechTranscriber.supportedLocales).map { $0.identifier(.bcp47) }
        let isSupported = supportedIDs.contains(locale.identifier(.bcp47))
        guard isSupported else {
            throw VoError.unsupportedSpeechLocale(locale, supported: supportedIDs)
        }

        let installed = await SpeechTranscriber.installedLocales
        let isInstalled = installed.contains { $0.identifier(.bcp47) == locale.identifier(.bcp47) }
        guard !isInstalled else { return }

        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange]
        )
        guard let req = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else { return }
        // Unlike the Translation framework, the speech asset downloads headlessly.
        // Announce it only once a real request exists, so the first run's blocking
        // wait doesn't look like a hang without claiming a download that isn't happening.
        emitProgress("Downloading speech model for \(locale.identifier(.bcp47))… (first run only)")
        try await req.downloadAndInstall()
    }
}

/// Per-channel reconciler for the multi-source (auto-detect) pipeline. Each enabled
/// source locale runs its own SpeechTranscriber on the same audio. They independently
/// segment by their own VAD, so the same utterance arrives as N (slightly offset)
/// finalized chunks. The reconciler matches them by `audio.range` overlap and emits
/// exactly one winner per utterance to the engine's event stream.
///
/// Matching: a candidate joins an existing pending region when
///   overlap(region, candidate) / min(region.length, candidate.length) > 0.5
/// (the shorter side must be majority-covered). The pending region's union expands
/// to include the new candidate so subsequent candidates can still match.
///
/// Emission: a region fires when either
///   - all N source locales have contributed a candidate, or
///   - 300 ms has elapsed since the first candidate for that region arrived
/// The winner is the candidate with the highest `confidence.mean`. A candidate that
/// arrives after its region already fired is dropped via the `recentlyEmitted` audio
/// range list so the same utterance never emits twice. We prune that list by audio
/// range (not wall clock) because a slow-language transcriber can lag the fast one
/// by seconds on long utterances; a wall-clock TTL would expire too early and let
/// the laggard double-emit. Since each transcriber moves monotonically forward on
/// the session timeline, an emitted region with `unionEnd <= incoming.audioStart`
/// can never overlap a future chunk and is safe to drop.
///
/// `nLocales == 1` is the legacy single-source mode; the reconciler short-circuits
/// straight to `onEmit` with no buffering or timer, so output latency is unchanged.
actor ChunkReconciler {
    struct Candidate: Sendable {
        let locale: Locale
        let text: String
        /// Offsets on the channel's input timeline; nil when the transcriber range was
        /// invalid or non-finite.
        let audioStart: Double?
        let audioEnd: Double?
        let confidence: ChunkConfidence?
    }

    private struct PendingRegion {
        let id: UUID
        var unionStart: Double
        var unionEnd: Double
        var candidates: [String: Candidate]   // locale.identifier(.bcp47) -> candidate
        var timeoutTask: Task<Void, Never>?
    }

    private struct EmittedRegion {
        let unionStart: Double
        let unionEnd: Double
    }

    private let nLocales: Int
    private let timeoutSeconds: Double
    private let onEmit: @Sendable (Candidate) async -> Void
    private var pendings: [PendingRegion] = []
    /// Audio-range regions that have already been emitted. A late-arriving candidate
    /// that overlaps one of these is dropped to prevent double output. Pruned by
    /// audio range (see `recentlyEmittedPruneBoundary`), not wall clock, so a slow
    /// transcriber that lags the fast one by seconds still hits this guard.
    private var recentlyEmitted: [EmittedRegion] = []
    /// Defensive cap on `recentlyEmitted`. The boundary-based prune only advances
    /// once every locale has contributed a valid-timing chunk, so a misconfigured
    /// bidi run where one of the configured locales is never actually spoken
    /// (transcriber never finalizes anything usable) would otherwise let the list
    /// grow without bound. On overflow we sort and drop the oldest entries by
    /// `unionEnd`; a very-late candidate for one of those dropped utterances could
    /// then double-emit, but the user has long since moved past it. ~1024 entries
    /// at ~6 utterances/minute is roughly three hours of normal speech before the
    /// cap kicks in, which means well-configured runs never hit it.
    private let recentlyEmittedCap = 1024
    /// Latest `audioStart` observed per locale (BCP-47 identifier → max start).
    /// Pruning recentlyEmitted by the *current* candidate's start was unsafe in
    /// multi-source mode: a faster transcriber could advance far enough that
    /// already-emitted regions were dropped before the slower locale caught up,
    /// letting its late candidate for an earlier utterance create a fresh region
    /// and double-emit. Tracking per-locale progress lets us drop a region only
    /// after every locale has moved past it.
    private var lastSeenStart: [String: Double] = [:]
    private var finished = false

    init(
        nLocales: Int,
        timeoutSeconds: Double = 0.3,
        onEmit: @escaping @Sendable (Candidate) async -> Void
    ) {
        precondition(nLocales >= 1)
        self.nLocales = nLocales
        self.timeoutSeconds = timeoutSeconds
        self.onEmit = onEmit
    }

    /// Submit a finalized candidate from one source-locale transcriber. The actor
    /// decides whether it merges into an existing pending region, opens a new one,
    /// or short-circuits straight to emission (n=1 or invalid timing).
    func receive(_ candidate: Candidate) async {
        if finished { return }

        // Single-source: nothing to reconcile, emit synchronously.
        if nLocales == 1 {
            await onEmit(candidate)
            return
        }

        guard let start = candidate.audioStart,
              let end = candidate.audioEnd,
              end > start else {
            // No timing → can't overlap-match, so this candidate also can't ride
            // the recentlyEmitted dedup. Emitting it anyway would let the same
            // utterance double-emit if another locale produced a valid range for
            // it. SpeechTranscriber returns invalid / open-ended ranges only on
            // degenerate inputs in practice, so dropping the candidate is the
            // right tradeoff for the multi-source "never emits twice" guarantee.
            return
        }

        // Track the locale's latest start, then prune recentlyEmitted only past
        // the slowest locale's progress (`recentlyEmittedPruneBoundary`). A
        // per-candidate boundary would drop entries before a lagging locale's
        // late candidate could match them, letting the late candidate form a
        // fresh region and double-emit.
        let locKey = candidate.locale.identifier(.bcp47)
        lastSeenStart[locKey] = Swift.max(lastSeenStart[locKey] ?? 0, start)
        let bound = recentlyEmittedPruneBoundary()
        recentlyEmitted.removeAll { $0.unionEnd <= bound }

        // A candidate overlapping a recently-emitted region was already represented
        // by an earlier winner; drop to prevent double output.
        if recentlyEmitted.contains(where: { overlaps(aStart: $0.unionStart, aEnd: $0.unionEnd, bStart: start, bEnd: end) }) {
            return
        }

        let overlappingIdxs = pendings.indices.filter { i in
            overlaps(aStart: pendings[i].unionStart, aEnd: pendings[i].unionEnd, bStart: start, bEnd: end)
        }

        if let primary = overlappingIdxs.first {
            // Fold every other overlapping pending into the primary. A bridging
            // candidate that spans two near-adjacent regions (each opened earlier
            // by a different locale that did not yet overlap) would otherwise
            // leave the secondary regions stranded; their timers fire later and
            // are dropped by the emitWinner check, taking any high-confidence
            // candidates they held down with them. Merging here keeps the best
            // candidate per locale across all overlapping regions.
            for j in overlappingIdxs.dropFirst().reversed() {
                let other = pendings[j]
                other.timeoutTask?.cancel()
                for (key, c) in other.candidates {
                    if let existing = pendings[primary].candidates[key] {
                        if (c.confidence?.mean ?? 0) > (existing.confidence?.mean ?? 0) {
                            pendings[primary].candidates[key] = c
                        }
                    } else {
                        pendings[primary].candidates[key] = c
                    }
                }
                pendings[primary].unionStart = Swift.min(pendings[primary].unionStart, other.unionStart)
                pendings[primary].unionEnd = Swift.max(pendings[primary].unionEnd, other.unionEnd)
                pendings.remove(at: j)
            }

            // Same locale arriving twice (e.g. two short fragments from one transcriber
            // overlapping one chunk from the other) keeps the higher-mean one. The
            // alternative — replacing unconditionally — would discard a high-confidence
            // first fragment in favour of a noisy continuation.
            let key = candidate.locale.identifier(.bcp47)
            if let existing = pendings[primary].candidates[key] {
                let existingMean = existing.confidence?.mean ?? 0
                let newMean = candidate.confidence?.mean ?? 0
                if newMean > existingMean {
                    pendings[primary].candidates[key] = candidate
                }
            } else {
                pendings[primary].candidates[key] = candidate
            }
            pendings[primary].unionStart = Swift.min(pendings[primary].unionStart, start)
            pendings[primary].unionEnd = Swift.max(pendings[primary].unionEnd, end)

            if pendings[primary].candidates.count >= nLocales {
                let region = pendings.remove(at: primary)
                region.timeoutTask?.cancel()
                await emitWinner(from: region)
            }
        } else {
            // First candidate for a new region. Schedule a one-shot timeout.
            let id = UUID()
            var region = PendingRegion(
                id: id,
                unionStart: start,
                unionEnd: end,
                candidates: [candidate.locale.identifier(.bcp47): candidate],
                timeoutTask: nil
            )
            let timeoutSeconds = self.timeoutSeconds
            region.timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                if Task.isCancelled { return }
                await self?.fireTimeout(id: id)
            }
            pendings.append(region)
        }
    }

    /// Cancel all timers and emit whatever has been collected so far. Called by the
    /// channel teardown path so a pending region never strands its candidate after
    /// the transcribers have finished.
    func finish() async {
        if finished { return }
        finished = true
        let remaining = pendings
        pendings.removeAll()
        for region in remaining {
            region.timeoutTask?.cancel()
            await emitWinner(from: region)
        }
    }

    // MARK: - Internals

    private func fireTimeout(id: UUID) async {
        if finished { return }
        guard let idx = pendings.firstIndex(where: { $0.id == id }) else { return }
        let region = pendings.remove(at: idx)
        await emitWinner(from: region)
    }

    private func emitWinner(from region: PendingRegion) async {
        // Skip if this region's audio range was already represented by an earlier
        // emission. The receive-time check only protects against late-arriving
        // candidates; two pendings can each survive `receive` (non-overlapping at
        // creation) and then have one expand via a bridging candidate to absorb
        // the other's range before the laggard's timer fires. Without this second
        // check the laggard would double-emit. Use the same per-locale safe
        // boundary as receive so a slow transcriber's late candidate still finds
        // its earlier region in recentlyEmitted instead of being treated as new.
        let bound = recentlyEmittedPruneBoundary()
        recentlyEmitted.removeAll { $0.unionEnd <= bound }
        if recentlyEmitted.contains(where: { overlaps(aStart: $0.unionStart, aEnd: $0.unionEnd, bStart: region.unionStart, bEnd: region.unionEnd) }) {
            return
        }

        guard let winner = region.candidates.values.max(by: {
            ($0.confidence?.mean ?? 0) < ($1.confidence?.mean ?? 0)
        }) else { return }

        // Remember this emission so a stray late candidate for the same utterance
        // is dropped instead of creating a new region.
        recentlyEmitted.append(EmittedRegion(
            unionStart: region.unionStart,
            unionEnd: region.unionEnd
        ))
        // Apply the defensive cap. In a healthy run the boundary prune above
        // already keeps recentlyEmitted small, so this overflow path stays
        // dormant; only triggers in misconfigured bidi where one locale never
        // contributes a valid-timing finalized chunk.
        if recentlyEmitted.count > recentlyEmittedCap {
            recentlyEmitted.sort { $0.unionEnd < $1.unionEnd }
            recentlyEmitted.removeFirst(recentlyEmitted.count - recentlyEmittedCap)
        }

        await onEmit(winner)
    }

    /// Safe boundary for pruning `recentlyEmitted`. Returns the smallest
    /// `audioStart` any locale has reported so far; an emitted region with
    /// `unionEnd <= boundary` can no longer overlap any future candidate from
    /// any locale (each transcriber moves monotonically forward), so it is safe
    /// to drop. Returns 0 until every locale has contributed at least one
    /// valid-timing candidate, because a locale we have not seen yet might
    /// still send a chunk for an earlier audio range.
    private func recentlyEmittedPruneBoundary() -> Double {
        guard lastSeenStart.count >= nLocales else { return 0 }
        return lastSeenStart.values.min() ?? 0
    }

    private func overlaps(aStart: Double, aEnd: Double, bStart: Double, bEnd: Double) -> Bool {
        let ovStart = Swift.max(aStart, bStart)
        let ovEnd = Swift.min(aEnd, bEnd)
        let ov = ovEnd - ovStart
        guard ov > 0 else { return false }
        let aLen = aEnd - aStart
        let bLen = bEnd - bStart
        let shorter = Swift.min(aLen, bLen)
        guard shorter > 0 else { return false }
        return ov / shorter > 0.5
    }
}

/// Per-channel hybrid leaderboard for partial (volatile) transcripts in multi-source
/// mode. Each locale's transcriber yields its own stream of partial fragments while
/// it is still recognizing; without arbitration the renderer's per-channel live
/// region would flip between locales mid-utterance and read as flicker. The gate
/// sits between `drainResults` and the engine's event stream and decides which
/// fragment to show:
///
///   1. **Sticky winner**: prefer the locale that won the most recent finalized
///      utterance on this channel. Speech tends to stay in one language for
///      several utterances in a row, so this stays stable across them.
///   2. **Override**: if another locale's latest volatile mean confidence beats
///      the sticky winner's by `overrideThreshold` (default 0.15), switch to it.
///      This catches a real language switch without flipping on close scores.
///   3. **Staleness**: drop scores older than `staleThreshold` so a transcriber
///      that went quiet does not strand the live region with old text.
///
/// `nLocales == 1` short-circuits straight to the event stream so single-source mode
/// keeps its existing zero-overhead path.
actor VolatileGate {
    private struct Score {
        let text: String
        let mean: Double
        let receivedAt: Date
    }
    private let events: AsyncThrowingStream<EngineEvent, Error>.Continuation
    /// Exposed as nonisolated so callers can skip work (e.g. aggregateConfidence)
    /// when the gate is going to ignore it. `nLocales` is immutable after init.
    nonisolated let nLocales: Int
    private let overrideThreshold: Double
    private let staleThreshold: TimeInterval
    private var scores: [String: Score] = [:]
    private var sticky: String?

    init(
        nLocales: Int,
        events: AsyncThrowingStream<EngineEvent, Error>.Continuation,
        overrideThreshold: Double = 0.15,
        staleThreshold: TimeInterval = 1.0
    ) {
        self.events = events
        self.nLocales = nLocales
        self.overrideThreshold = overrideThreshold
        self.staleThreshold = staleThreshold
    }

    /// Record a partial fragment from one source locale and forward the currently
    /// preferred fragment (per the sticky / override / staleness rules above) as a
    /// volatile event for the channel's live region.
    func update(locale: Locale, text: String, mean: Double) {
        if nLocales == 1 {
            events.yield(.volatile(text: text))
            return
        }
        let key = locale.identifier(.bcp47)
        let now = Date()
        scores[key] = Score(text: text, mean: mean, receivedAt: now)
        // Rebuild the table rather than mutate-while-iterating; Swift's Dictionary
        // traps with "Dictionary mutated while being enumerated" if we both walk
        // and remove from the same instance, and this runs on every volatile
        // partial in multi-locale mode (hot path).
        scores = scores.filter { _, v in now.timeIntervalSince(v.receivedAt) <= staleThreshold }
        guard let chosen = pickLeader() else { return }
        events.yield(.volatile(text: chosen.text))
    }

    /// Record which locale won the latest finalized utterance. Called from the
    /// reconciler's emit path so the next utterance's sticky preference matches
    /// the speaker's most recently confirmed language.
    func setStickyWinner(_ locale: String) {
        sticky = locale
        // Drop the accumulated leaderboard so the next utterance starts on a
        // clean slate; the sticky alone seeds the next decision until new
        // volatiles populate the table.
        scores.removeAll()
    }

    private func pickLeader() -> Score? {
        if let sticky, let stickyScore = scores[sticky] {
            let bestOther = scores
                .filter { $0.key != sticky }
                .values
                .max(by: { $0.mean < $1.mean })
            if let bestOther, bestOther.mean - stickyScore.mean > overrideThreshold {
                return bestOther
            }
            return stickyScore
        }
        // No sticky yet, or the sticky's most recent score aged out of the
        // table; pick by raw mean among whatever is current.
        return scores.values.max(by: { $0.mean < $1.mean })
    }
}

/// Aggregate a finalized chunk's per-run `transcriptionConfidence` into a
/// length-weighted mean and the minimum run value, rounded to three decimals.
/// Returns nil when no run carried a confidence value. Runs split per character for
/// CJK text, so weighting by run length keeps multi-character (e.g. English word)
/// runs from being under-counted relative to single-character ones.
private func aggregateConfidence(_ text: AttributedString) -> ChunkConfidence? {
    var weightedSum = 0.0
    var weight = 0
    var lowest = Double.greatestFiniteMagnitude
    for run in text.runs {
        guard let c = run.transcriptionConfidence else { continue }
        let n = text[run.range].characters.count
        weightedSum += c * Double(n)
        weight += n
        lowest = Swift.min(lowest, c)
    }
    guard weight > 0 else { return nil }
    let round3 = { (x: Double) in (x * 1000).rounded() / 1000 }
    return ChunkConfidence(mean: round3(weightedSum / Double(weight)), min: round3(lowest))
}

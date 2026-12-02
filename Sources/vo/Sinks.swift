import Foundation

// The sink kind. The renderer commits chunks in strict source order and passes each
// one to every sink. The terminal view (TTY or JSONL on stdout) stays in the renderer,
// because the TTY live region and the committed lines share one screen.

/// One chunk as the ordered commit releases it.
struct CommittedChunk: Sendable {
    let seq: Int
    let channel: AudioChannel
    let timestamp: Date
    let source: String
    /// The translation. Nil when translation is off or none arrived.
    let target: String?
    /// The JSONL record, the line stdout gets in JSONL mode. Nil when neither stdout
    /// nor any sink reads it, so it is not serialized for nothing.
    let record: String?
}

/// Receives every committed chunk, in commit order.
protocol TranscriptSink: Sendable {
    /// True when the sink reads `CommittedChunk.record`.
    var needsRecord: Bool { get }
    /// Called on the renderer's actor in commit order, so it must not block.
    func commit(_ chunk: CommittedChunk)
    /// Wait until every chunk committed so far is written.
    func flush() async
}

extension TranscriptSink {
    func flush() async {}
}

/// The transcript file gets the same JSONL records as stdout.
extension SessionLog: TranscriptSink {
    var needsRecord: Bool { true }

    func commit(_ chunk: CommittedChunk) {
        if let record = chunk.record { append(record) }
    }
}

/// Feeds the rolling summary. The summarizer is an actor, so each append runs as a task
/// chained after the previous one, which keeps the commit order.
final class SummarizerSink: TranscriptSink, @unchecked Sendable {
    let summarizer: Summarizer
    private let lock = NSLock()
    private var appendTask: Task<Void, Never>?

    init(summarizer: Summarizer) {
        self.summarizer = summarizer
    }

    var needsRecord: Bool { false }

    func commit(_ chunk: CommittedChunk) {
        let line = Summarizer.TranscriptLine(
            timestamp: StreamRenderer.ttyTime.string(from: chunk.timestamp),
            channel: chunk.channel.rawValue,
            text: summaryText(source: chunk.source, target: chunk.target)
        )
        let summarizer = summarizer
        lock.withLock {
            appendTask = Task { [previous = appendTask] in
                _ = await previous?.result
                await summarizer.append(line)
            }
        }
    }

    func flush() async {
        _ = await lock.withLock { appendTask }?.result
    }
}

/// The text the summary reads for a chunk, with the translation in parentheses when it
/// says something the source does not.
func summaryText(source: String, target: String?) -> String {
    if let target, !target.isEmpty && target != source {
        return "\(source) (\(target))"
    }
    return source
}

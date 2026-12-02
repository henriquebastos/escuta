import Darwin
import Foundation

/// Where the transcript prompts (save, overwrite) read the answer. With `--input -`
/// stdin carries the audio, so they read the controlling terminal instead.
struct PromptInput: Sendable {
    let isTerminal: Bool
    let readLine: @Sendable () -> String?

    static var standardInput: PromptInput {
        PromptInput(isTerminal: isatty(STDIN_FILENO) != 0, readLine: { Swift.readLine() })
    }

    /// No terminal to ask. Every prompt is skipped.
    static let unavailable = PromptInput(isTerminal: false, readLine: { nil })

    /// `/dev/tty`, or `unavailable` when the process has no controlling terminal.
    static func controllingTerminal() -> PromptInput {
        let fd = open("/dev/tty", O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return .unavailable }
        return PromptInput(fileDescriptor: fd)
    }

    /// Reads one byte at a time, so nothing after the answer's newline is consumed.
    init(fileDescriptor fd: Int32) {
        isTerminal = isatty(fd) != 0
        readLine = { readPromptLine(fileDescriptor: fd) }
    }

    init(isTerminal: Bool, readLine: @escaping @Sendable () -> String?) {
        self.isTerminal = isTerminal
        self.readLine = readLine
    }

    /// The prompts for a run. `stdinCarriesAudio` is `--input -`.
    static func forRun(stdinCarriesAudio: Bool) -> PromptInput {
        stdinCarriesAudio ? controllingTerminal() : standardInput
    }
}

/// One line without its newline, or nil at end of input before any byte.
func readPromptLine(fileDescriptor fd: Int32) -> String? {
    var bytes: [UInt8] = []
    var byte: UInt8 = 0
    while true {
        let n = read(fd, &byte, 1)
        if n < 0, errno == EINTR { continue }
        guard n == 1 else { break }
        if byte == UInt8(ascii: "\n") { return String(decoding: bytes, as: UTF8.self) }
        bytes.append(byte)
    }
    return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
}

/// What a run without `--transcript` does with its temp transcript at exit.
enum TranscriptSavePolicy: Equatable {
    /// No temp transcript. Stdout is not a terminal, the summary view holds it, or no
    /// terminal can answer the save prompt while stdin carries no audio (as before
    /// `--input -`, when stdin is not a terminal).
    case none
    /// Ask where to save it.
    case ask
    /// Keep it and give its path on stderr. With `--input -` and no terminal to ask,
    /// discarding it would lose the run's transcript without a word.
    case keep
}

/// `canPrompt` is `canPromptForLog` of the run's prompt input.
func transcriptSavePolicy(
    isTTY: Bool,
    isSummaryView: Bool,
    canPrompt: Bool,
    stdinCarriesAudio: Bool
) -> TranscriptSavePolicy {
    guard isTTY, !isSummaryView else { return .none }
    if canPrompt { return .ask }
    return stdinCarriesAudio ? .keep : .none
}

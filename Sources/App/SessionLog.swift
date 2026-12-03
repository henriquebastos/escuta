import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Streaming JSONL log file used to persist a session without buffering events in memory.
///
/// Two modes:
///   - **Explicit**: `--transcript <path>` was given. We open that path directly and stream into it.
///     No temp file, no rename, no discard.
///   - **Temp**: opens a file under TMPDIR. At shutdown, the temp file is either moved to a
///     user-chosen path (via prompt) or removed.
final class SessionLog: @unchecked Sendable {
    /// Current path of the open file. For temp mode this is the temp location; for explicit
    /// mode it is the user-supplied destination.
    let path: String
    /// Path used as the default in the interactive prompt. Same as `path` for explicit mode.
    let suggestedPath: String
    /// `true` when `--transcript` was given. Explicit mode skips the prompt and bypasses the
    /// temp machinery entirely (no temp file ever exists).
    let isExplicit: Bool
    /// Set when `resolveSessionLog` has intentionally kept the temp file in place (e.g. the
    /// chosen move target failed and we surfaced its temp path to the user). The cleanup
    /// `defer` in `Listen.swift` checks this so the safety-net discard does not destroy the
    /// very recovery file we just promised to preserve.
    fileprivate(set) var preservedForRecovery: Bool = false
    /// Where the transcript is once resolved, for the `end` record. Nil while it is
    /// unresolved, and when it was discarded.
    fileprivate(set) var finalPath: String?

    private let fileHandle: FileHandle
    private var hasContent: Bool = false
    private var isClosed: Bool = false
    private let lock = NSLock()

    private init(path: String, suggestedPath: String, isExplicit: Bool, fileHandle: FileHandle) {
        self.path = path
        self.suggestedPath = suggestedPath
        self.isExplicit = isExplicit
        self.fileHandle = fileHandle
    }

    /// Open the session log. If `explicitPath` is non-nil we write directly there; otherwise
    /// a temp file is created and cleaned up by `resolveSessionLog` on exit.
    ///
    /// A directory target, or an existing file the user (in TTY mode) declines to
    /// overwrite, throws, so the run ends with an `error` and an `end` record.
    /// `question` is where the overwrite question goes, nil when nobody can answer it.
    static func open(explicitPath: String?, prompt: PromptInput = .standardInput, question: PromptQuestionOutput? = nil) throws -> SessionLog {
        let stamp = filenameStamp(Date())

        if let explicitPath {
            let resolved = (explicitPath as NSString).expandingTildeInPath
            // Treat each failure mode as a distinct early-exit path so the message
            // the user sees matches what actually went wrong — previously a directory
            // target produced two prints ("is a directory; ..." plus "Aborted: ...
            // already exists.") that contradicted each other.
            if isDirectory(resolved) {
                throw SessionLogError.destinationIsDirectory(path: resolved)
            }
            if !confirmOverwriteIfNeeded(path: resolved, prompt: prompt, question: question) {
                throw SessionLogError.overwriteDeclined(path: resolved)
            }
            guard FileManager.default.createFile(atPath: resolved, contents: nil) else {
                throw SessionLogError.createFailed(path: resolved)
            }
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: resolved))
            // createFile already truncates an existing file to 0 bytes, but make the
            // overwrite-semantics explicit at the handle level so no future reader has
            // to reason about NSFileManager's documented behavior.
            try? handle.truncate(atOffset: 0)
            return SessionLog(
                path: resolved,
                suggestedPath: resolved,
                isExplicit: true,
                fileHandle: handle
            )
        }

        let tmpDir = NSTemporaryDirectory()
        let pid = ProcessInfo.processInfo.processIdentifier
        let tempPath = (tmpDir as NSString).appendingPathComponent("escuta-\(stamp)-\(pid).jsonl")
        guard FileManager.default.createFile(atPath: tempPath, contents: nil) else {
            throw SessionLogError.createFailed(path: tempPath)
        }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: tempPath))
        try? handle.truncate(atOffset: 0)
        return SessionLog(
            path: tempPath,
            suggestedPath: "./escuta-\(stamp).jsonl",
            isExplicit: false,
            fileHandle: handle
        )
    }

    /// Append one JSONL line (we add the trailing newline).
    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return }
        guard let data = (line + "\n").data(using: .utf8) else { return }
        do {
            try fileHandle.write(contentsOf: data)
            hasContent = true
        } catch {
            // Swallow but do not flip hasContent so the save/preserve path won't
            // be triggered for a file that never received any bytes.
        }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return }
        try? fileHandle.synchronize()
        try? fileHandle.close()
        isClosed = true
    }

    var isEmpty: Bool {
        lock.lock(); defer { lock.unlock() }
        return !hasContent
    }

    /// Move the temp file to `destination`. Only valid in temp mode.
    func move(to destination: String) throws {
        precondition(!isExplicit, "move() is for temp mode only")
        let resolvedDst = (destination as NSString).expandingTildeInPath

        // Belt and suspenders: the prompt layer already rejects directory targets, but
        // refuse here too so a future caller can't accidentally `removeItem` a whole
        // directory tree just because they reused move() with a different prompt.
        if isDirectory(resolvedDst) {
            throw SessionLogError.destinationIsDirectory(path: resolvedDst)
        }

        let dst = URL(fileURLWithPath: resolvedDst)
        let src = URL(fileURLWithPath: path)
        // Propagate removeItem errors instead of letting moveItem surface them
        // later as a confusing "file exists" — a locked or permission-denied
        // destination should fail with its actual reason and preserve the temp.
        if FileManager.default.fileExists(atPath: resolvedDst) {
            try FileManager.default.removeItem(at: dst)
        }
        try FileManager.default.moveItem(at: src, to: dst)
    }

    /// Delete the underlying file. Used in temp mode when the user declined to save, and
    /// also belt-and-suspenders to make sure no temp file is ever left behind.
    func discard() {
        try? FileManager.default.removeItem(atPath: path)
    }

    // MARK: - Helpers

    private static func filenameStamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        return f.string(from: date)
    }
}

/// `true` if `path` exists and is a directory. Used to refuse directory targets at the
/// save prompt and at explicit-mode startup with a clear message instead of letting
/// the failure surface as a confusing FileHandle / move() error later on.
private func isDirectory(_ path: String) -> Bool {
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
}

/// Render an `Error` for the user. Prefer the type's own `CustomStringConvertible`
/// description so our `SessionLogError` cases show their action-oriented message
/// ("path is a directory.") instead of NSError's generic
/// "The operation couldn't be completed." that `localizedDescription` would produce.
private func describe(_ error: Error) -> String {
    if let custom = error as? SessionLogError {
        return custom.description
    }
    return error.localizedDescription
}

/// Decide what to do with the session log on exit and execute it.
/// Returns a short human-readable status message (or nil for silent).
/// `keepUnasked` keeps the temp file when there is no prompt, instead of discarding it.
func resolveSessionLog(
    sessionLog: SessionLog,
    canPrompt: Bool,
    prompt: PromptInput = .standardInput,
    keepUnasked: Bool = false
) -> String? {
    sessionLog.close()

    // Explicit mode: file was already written to the user's path. Nothing to move,
    // nothing to discard.
    if sessionLog.isExplicit {
        sessionLog.finalPath = sessionLog.path
        if sessionLog.isEmpty {
            // No utterances captured. Leave an empty file rather than silently delete
            // something the user explicitly named.
            return "Saved transcript: \(sessionLog.path) (no utterances)"
        }
        return "Saved transcript: \(sessionLog.path)"
    }

    // Temp mode: nothing captured, just clean up.
    if sessionLog.isEmpty {
        sessionLog.discard()
        return nil
    }

    guard canPrompt else {
        if keepUnasked { return keepUnresolved(sessionLog) }
        sessionLog.discard()
        return nil
    }

    // Loop so that declining an overwrite returns the user to the save prompt
    // for a different path rather than throwing the captured session away.
    while true {
        guard let target = promptForLogPath(defaultPath: sessionLog.suggestedPath, prompt: prompt) else {
            sessionLog.discard()
            return nil
        }

        let resolvedTarget = (target as NSString).expandingTildeInPath
        if isDirectory(resolvedTarget) {
            print("\(resolvedTarget) is a directory; choose a file path instead.")
            continue
        }
        if !confirmOverwriteIfNeeded(path: resolvedTarget, prompt: prompt, question: canPromptForLog(prompt) ? .standardOutput : nil) {
            continue
        }

        do {
            try sessionLog.move(to: target)
            sessionLog.finalPath = resolvedTarget
            return "Saved transcript: \(target)"
        } catch {
            // Move failed (bad path, permission, etc.). Keep the temp file so the user
            // can recover it manually, and mark it so the Listen.swift safety-net defer
            // will not discard the file we just told the user we preserved.
            sessionLog.preservedForRecovery = true
            sessionLog.finalPath = sessionLog.path
            return "Failed to save transcript to \(target): \(describe(error))\n  Transcript preserved at: \(sessionLog.path)"
        }
    }
}

private func keepUnresolved(_ sessionLog: SessionLog) -> String {
    sessionLog.preservedForRecovery = true
    sessionLog.finalPath = sessionLog.path
    return "No terminal to ask where to save the transcript. Kept it at \(sessionLog.path)"
}

/// The safety net at exit, also when the run ends before `resolveSessionLog` (an
/// error). A temp transcript that nobody resolved is discarded, or kept with `keep`.
/// Returns the status to print, or nil for silent.
func releaseUnresolvedSessionLog(_ sessionLog: SessionLog, keep: Bool) -> String? {
    sessionLog.close()
    guard !sessionLog.isExplicit, !sessionLog.preservedForRecovery else { return nil }
    if keep, !sessionLog.isEmpty { return keepUnresolved(sessionLog) }
    sessionLog.discard()
    return nil
}

/// Where a transcript question goes. Only humans read it, so it stays outside the events.
enum PromptQuestionOutput: Sendable {
    case standardOutput
    case standardError
    /// Tests read the question here.
    case custom(@Sendable (String) -> Void)

    /// The overwrite question of `--transcript`, nil when no terminal can answer. In
    /// JSONL mode stdout carries the records, so the question goes to stderr, also when
    /// stdout is a terminal (`--json`).
    static func forOverwrite(canPrompt: Bool, isTTY: Bool) -> PromptQuestionOutput? {
        guard canPrompt else { return nil }
        return isTTY ? .standardOutput : .standardError
    }

    func ask(_ question: String) {
        switch self {
        case .standardOutput:
            print(question, terminator: "")
            // stdout is line-buffered on a TTY, so a no-newline prompt would otherwise
            // sit in the buffer until readLine returns, and the user would never see it.
            fflush(stdout)
        case .standardError:
            FileHandle.standardError.write(Data(question.utf8))
        case .custom(let write):
            write(question)
        }
    }
}

/// Prompt for overwrite confirmation if `path` already exists. Returns `true` to proceed,
/// `false` to abort. With no `question` output nobody can answer, so it proceeds
/// silently (matching existing semantics of file creation).
///
/// Callers must check `isDirectory(_:)` first. This helper only handles the file-exists
/// case, and the dir branch was removed to keep failure messages single-purpose.
private func confirmOverwriteIfNeeded(path: String, prompt: PromptInput, question: PromptQuestionOutput?) -> Bool {
    guard FileManager.default.fileExists(atPath: path) else { return true }
    guard let question else { return true }
    question.ask("\(path) already exists. Overwrite? [y/N]: ")
    guard let line = prompt.readLine() else { return false }
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return trimmed == "y" || trimmed == "yes"
}

enum SessionLogError: Error, CustomStringConvertible, ReportableError {
    case destinationIsDirectory(path: String)
    case createFailed(path: String)
    case overwriteDeclined(path: String)

    var errorReport: ErrorReport {
        switch self {
        case .destinationIsDirectory(let path):
            ErrorReport(code: "transcript-path-is-directory", message: "Cannot write transcript to \(path): path is a directory.", hint: "Give a file path to --transcript.")
        case .createFailed(let path):
            ErrorReport(code: "transcript-create-failed", message: "Could not create transcript file at \(path).", hint: "Check that the parent directory exists and is writable.")
        case .overwriteDeclined(let path):
            ErrorReport(code: "transcript-exists", message: "Aborted: \(path) already exists.", hint: "Answer y to overwrite it, or give another path to --transcript.")
        }
    }

    var description: String {
        switch self {
        case .destinationIsDirectory(let path):
            return "Cannot write transcript to \(path): path is a directory."
        case .createFailed(let path):
            return "Could not create transcript file at \(path) (check that the parent directory exists and is writable)."
        case .overwriteDeclined(let path):
            return "Aborted: \(path) already exists."
        }
    }
}

/// Interactive prompt. Returns the chosen path, or nil if the user declined.
private func promptForLogPath(defaultPath: String, prompt: PromptInput) -> String? {
    print("")
    print("Save transcript to \(defaultPath)? [Y/n/<path>]: ", terminator: "")
    fflush(stdout)
    guard let line = prompt.readLine() else { return nil }
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return defaultPath }
    switch trimmed.lowercased() {
    case "y", "yes": return defaultPath
    case "n", "no":  return nil
    default:         return trimmed
    }
}

/// `true` when the prompt input and STDOUT are both attached to a terminal (so we can both prompt and read).
func canPromptForLog(_ prompt: PromptInput = .standardInput) -> Bool {
    return prompt.isTerminal && isatty(fileno(stdout)) != 0
}

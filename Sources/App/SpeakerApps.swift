import ArgumentParser
import CoreAudio
import CoreServices
import Darwin
import Foundation

// `--speaker-app` narrows the speaker channel from the whole system output to the audio
// processes of some apps. docs/app-tap.md records why the matching works as it does.

/// One Core Audio process object, as the speaker-app matching and `--doctor` see it.
struct AudioProcess: Equatable, Sendable {
    let pid: pid_t
    /// Empty for a process without a bundle, such as `afplay` or `say`.
    let bundleID: String
    /// The process macOS charges the work to. An app's helpers and XPC services are
    /// charged to the app, so WebKit's GPU process, which carries WebKit's bundle ID,
    /// still names Safari here. Nil when the private lookup is missing.
    let responsiblePID: pid_t?
    /// Empty when there is no responsible process, or it has no bundle.
    let responsibleBundleID: String
    let isRunningOutput: Bool
    let isRunningInput: Bool
}

/// The `--speaker-app` ID that `process` plays for, if any. A process belongs to an app
/// when its own bundle ID or its responsible process's bundle ID is the ID or a
/// dot-separated child of it. Chrome's audio helper is found by its own ID
/// (`com.google.Chrome.helper`), Safari's GPU process only by its responsible app, and
/// `com.google.Chrome` never takes `com.google.ChromeX`. Case is ignored, as
/// LaunchServices ignores it, so an ID that `--doctor` reports installed also matches.
func speakerApp(of process: AudioProcess, in apps: [String]) -> String? {
    func owner(_ bundleID: String) -> String? {
        guard !bundleID.isEmpty else { return nil }
        let id = bundleID.lowercased()
        return apps.first {
            let app = $0.lowercased()
            return id == app || id.hasPrefix(app + ".")
        }
    }
    return owner(process.bundleID) ?? owner(process.responsibleBundleID)
}

/// The pids a speaker-app tap mixes, sorted. `excluded` holds vo itself and
/// `ESCUTA_TAP_EXCLUDE_PIDS`, which never reach the speaker channel.
func speakerAppPIDs(_ processes: [AudioProcess], apps: [String], excluding excluded: Set<pid_t>) -> [pid_t] {
    processes
        .filter { !excluded.contains($0.pid) && speakerApp(of: $0, in: apps) != nil }
        .map(\.pid)
        .sorted()
}

/// The matched pids that the current tap does not mix yet. A pid that left needs
/// nothing, since a tapped process that exits only goes silent.
func speakerAppPIDsToAdd(tapped: [pid_t], matched: [pid_t]) -> [pid_t] {
    let tappedSet = Set(tapped)
    return matched.filter { !tappedSet.contains($0) }
}

/// What a live speaker-app tap did with the new pids of its apps.
enum SpeakerAppTapUpdate: Equatable {
    /// The live tap now mixes these pids, sorted, with no gap in its audio.
    case updated([pid_t])
    /// No new pid has a process object any more, so the tap stays as it is.
    case unchanged
    /// Core Audio refused the new process list, so the capture must be rebuilt.
    case rebuild(OSStatus)
}

/// Gives a live tap its processes plus `added`, through `setProcesses`. Core Audio takes
/// a new process list only from a process that is its own TCC responsible process, as
/// the release vo is after its re-exec. Under a terminal's identity the set returns
/// kAudioDevicePermissionsError, and the capture is rebuilt instead, with a gap of 0.2
/// to 0.5 s. docs/app-tap.md 7.1 has the measurements.
func updateSpeakerAppTap(
    tapped: [pid_t],
    adding added: [pid_t],
    object: (pid_t) -> AudioObjectID?,
    setProcesses: ([AudioObjectID]) -> OSStatus
) -> SpeakerAppTapUpdate {
    guard !tappableProcesses(added, object: object).isEmpty else { return .unchanged }
    // A tapped pid that exited has no object, and the new list leaves it out.
    let processes = tappableProcesses(Set(tapped).union(added).sorted(), object: object)
    let status = setProcesses(processes.map(\.object))
    return status == noErr ? .updated(processes.map(\.pid)) : .rebuild(status)
}

/// New pids of the speaker apps, with the apps that started them.
struct SpeakerAppsAddition: Equatable, Sendable {
    let pids: [pid_t]
    let apps: [String]
}

/// The matched pids with their Core Audio objects. A pid whose object does not resolve
/// (it exited after the list was read) is left out, so the tap's pid list holds only
/// what the tap mixes.
func tappableProcesses(_ pids: [pid_t], object: (pid_t) -> AudioObjectID?) -> [(pid: pid_t, object: AudioObjectID)] {
    pids.compactMap { pid in object(pid).map { (pid: pid, object: $0) } }
}

/// An installed app, as `--speaker-app` sees it when it resolves an app name.
struct InstalledApp: Equatable, Sendable {
    let bundleID: String
    /// The names a user can give, such as the display name and the `.app` file name
    /// without its extension.
    let names: [String]
    let path: String
}

/// One `--speaker-app` value after resolution.
struct SpeakerAppTarget: Equatable, Sendable {
    let bundleID: String
    /// The app name as given, when the value was a name and not a bundle ID.
    var name: String? = nil

    /// How the banner, the notices and `--doctor` name the app, `zoom.us (us.zoom.xos)`.
    var label: String { name.map { "\($0) (\(bundleID))" } ?? bundleID }
}

/// Resolves one `--speaker-app` value. The bundle ID of an installed app wins over an app
/// name, so a value that is both keeps its meaning from before names were accepted. A
/// name matches an app's display name or its `.app` file name, with case ignored. A
/// value that matches nothing stays as given, so the run still follows the processes
/// with that bundle ID, as for a helper that has no app of its own.
func resolveSpeakerApp(_ value: String, installed: [InstalledApp]) throws -> SpeakerAppTarget {
    let key = value.lowercased()
    if installed.contains(where: { $0.bundleID.lowercased() == key }) {
        return SpeakerAppTarget(bundleID: value)
    }
    let matches = installed.filter { $0.names.contains { $0.lowercased() == key } }
    // Two copies of one app, such as an older version in ~/Applications, are one app.
    var byID: [String: InstalledApp] = [:]
    for app in matches where byID[app.bundleID.lowercased()] == nil { byID[app.bundleID.lowercased()] = app }
    switch byID.count {
    case 0:
        return SpeakerAppTarget(bundleID: value)
    case 1:
        return SpeakerAppTarget(bundleID: byID.values.first!.bundleID, name: value)
    default:
        let listed = byID.values.sorted { $0.bundleID < $1.bundleID }.map { "\($0.bundleID) (\($0.path))" }
        throw ValidationError("--speaker-app \"\(value)\" matches more than one app: \(listed.joined(separator: ", ")). Give the bundle ID of the one you want.")
    }
}

/// Resolves the `--speaker-app` values and drops repeats of one bundle ID, keeping the
/// given order. `installed` is read only when a value is given.
func resolveSpeakerApps(_ values: [String], installed: () -> [InstalledApp]) throws -> [SpeakerAppTarget] {
    guard !values.isEmpty else { return [] }
    let apps = installed()
    var seen = Set<String>()
    var result: [SpeakerAppTarget] = []
    for value in values {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("."), !trimmed.hasSuffix(".") else {
            throw ValidationError("--speaker-app takes an app name such as \"Google Chrome\" or a bundle ID such as com.google.Chrome (got \"\(value)\"). `vo --doctor` lists the bundle IDs of the processes that play audio.")
        }
        let target = try resolveSpeakerApp(trimmed, installed: apps)
        if seen.insert(target.bundleID.lowercased()).inserted { result.append(target) }
    }
    return result
}

/// Checks the `--speaker-app` values against the other capture flags, then resolves them.
func validateSpeakerApps(_ apps: [String], speaker: Bool, fileInput: Bool, installed: () -> [InstalledApp] = listInstalledApps) throws -> [SpeakerAppTarget] {
    guard !apps.isEmpty else { return [] }
    if fileInput {
        throw ValidationError("--speaker-app only applies to speaker capture; drop it when using --input.")
    }
    if !speaker {
        throw ValidationError("--speaker-app selects what the speaker channel captures; drop it or --no-speaker.")
    }
    return try resolveSpeakerApps(apps, installed: installed)
}

// MARK: - The speaker apps of a run

/// The speaker apps of one run, shared by every capture the speaker channel builds, so
/// its notices are printed once per run rather than once per tap.
final class SpeakerApps: @unchecked Sendable {
    let apps: [String]
    private let labels: [String: String]
    private let excluded: Set<pid_t>
    private let listProcesses: @Sendable () -> [AudioProcess]
    private let progress: @Sendable (Event) -> Void
    private let lock = NSLock()
    private var announcedWaiting = false
    private var changeSeenAt: Double?

    convenience init(targets: [SpeakerAppTarget]) {
        self.init(apps: targets.map(\.bundleID), labels: targets.map(\.label))
    }

    init(
        apps: [String],
        labels: [String]? = nil,
        excluded: Set<pid_t> = Set(parseTapExcludedPIDs(ProcessInfo.processInfo.environment["ESCUTA_TAP_EXCLUDE_PIDS"])).union([getpid()]),
        listProcesses: @escaping @Sendable () -> [AudioProcess] = listAudioProcesses,
        progress: @escaping @Sendable (Event) -> Void = { report($0) }
    ) {
        self.apps = apps
        self.labels = Dictionary(zip(apps, labels ?? apps), uniquingKeysWith: { first, _ in first })
        self.excluded = excluded
        self.listProcesses = listProcesses
        self.progress = progress
    }

    var label: String { apps.map { labels[$0] ?? $0 }.joined(separator: ", ") }

    /// The pids a new tap should mix now. With none, the tap starts empty and the
    /// channel waits, and the first time it says so on stderr.
    func pidsToTap() -> [pid_t] {
        let pids = speakerAppPIDs(listProcesses(), apps: apps, excluding: excluded)
        if pids.isEmpty {
            let first = lock.withLock {
                defer { announcedWaiting = true }
                return !announcedWaiting
            }
            if first {
                progress(event("waiting", apps: [label], pids: [], code: "speaker-app-waiting",
                    notice: "No audio process of \(label) is running yet. The speaker channel waits for one."))
            }
        }
        return pids
    }

    /// Called when the process list changes. Returns the matched pids that `tapped` lacks
    /// with their apps, or nil when the tap needs no change.
    func addition(tapped: [pid_t]) -> SpeakerAppsAddition? {
        let processes = listProcesses()
        let added = speakerAppPIDsToAdd(tapped: tapped, matched: speakerAppPIDs(processes, apps: apps, excluding: excluded))
        guard !added.isEmpty else { return nil }
        let owners = Set(processes.filter { added.contains($0.pid) }.compactMap { speakerApp(of: $0, in: apps) })
        return SpeakerAppsAddition(pids: added, apps: owners.sorted().map { labels[$0] ?? $0 })
    }

    /// Says which app started the new pids, and what the speaker channel does. After a
    /// live update, `tapped` is every pid the tap now mixes and `seconds` the time the
    /// update took, for the `ESCUTA_TRACE` line.
    func announce(_ addition: SpeakerAppsAddition, rebuilding: Bool, tapped: [pid_t] = [], seconds: Double? = nil) {
        let what = "\(addition.apps.joined(separator: ", ")) started audio process \(addition.pids.map(String.init).joined(separator: ", "))."
        if rebuilding {
            lock.withLock { changeSeenAt = hostTimeNowSeconds() }
            progress(event("rebuilding", apps: addition.apps, pids: addition.pids, code: "speaker-app-rebuilding", notice: "\(what) Rebuilding the speaker tap."))
        } else {
            var update = event("tapped", apps: addition.apps, pids: addition.pids, code: "speaker-app-added", notice: "\(what) Added to the speaker tap.")
            if let seconds {
                update.fields["seconds"] = .seconds(seconds)
                update.fields["tapped"] = .array(tapped.map { .int(Int($0)) })
                update.stderr.append(.trace(.trace, String(format: "vo trace: speaker-app pids=%@ update=%.3f", tapped.map(String.init).joined(separator: ","), seconds)))
            }
            progress(update)
        }
    }

    /// A new tap started with `pids`.
    func tapStarted(pids: [pid_t], seconds: Double) {
        var start = event("tapped", apps: apps.map { labels[$0] ?? $0 }, pids: pids)
        start.fields["seconds"] = .seconds(seconds)
        start.fields["tapped"] = .array(pids.map { .int(Int($0)) })
        start.stderr = [.trace(.trace, String(format: "vo trace: speaker-app pids=%@ start=%.3f", pids.map(String.init).joined(separator: ","), seconds))]
        progress(start)
    }

    /// Core Audio refused the live update, so the capture is rebuilt.
    func updateFailed(status: OSStatus) {
        progress(.trace("speaker-app-update-failed", channel: .speaker, fields: ["status": .int(Int(status))], line: "vo trace: speaker-app update failed status=\(status)"))
    }

    /// The first buffer of a tap, from its start and from the process change that caused it.
    func firstBuffer(seconds: Double, sinceChange: Double?) {
        let since = sinceChange.map { String(format: " since-change=%.3f", $0) } ?? ""
        progress(.trace(
            "speaker-app-first-buffer",
            channel: .speaker,
            fields: ["seconds": .seconds(seconds), "since_change": sinceChange.map { .seconds($0) } ?? .null],
            line: String(format: "vo trace: speaker-app first-buffer=%.3f%@", seconds, since)))
    }

    /// True when a trace of the speaker apps has a reader.
    var traced: Bool { Events.current.wants(.trace, trace: .trace) }

    /// `code` and `notice` come together, and an event without them has no stderr line.
    private func event(_ state: String, apps: [String], pids: [pid_t], code: String? = nil, notice: String? = nil) -> Event {
        Event(
            type: .speakerApp,
            channel: .speaker,
            fields: ["state": .string(state), "apps": .array(apps.map { .string($0) }), "pids": .array(pids.map { .int(Int($0)) })],
            stderr: code.flatMap { code in notice.map { [.notice(.info, $0, code: code)] } } ?? []
        )
    }

    /// Seconds from the last process change to now, for the `ESCUTA_TRACE` line of the
    /// first buffer after a rebuild. Nil when no change caused the current tap.
    func takeSecondsSinceChange() -> Double? {
        lock.withLock {
            defer { changeSeenAt = nil }
            return changeSeenAt.map { hostTimeNowSeconds() - $0 }
        }
    }
}

// MARK: - Core Audio and process lookups

/// Every process object Core Audio knows now. Reading them needs no TCC grant.
func listAudioProcesses() -> [AudioProcess] {
    var address = globalPropertyAddress(kAudioHardwarePropertyProcessObjectList)
    let system = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
    var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }

    struct Raw { let pid: pid_t; let bundleID: String; let output: Bool; let input: Bool }
    let raws: [Raw] = objects.compactMap { object in
        var pid: pid_t = -1
        try? audioObjectProperty(object, globalPropertyAddress(kAudioProcessPropertyPID), into: &pid, op: "ProcessPID")
        guard pid > 0 else { return nil }
        let bundleID = (try? audioObjectString(object, globalPropertyAddress(kAudioProcessPropertyBundleID), op: "ProcessBundleID")) ?? ""
        return Raw(pid: pid, bundleID: bundleID, output: processFlag(object, kAudioProcessPropertyIsRunningOutput), input: processFlag(object, kAudioProcessPropertyIsRunningInput))
    }
    let bundleByPID = Dictionary(raws.map { ($0.pid, $0.bundleID) }, uniquingKeysWith: { first, _ in first })
    return raws.map { raw in
        let responsible = responsibleProcessID(of: raw.pid)
        // The responsible app often has no audio object of its own (Safari plays only
        // through its GPU process), so its bundle ID then comes from its executable.
        let responsibleBundle = responsible.map { pid in
            bundleByPID[pid].flatMap { $0.isEmpty ? nil : $0 } ?? bundleIDOfExecutable(pid: pid) ?? ""
        } ?? ""
        return AudioProcess(
            pid: raw.pid, bundleID: raw.bundleID,
            responsiblePID: responsible, responsibleBundleID: responsibleBundle,
            isRunningOutput: raw.output, isRunningInput: raw.input
        )
    }
}

private func processFlag(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
    var value: UInt32 = 0
    try? audioObjectProperty(object, globalPropertyAddress(selector), into: &value, op: "ProcessFlag")
    return value != 0
}

/// Process object of `pid`, or nil when Core Audio does not know it (it has not opened
/// audio, or it exited since the list was read).
func audioProcessObject(pid: pid_t) -> AudioObjectID? {
    var address = globalPropertyAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
    var qualifier = pid
    var object = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address,
        UInt32(MemoryLayout<pid_t>.size), &qualifier, &size, &object
    )
    return status == noErr && object != kAudioObjectUnknown ? object : nil
}

private typealias ResponsiblePIDFunction = @convention(c) (pid_t) -> pid_t

// A private libsystem call, resolved at runtime like the disclaim call in
// Responsibility.swift, so a macOS without it loses only the match by responsible app.
private let responsiblePIDFunction: ResponsiblePIDFunction? = {
    // RTLD_DEFAULT, which Swift does not import.
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
    return unsafeBitCast(symbol, to: ResponsiblePIDFunction.self)
}()

/// Whether vo can find the app behind a helper process. Without it a process matches
/// only by its own bundle ID, which misses Safari's WebKit processes.
var responsibleProcessLookupAvailable: Bool { responsiblePIDFunction != nil }

private func responsibleProcessID(of pid: pid_t) -> pid_t? {
    guard let pid = responsiblePIDFunction?(pid), pid > 0 else { return nil }
    return pid
}

/// Bundle ID of the bundle whose `Contents/MacOS` holds the executable of `pid`. Chrome
/// runs from a code-sign clone folder named `Google Chrome.app.bundle`, which `Bundle`
/// reads the same way.
private func bundleIDOfExecutable(pid: pid_t) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    let length = Int(proc_pidpath(pid, &buffer, UInt32(buffer.count)))
    guard length > 0 else { return nil }
    let executable = URL(fileURLWithPath: String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self))
    let macOS = executable.deletingLastPathComponent()
    guard macOS.lastPathComponent == "MacOS" else { return nil }
    return Bundle(url: macOS.deletingLastPathComponent().deletingLastPathComponent())?.bundleIdentifier
}

/// The apps in the standard application folders and one level of subfolders, such as
/// Utilities. vo does not link AppKit, so it reads the bundles instead of asking
/// NSWorkspace. An app elsewhere is still found by its bundle ID.
func listInstalledApps() -> [InstalledApp] {
    let folders = ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications"]
    var apps: [InstalledApp] = []
    for folder in folders {
        guard let walker = FileManager.default.enumerator(
            at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil,
            // Not .skipsHiddenFiles, since /Applications/Safari.app is a link with the
            // hidden flag into the Safari cryptex.
            options: [.skipsPackageDescendants]
        ) else { continue }
        for case let url as URL in walker {
            if walker.level >= 2 { walker.skipDescendants() }
            if url.lastPathComponent.hasPrefix(".") {
                walker.skipDescendants()
                continue
            }
            guard url.pathExtension == "app", let bundle = Bundle(url: url), let id = bundle.bundleIdentifier else { continue }
            apps.append(InstalledApp(bundleID: id, names: installedAppNames(bundle: bundle, url: url), path: url.path))
        }
    }
    return apps
}

private func installedAppNames(bundle: Bundle, url: URL) -> [String] {
    let keys = ["CFBundleDisplayName", "CFBundleName"]
    let plist = keys.compactMap { bundle.infoDictionary?[$0] as? String }
    let localized = keys.compactMap { bundle.localizedInfoDictionary?[$0] as? String }
    // The Finder name hides `.app` and follows the user's language for a localized app.
    let finder = (FileManager.default.displayName(atPath: url.path) as NSString).deletingPathExtension
    var names: [String] = []
    for name in plist + localized + [url.deletingPathExtension().lastPathComponent, finder] where !name.isEmpty && !names.contains(name) {
        names.append(name)
    }
    return names
}

/// Whether LaunchServices knows an app with this bundle ID. A miss is only a warning,
/// since a helper or a command-line tool can still match through its responsible app.
func isInstalledApp(bundleID: String) -> Bool {
    guard let urls = LSCopyApplicationURLsForBundleIdentifier(bundleID as CFString, nil)?.takeRetainedValue() else { return false }
    return CFArrayGetCount(urls) > 0
}

/// Calls `onChange` when the process list gains a process the current tap should mix,
/// until `onChange` returns false because the capture is rebuilt. Core Audio changes the
/// list whenever any process opens or closes audio, so most changes are compared and
/// dropped here.
final class SpeakerAppProcessListener: @unchecked Sendable {
    private let check: @Sendable () -> SpeakerAppsAddition?
    private let onChange: @Sendable (SpeakerAppsAddition) -> Bool
    private let queue = DispatchQueue(label: "speaker.processes")
    private var block: AudioObjectPropertyListenerBlock?
    private var done = false

    /// Both closures run on the listener's queue only, so state they share needs no lock.
    init(check: @escaping @Sendable () -> SpeakerAppsAddition?, onChange: @escaping @Sendable (SpeakerAppsAddition) -> Bool) {
        self.check = check
        self.onChange = onChange
    }

    func start() {
        var address = globalPropertyAddress(kAudioHardwarePropertyProcessObjectList)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.evaluate() }
        self.block = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
        // A process that appeared between the tap's process list and this listener
        // would otherwise wait for the next change.
        queue.async { [weak self] in self?.evaluate() }
    }

    /// Runs on `queue` only, so `done` needs no lock.
    private func evaluate() {
        guard !done, let addition = check() else { return }
        if !onChange(addition) { done = true }
    }

    func cancel() {
        guard let block else { return }
        var address = globalPropertyAddress(kAudioHardwarePropertyProcessObjectList)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
        // Wait out a callback already running, so none fires after the capture stopped.
        queue.sync { self.done = true }
        self.block = nil
    }
}

/// The warnings of a `--speaker-app` run before its tap starts. A warning's stderr line
/// shows only its message, so what the user loses stays in the message.
func speakerAppStartupWarnings(
    _ targets: [SpeakerAppTarget],
    lookupAvailable: Bool,
    isInstalled: (String) -> Bool
) -> [Event] {
    var warnings: [Event] = []
    if !lookupAvailable {
        warnings.append(.warning(
            "speaker-app-lookup-unavailable",
            "This macOS cannot tell which app a helper process belongs to, so --speaker-app takes only processes whose own bundle ID is the app's or under it. Helpers such as Safari's WebKit processes are missed."))
    }
    for target in targets where target.name == nil && !isInstalled(target.bundleID) {
        warnings.append(.warning(
            "speaker-app-not-installed",
            "No installed app has the name or bundle ID \(target.bundleID). \(toolName) still follows the processes whose bundle ID matches it.",
            hint: "Check the name or bundle ID. \(toolName) --doctor lists the processes that play audio."))
    }
    return warnings
}

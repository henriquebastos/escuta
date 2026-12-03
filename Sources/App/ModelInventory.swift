import Foundation
import Speech

/// One model an engine runs, as `escuta --doctor` reports it. Doctor reads only what is on
/// disk or what the system reports, so it never loads, fetches or changes a model.
struct ModelReport: Sendable, Equatable {
    enum Status: String, CaseIterable, Sendable {
        case installed
        /// Every file is present, but the cache was not checked against the pinned
        /// revision. The next run needs network access once.
        case needsCheck = "needs-check"
        /// The folder exists without every file a run loads. The next run downloads them.
        case incomplete
        case notInstalled = "not-installed"
        case downloading
        case unsupported
        /// The external command owns its model, so Escuta cannot see it.
        case external
    }

    let engine: EngineKind
    let name: String
    let format: String
    var status: Status
    /// The speech locale an Apple asset serves.
    var locale: String?
    var path: String?
    var sizeBytes: Int64?
    var pinnedRevision: String?
    var cachedRevision: String?
    /// Required files that are not on disk, for `.incomplete`.
    var missing: [String] = []
    /// What `AssetInventory.status(forModules:)` says about an Apple asset, which can
    /// differ from the installed locales.
    var assetInventoryStatus: String?
    var note: String?
}

// MARK: - Cached model folders

/// A model kept in a FluidAudio cache folder, one Hugging Face repository per folder.
struct CachedModelSpec: Sendable {
    let name: String
    let format: String
    let directory: URL
    /// Files and `.mlmodelc` bundles a run loads, relative to `directory`.
    let requiredEntries: Set<String>
    let pinnedRevision: String?
}

/// FluidAudio writes the revision of a pinned cache into this file in each repository
/// folder, and treats a cache as warm only when it matches the pinned revision.
let fluidAudioRevisionMarker = ".fluidaudio-revision"

/// What is on disk for `spec`. It only reads, because a FluidAudio cache costs hundreds
/// of megabytes to download again.
func inspectCachedModel(_ spec: CachedModelSpec, engine: EngineKind) -> ModelReport {
    let fileManager = FileManager.default
    var isDirectory: ObjCBool = false
    let exists = fileManager.fileExists(atPath: spec.directory.path, isDirectory: &isDirectory) && isDirectory.boolValue
    var report = ModelReport(
        engine: engine, name: spec.name, format: spec.format, status: .notInstalled,
        path: spec.directory.path, pinnedRevision: spec.pinnedRevision)
    guard exists else {
        report.note = "The next run downloads it."
        return report
    }

    report.sizeBytes = directorySize(at: spec.directory)
    report.cachedRevision = (try? String(
        contentsOf: spec.directory.appendingPathComponent(fluidAudioRevisionMarker), encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    report.missing = spec.requiredEntries.filter { !isCompleteEntry(spec.directory.appendingPathComponent($0)) }.sorted()

    if !report.missing.isEmpty || containsPartialDownload(spec.directory) {
        report.status = .incomplete
        report.note = "The next run downloads the missing files."
    } else if let pinned = spec.pinnedRevision, report.cachedRevision != pinned {
        report.status = .needsCheck
        report.note = "The next run needs network access once to check the files against the pinned revision."
    } else {
        report.status = .installed
    }
    return report
}

/// A compiled Core ML bundle counts only with its `coremldata.bin`, which an
/// interrupted download can leave out. Any other entry counts when it exists.
private func isCompleteEntry(_ url: URL) -> Bool {
    guard FileManager.default.fileExists(atPath: url.path) else { return false }
    guard url.pathExtension == "mlmodelc" else { return true }
    return FileManager.default.fileExists(atPath: url.appendingPathComponent("coremldata.bin").path)
}

/// FluidAudio stages each download as `*.partial` and renames it when it completes.
private func containsPartialDownload(_ directory: URL) -> Bool {
    guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else {
        return false
    }
    for case let item as URL in enumerator where item.pathExtension == "partial" {
        return true
    }
    return false
}

/// Sum of the regular files under `directory`, hidden ones included, or nil when it
/// does not exist. Symbolic links are not followed, so a linked file is not counted twice.
func directorySize(at directory: URL) -> Int64? {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue,
        let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
    else { return nil }
    var total: Int64 = 0
    for case let item as URL in enumerator {
        guard let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
            values.isRegularFile == true
        else { continue }
        total += Int64(values.fileSize ?? 0)
    }
    return total
}

/// Sum of the files under `directory` with symbolic links resolved, each target counted
/// once, or nil when it does not exist. A Hugging Face Hub snapshot holds only links to
/// its blobs, so `directorySize` would read it as empty.
func resolvedDirectorySize(at directory: URL) -> Int64? {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue,
        let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
    else { return nil }
    var seen: Set<String> = []
    var total: Int64 = 0
    for case let item as URL in enumerator {
        let target = item.resolvingSymlinksInPath()
        guard let values = try? target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
            values.isRegularFile == true, seen.insert(target.path).inserted
        else { continue }
        total += Int64(values.fileSize ?? 0)
    }
    return total
}

/// Decimal units, as Finder shows sizes, with one decimal from kB up.
func formatByteCount(_ bytes: Int64) -> String {
    if bytes < 1000 { return "\(bytes) B" }
    let units = ["kB", "MB", "GB", "TB"]
    var value = Double(bytes) / 1000
    var unit = 0
    while value >= 999.95, unit < units.count - 1 {
        value /= 1000
        unit += 1
    }
    return String(format: "%.1f %@", locale: Locale(identifier: "en_US_POSIX"), value, units[unit])
}

// MARK: - Apple speech assets

/// The speech asset for `locale`. macOS manages the asset, and the Speech framework
/// reports neither its path nor its size.
///
/// `installed` comes first because `AppleEngine` downloads only a locale missing from
/// `SpeechTranscriber.installedLocales`. `AssetInventory` can report an asset in that
/// list as only `supported` to a process that has not reserved it, so its status is
/// kept beside it rather than trusted alone. A nil `status` is a locale
/// `SpeechTranscriber` does not support.
func appleModelReport(locale: String, installed: Bool, status: AssetInventory.Status?) -> ModelReport {
    var report = ModelReport(
        engine: .apple, name: "SpeechTranscriber model", format: "Apple speech asset, managed by macOS",
        status: .unsupported, locale: locale)
    guard let status else {
        report.note = "SpeechTranscriber does not support this locale."
        return report
    }
    report.assetInventoryStatus = assetInventoryStatusName(status)
    if installed {
        report.status = .installed
        return report
    }
    switch status {
    case .unsupported:
        report.note = "SpeechTranscriber does not support this locale."
    case .supported:
        report.status = .notInstalled
        report.note = "A run with this --src downloads it."
    case .downloading:
        report.status = .downloading
    case .installed:
        report.status = .installed
    @unknown default:
        report.status = .notInstalled
        report.note = "A run with this --src downloads it."
    }
    return report
}

func assetInventoryStatusName(_ status: AssetInventory.Status) -> String {
    switch status {
    case .unsupported: "unsupported"
    case .supported: "supported"
    case .downloading: "downloading"
    case .installed: "installed"
    @unknown default: "unknown"
    }
}

/// The speech asset of each locale, with the transcriber options a run uses.
func collectAppleModelReports(locales: [String]) async -> [ModelReport] {
    let supported = Set((await SpeechTranscriber.supportedLocales).map { $0.identifier(.bcp47) })
    let installed = Set((await SpeechTranscriber.installedLocales).map { $0.identifier(.bcp47) })
    var reports: [ModelReport] = []
    for identifier in locales {
        let locale = Locale(identifier: identifier)
        let bcp47 = locale.identifier(.bcp47)
        guard supported.contains(bcp47) else {
            reports.append(appleModelReport(locale: bcp47, installed: false, status: nil))
            continue
        }
        let transcriber = SpeechTranscriber(
            locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange, .transcriptionConfidence])
        let status = await AssetInventory.status(forModules: [transcriber])
        reports.append(appleModelReport(locale: bcp47, installed: installed.contains(bcp47), status: status))
    }
    return reports
}

// MARK: - External engines

/// An external command brings its own model, so doctor can only say so.
func externalModelReport() -> ModelReport {
    ModelReport(
        engine: .external, name: "Chosen by the command", format: "Chosen by the command", status: .external,
        note: "The external command owns its model. Ask the command what it has installed.")
}

// MARK: - Output

/// One line for the text report, without the status mark and the path.
func modelSummaryLine(_ report: ModelReport) -> String {
    if report.status == .external { return report.note ?? "" }
    var line = report.name
    if let locale = report.locale { line += " (\(locale))" }
    line += ", \(report.format). \(modelStatusText(report.status))"
    if let size = report.sizeBytes { line += ", \(formatByteCount(size))" }
    line += "."
    if report.status == .installed, let asset = report.assetInventoryStatus, asset != "installed" {
        line += " AssetInventory reports \(asset)."
    }
    if !report.missing.isEmpty { line += " Missing \(report.missing.joined(separator: ", "))." }
    if let note = report.note { line += " \(note)" }
    return line
}

private func modelStatusText(_ status: ModelReport.Status) -> String {
    switch status {
    case .installed: "Installed"
    case .needsCheck: "Installed, not checked against the pinned revision"
    case .incomplete: "Incomplete"
    case .notInstalled: "Not installed"
    case .downloading: "Downloading"
    case .unsupported: "Unsupported"
    case .external: "Owned by the command"
    }
}

/// The `models` entries of `escuta --doctor --json`. Absent values are left out rather
/// than written as null.
func modelPayload(_ report: ModelReport) -> [String: Any] {
    var payload: [String: Any] = [
        "engine": report.engine.rawValue,
        "name": report.name,
        "format": report.format,
        "status": report.status.rawValue,
    ]
    if let locale = report.locale { payload["locale"] = locale }
    if let path = report.path { payload["path"] = path }
    if let size = report.sizeBytes { payload["sizeBytes"] = size }
    if report.pinnedRevision != nil || report.cachedRevision != nil {
        var revision: [String: Any] = [:]
        if let pinned = report.pinnedRevision { revision["pinned"] = pinned }
        if let cached = report.cachedRevision { revision["cached"] = cached }
        payload["revision"] = revision
    }
    if !report.missing.isEmpty { payload["missing"] = report.missing }
    if let asset = report.assetInventoryStatus { payload["assetInventoryStatus"] = asset }
    if let note = report.note { payload["note"] = note }
    return payload
}

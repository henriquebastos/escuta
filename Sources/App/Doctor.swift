import ArgumentParser
import Foundation
import FoundationModels

struct DoctorReport: Sendable {
    let osVersion: String
    let osCompatible: Bool
    let hostname: String
    let speechLocales: [SpeechLocaleInfo]
    let translationLanguages: [String]
    let inputDevices: [AudioDeviceInfo]
    let foundationModelsAvailable: Bool
    let foundationModelsReason: String?
    let configPath: String
    let configExists: Bool
    let configError: String?
    /// The engine a run with the same flags would use, and the layer that chose it.
    let engine: EngineSelection
    let engineSource: EngineOptionSource
    let engineOptions: [EngineOptionsReport]
    /// Every built-in engine's models, then a note for external engines.
    let models: [ModelReport]
    let audioProcesses: AudioProcessReport
}

/// The processes that have Core Audio objects, and what each `--speaker-app` takes.
struct AudioProcessReport: Sendable {
    let processes: [AudioProcess]
    /// False when the private responsible-process lookup is missing, so helpers match
    /// only by their own bundle ID.
    let responsibleLookup: Bool
    let speakerApps: [SpeakerAppReport]

    struct SpeakerAppReport: Sendable, Equatable {
        let bundleID: String
        /// The app name as given, when `--speaker-app` got a name.
        let name: String?
        let installed: Bool
        /// The pids a run started now would tap, vo itself left out.
        let pids: [pid_t]
    }

    init(
        processes: [AudioProcess],
        responsibleLookup: Bool,
        speakerApps: [SpeakerAppTarget],
        excluded: Set<pid_t>,
        ownPID: pid_t,
        isInstalled: (String) -> Bool
    ) {
        // Playing processes first, as they are the likely `--speaker-app` targets. Doctor
        // itself has an object only because it read the list, so it is not shown.
        self.processes = processes.filter { $0.pid != ownPID }.sorted { ($0.isRunningOutput ? 0 : 1, $0.pid) < ($1.isRunningOutput ? 0 : 1, $1.pid) }
        self.responsibleLookup = responsibleLookup
        self.speakerApps = speakerApps.map { app in
            SpeakerAppReport(
                bundleID: app.bundleID, name: app.name,
                // A name resolved through an installed app, so only a bundle ID can miss.
                installed: app.name != nil || isInstalled(app.bundleID),
                pids: speakerAppPIDs(processes, apps: [app.bundleID], excluding: excluded)
            )
        }
    }

    /// The `audioProcesses` object of `--doctor --json`.
    var payload: [String: Any] {
        var payload: [String: Any] = [
            "responsibleLookup": responsibleLookup,
            "processes": processes.map { p -> [String: Any] in
                [
                    "pid": Int(p.pid),
                    "bundleID": p.bundleID.isEmpty ? NSNull() : p.bundleID,
                    "responsiblePID": p.responsiblePID.map { Int($0) as Any } ?? NSNull(),
                    "responsibleBundleID": p.responsibleBundleID.isEmpty ? NSNull() : p.responsibleBundleID,
                    "runningOutput": p.isRunningOutput,
                    "runningInput": p.isRunningInput,
                ]
            },
        ]
        if !speakerApps.isEmpty {
            payload["speakerApps"] = speakerApps.map { app -> [String: Any] in
                ["bundleID": app.bundleID, "name": app.name ?? NSNull(), "installed": app.installed, "pids": app.pids.map { Int($0) }]
            }
        }
        return payload
    }
}

/// One engine's effective options as a run with that engine would see them, or why
/// they cannot be resolved.
struct EngineOptionsReport: Sendable {
    let engine: EngineKind
    let options: [ResolvedEngineOption]
    /// For an engine that passes its options through, in the order its command gets them.
    var passthrough: [PassthroughEngineOption] = []
    let error: String?
}

/// Print a full environment report: OS, speech models, translation languages, audio
/// devices, the effective engine, engine options, models. `engine` is nil when `--engine`
/// was not given. `engineOptionAssignments` apply to the effective engine only, as in a
/// run. `src` picks the locales whose Apple speech asset is reported, and without it the
/// default `--src`. `speakerApps` adds what each `--speaker-app` would take now.
func runDoctor(json: Bool, engine: EngineSelection?, engineOptionAssignments: [String], src: String?, speakerApps: [String] = []) async throws {
    let targets = try resolveSpeakerApps(speakerApps, installed: listInstalledApps)
    let report = await gatherDoctorReport(engine: engine, engineOptionAssignments: engineOptionAssignments, src: src, speakerApps: targets)
    if json {
        try printDoctorJSON(report)
    } else {
        printDoctorText(report)
        if !report.osCompatible {
            throw ExitCode.failure
        }
    }
}

// MARK: - Gather

private func gatherDoctorReport(engine cliEngine: EngineSelection?, engineOptionAssignments: [String], src: String?, speakerApps: [SpeakerAppTarget]) async -> DoctorReport {
    let osv = ProcessInfo.processInfo.operatingSystemVersion
    let osStr = "\(osv.majorVersion).\(osv.minorVersion).\(osv.patchVersion)"
    let osCompatible = osv.majorVersion >= 26

    let speech = await collectSpeechLocales()
    let translation = await collectTranslationLanguages()
    let devices = (try? collectInputDevices()) ?? []
    let fmStatus = Summarizer.availabilityStatus()

    let configPath = EngineConfigFile.userPath
    var configFile: EngineConfigFile?
    var configError: String?
    do {
        configFile = try EngineConfigFile.load(path: configPath)
    } catch {
        configError = describeError(error)
    }
    let (engine, engineSource) = resolveEngineSelection(cli: cliEngine, configFile: configFile)
    let engineOptions = engineOptionsReports(
        configFile: configFile, selected: engine.kind, assignments: engineOptionAssignments)
    let models = (await collectAppleModelReports(locales: doctorSpeechLocales(src: src))
        + parakeetCachedModels.map { inspectCachedModel($0, engine: .parakeet) }
        + whisperKitModelReports(model: doctorWhisperKitModel(engineOptions), hub: HubDownloader().hub)
        + [inspectCachedModel(sileroCachedModel, engine: .whisperkit)]
        + [externalModelReport()]
        + doctorExternalSegmenterModelReports(engineOptions))
        .map { doctorSegmenterModelReport($0, reports: engineOptions) }
    // Reading the process list registers doctor as a Core Audio client, which adds its
    // own process object to the list, so the report leaves that object out. Nothing
    // else changes.
    let audioProcesses = AudioProcessReport(
        processes: listAudioProcesses(),
        responsibleLookup: responsibleProcessLookupAvailable,
        speakerApps: speakerApps,
        excluded: Set(parseTapExcludedPIDs(ProcessInfo.processInfo.environment["ESCUTA_TAP_EXCLUDE_PIDS"])).union([getpid()]),
        ownPID: getpid(),
        isInstalled: { isInstalledApp(bundleID: $0) }
    )

    return DoctorReport(
        osVersion: osStr,
        osCompatible: osCompatible,
        hostname: ProcessInfo.processInfo.hostName,
        speechLocales: speech,
        translationLanguages: translation,
        inputDevices: devices,
        foundationModelsAvailable: fmStatus.available,
        foundationModelsReason: fmStatus.reason,
        configPath: configPath,
        configExists: configFile?.exists ?? FileManager.default.fileExists(atPath: configPath),
        configError: configError,
        engine: engine,
        engineSource: engineSource,
        engineOptions: engineOptions,
        models: models,
        audioProcesses: audioProcesses
    )
}

/// The `--src` locales, or the default `--src` when none is given.
func doctorSpeechLocales(src: String?) -> [String] {
    let given = (src ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    return given.isEmpty ? [systemDefaultSourceLocale()] : given
}

/// Every engine's options. `--engine-option` applies to the selected engine only, as it
/// does in a run. A nil `configFile` failed to load, so no engine resolves.
func engineOptionsReports(
    configFile: EngineConfigFile?,
    selected: EngineKind,
    assignments: [String]
) -> [EngineOptionsReport] {
    EngineKind.allCases.map { engine in
        guard let configFile else {
            return EngineOptionsReport(engine: engine, options: [], error: "Not resolved, the config file has an error.")
        }
        do {
            let options = try resolveEngineOptions(
                engine: engine,
                configFile: configFile,
                assignments: engine == selected ? assignments : []
            )
            return EngineOptionsReport(
                engine: engine, options: options.resolved, passthrough: options.passthrough, error: nil)
        } catch let error as ValidationError {
            return EngineOptionsReport(engine: engine, options: [], error: error.message)
        } catch {
            return EngineOptionsReport(engine: engine, options: [], error: describeError(error))
        }
    }
}

// MARK: - Text output

private func printDoctorText(_ r: DoctorReport) {
    section("System")
    if r.osCompatible {
        ok("macOS \(r.osVersion) (≥ 26 required)")
    } else {
        fail("macOS \(r.osVersion) is too old; vo requires macOS 26+.")
    }
    ok("Hostname: \(r.hostname)")

    section("Speech (transcription)")
    let installedCount = r.speechLocales.filter { $0.installed }.count
    ok("\(installedCount) installed / \(r.speechLocales.count) supported")
    for loc in r.speechLocales {
        let mark = loc.installed
            ? "\u{001B}[32m✓\u{001B}[0m installed"
            : "  available"
        print("    \(mark)  \(loc.identifier)")
    }

    section("Translation")
    ok("\(r.translationLanguages.count) languages available on this device")
    print("    \(r.translationLanguages.joined(separator: ", "))")

    section("Foundation Models (Apple Intelligence)")
    if r.foundationModelsAvailable {
        ok("Foundation Models available on this device (ready for --summary)")
    } else {
        warn("Foundation Models unavailable: \(r.foundationModelsReason ?? "Unknown reason")")
    }

    section("Engine options")
    if let error = r.configError {
        fail(error)
    } else if r.configExists {
        ok("Config file: \(r.configPath)")
    } else {
        ok("Config file: \(r.configPath) (not found, so code defaults apply)")
    }
    ok("Engine: \(r.engine.flagValue) (\(r.engineSource.rawValue))")
    for engine in r.engineOptions {
        print("    \(engine.engine.rawValue)")
        if let error = engine.error {
            for line in error.split(separator: "\n") { info("    \(line)") }
        } else if engine.engine.passesOptionsThrough {
            if engine.options.isEmpty {
                info("  every option passes to the command as --key value")
            } else {
                // In utterance mode vo reads the segmenter and its endpointing keys.
                info("  vo reads these options, and the others pass to the command as --key value")
                printResolvedOptions(engine.options)
            }
            let keyWidth = engine.passthrough.map(\.key.count).max() ?? 0
            for option in engine.passthrough {
                let key = option.key.padding(toLength: keyWidth, withPad: " ", startingAt: 0)
                info("  \(key)  \(option.value) (\(option.source.rawValue))")
            }
        } else if engine.options.isEmpty {
            info("  no options")
        } else {
            printResolvedOptions(engine.options)
        }
    }

    section("Models")
    for engine in EngineKind.allCases {
        let reports = r.models.filter { $0.engine == engine }
        guard !reports.isEmpty else { continue }
        print("    \(engine.rawValue)")
        for report in reports {
            print("      \(modelMark(report.status)) \(modelSummaryLine(report))")
            if let path = report.path { info("    \(path)") }
        }
    }

    section("Input devices")
    if r.inputDevices.isEmpty {
        warn("No input devices found.")
    } else {
        let nameWidth = max(r.inputDevices.map { $0.name.count }.max() ?? 0, 4)
        for d in r.inputDevices {
            let marker = d.isDefault ? "\u{001B}[32m✓\u{001B}[0m default" : "          "
            let name = d.name.padding(toLength: nameWidth, withPad: " ", startingAt: 0)
            print("    \(marker)  \(name)  channels=\(d.channels)  uid=\(d.uid)")
        }
    }

    section("Audio processes")
    printAudioProcesses(r.audioProcesses)

    section("TCC permissions (best effort)")
    info("vo cannot directly query TCC. On first run it will prompt for:")
    info("  - Microphone")
    info("  - Speech Recognition")
    info("  - Audio Recording (Core Audio process tap for the speaker channel)")
    info("If launched from Terminal, those grants attach to Terminal.app.")

    section("Summary")
    if r.osCompatible {
        ok("Ready to run `vo`.")
    } else {
        fail("OS not compatible.")
    }
    for engine in r.engineOptions where engine.error != nil {
        warn("--engine \(engine.engine.rawValue) will fail until its options are fixed (see Engine options).")
    }
    if r.models.contains(where: { $0.engine == r.engine.kind && modelNeedsNetwork($0.status) }) {
        warn("The next --engine \(r.engine.kind.rawValue) run needs network access for its models (see Models).")
    }
}

private func printAudioProcesses(_ report: AudioProcessReport) {
    if report.responsibleLookup {
        ok("\(report.processes.count) processes have Core Audio objects. --speaker-app takes a bundle ID from the bundle or app column.")
    } else {
        warn("vo cannot tell which app a helper belongs to on this macOS, so --speaker-app matches only the bundle column.")
    }
    let bundleWidth = max(report.processes.map { $0.bundleID.count }.max() ?? 0, 6)
    let pidWidth = max(report.processes.map { String($0.pid).count }.max() ?? 0, 3)
    info("\("pid".padding(toLength: pidWidth, withPad: " ", startingAt: 0))  out  in   \("bundle".padding(toLength: bundleWidth, withPad: " ", startingAt: 0))  app")
    for p in report.processes {
        let pid = String(p.pid).padding(toLength: pidWidth, withPad: " ", startingAt: 0)
        let output = p.isRunningOutput ? "\u{001B}[32m●\u{001B}[0m  " : "·  "
        let input = p.isRunningInput ? "\u{001B}[32m●\u{001B}[0m  " : "·  "
        let bundle = (p.bundleID.isEmpty ? "-" : p.bundleID).padding(toLength: bundleWidth, withPad: " ", startingAt: 0)
        let app = p.responsibleBundleID.isEmpty || p.responsibleBundleID == p.bundleID ? "" : p.responsibleBundleID
        info("\(pid)  \(output)  \(input) \(bundle)  \(app)")
    }
    for app in report.speakerApps {
        let pids = app.pids.isEmpty ? "no process now, a run waits for one" : "pids \(app.pids.map(String.init).joined(separator: ", "))"
        let label = SpeakerAppTarget(bundleID: app.bundleID, name: app.name).label
        if app.installed {
            ok("--speaker-app \(label): \(pids)")
        } else {
            warn("--speaker-app \(label): no installed app has this name or bundle ID, \(pids)")
        }
    }
}

/// Whether the next run fetches or checks this model online.
func modelNeedsNetwork(_ status: ModelReport.Status) -> Bool {
    switch status {
    case .notInstalled, .incomplete, .needsCheck, .downloading: true
    case .installed, .unsupported, .external: false
    }
}

private func modelMark(_ status: ModelReport.Status) -> String {
    switch status {
    case .installed: "\u{001B}[32m✓\u{001B}[0m"
    case .unsupported: "\u{001B}[31m✗\u{001B}[0m"
    case .external: " "
    case .needsCheck, .incomplete, .notInstalled, .downloading: "\u{001B}[33m!\u{001B}[0m"
    }
}

// MARK: - JSON output

private func printDoctorJSON(_ r: DoctorReport) throws {
    var foundationModelsPayload: [String: Any] = [
        "available": r.foundationModelsAvailable
    ]
    if let reason = r.foundationModelsReason {
        foundationModelsPayload["reason"] = reason
    }

    var configPayload: [String: Any] = ["path": r.configPath, "exists": r.configExists]
    if let error = r.configError {
        configPayload["error"] = error
    }

    let payload: [String: Any] = [
        "system": [
            "os": r.osVersion,
            "hostname": r.hostname,
            "compatible": r.osCompatible
        ] as [String: Any],
        "speech": [
            "supportedCount": r.speechLocales.count,
            "installedCount": r.speechLocales.filter { $0.installed }.count,
            "locales": r.speechLocales.map { loc -> [String: Any] in
                ["locale": loc.identifier, "installed": loc.installed]
            }
        ] as [String: Any],
        "translation": [
            "languages": r.translationLanguages
        ] as [String: Any],
        "foundationModels": foundationModelsPayload,
        "config": configPayload,
        "engine": ["value": r.engine.flagValue, "source": r.engineSource.rawValue],
        "engines": Dictionary(uniqueKeysWithValues: r.engineOptions.map { ($0.engine.rawValue, enginePayload($0)) }),
        "models": r.models.map(modelPayload),
        "audioProcesses": r.audioProcesses.payload,
        "devices": r.inputDevices.map { d -> [String: Any] in
            [
                "id": Int(d.id),
                "uid": d.uid,
                "name": d.name,
                "channels": d.channels,
                "default": d.isDefault
            ]
        }
    ]
    let data = try JSONSerialization.data(
        withJSONObject: payload,
        options: [.prettyPrinted, .sortedKeys]
    )
    if let s = String(data: data, encoding: .utf8) {
        print(s)
    }
}

private func printResolvedOptions(_ options: [ResolvedEngineOption]) {
    let keyWidth = options.map(\.spec.key.count).max() ?? 0
    let valueWidth = options.map { "\($0.value) (\($0.source.rawValue))".count }.max() ?? 0
    for option in options {
        let key = option.spec.key.padding(toLength: keyWidth, withPad: " ", startingAt: 0)
        let value = "\(option.value) (\(option.source.rawValue))"
            .padding(toLength: valueWidth, withPad: " ", startingAt: 0)
        info("  \(key)  \(value)  default \(option.spec.defaultValue), \(option.spec.constraint). \(option.spec.summary)")
    }
}

private func enginePayload(_ report: EngineOptionsReport) -> [String: Any] {
    var payload: [String: Any] = ["options": report.options.map(optionPayload)]
    if report.engine.passesOptionsThrough {
        payload["passthrough"] = report.passthrough.map { option -> [String: Any] in
            ["key": option.key, "value": option.value, "source": option.source.rawValue]
        }
    }
    if let error = report.error {
        payload["error"] = error
    }
    return payload
}

private func optionPayload(_ option: ResolvedEngineOption) -> [String: Any] {
    var payload: [String: Any] = [
        "key": option.spec.key,
        "description": option.spec.summary,
        "default": option.spec.defaultValue.jsonObject,
        "value": option.value.jsonObject,
        "source": option.source.rawValue,
    ]
    switch option.spec.kind {
    case .double(_, let range):
        payload["type"] = "number"
        payload["min"] = jsonNumber(range.lowerBound)
        payload["max"] = jsonNumber(range.upperBound)
    case .int(_, let range):
        payload["type"] = "integer"
        payload["min"] = range.lowerBound
        payload["max"] = range.upperBound
    case .bool:
        payload["type"] = "boolean"
    case .choice(_, let allowed):
        payload["type"] = "string"
        payload["allowed"] = allowed
    }
    return payload
}

// MARK: - Formatting helpers

private func section(_ title: String) { print("\n\u{001B}[1m\(title)\u{001B}[0m") }
private func ok(_ s: String)   { print("  \u{001B}[32m✓\u{001B}[0m \(s)") }
private func warn(_ s: String) { print("  \u{001B}[33m!\u{001B}[0m \(s)") }
private func fail(_ s: String) { print("  \u{001B}[31m✗\u{001B}[0m \(s)") }
private func info(_ s: String) { print("    \(s)") }

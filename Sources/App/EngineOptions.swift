import ArgumentParser
import Foundation

/// One adjustable setting an engine declares in its `optionSchema`.
struct EngineOptionSpec: Sendable {
    enum Kind: Sendable, Equatable {
        case double(default: Double, range: ClosedRange<Double>)
        case int(default: Int, range: ClosedRange<Int>)
        case bool(default: Bool)
        case choice(default: String, allowed: [String])
    }

    /// Kebab-case, as written in the config file and in `--engine-option key=value`.
    let key: String
    let kind: Kind
    /// One line for `--doctor` and error messages.
    let summary: String

    var defaultValue: EngineOptionValue {
        switch kind {
        case .double(let value, _): .double(value)
        case .int(let value, _): .int(value)
        case .bool(let value): .bool(value)
        case .choice(let value, _): .string(value)
        }
    }

    /// What the option accepts, phrased to follow "takes".
    var constraint: String {
        switch kind {
        case .double(_, let range):
            "a number from \(formatOptionNumber(range.lowerBound)) to \(formatOptionNumber(range.upperBound))"
        case .int(_, let range):
            "an integer from \(range.lowerBound) to \(range.upperBound)"
        case .bool:
            "true or false"
        case .choice(_, let allowed):
            "one of \(allowed.joined(separator: ", "))"
        }
    }

    /// Parse a `--engine-option` value.
    func parse(_ text: String) throws(EngineOptionProblem) -> EngineOptionValue {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        switch kind {
        case .double(_, let range):
            guard let value = Double(trimmed), value.isFinite else { throw mismatch(got: "\"\(text)\"") }
            return try checked(.double(value), inRange: range.contains(value))
        case .int(_, let range):
            guard let value = Int(trimmed) else { throw mismatch(got: "\"\(text)\"") }
            return try checked(.int(value), inRange: range.contains(value))
        case .bool:
            switch trimmed {
            case "true": return .bool(true)
            case "false": return .bool(false)
            default: throw mismatch(got: "\"\(text)\"")
            }
        case .choice(_, let allowed):
            guard allowed.contains(trimmed) else { throw mismatch(got: "\"\(text)\"") }
            return .string(trimmed)
        }
    }

    /// Accept a value as `JSONSerialization` decoded it from the config file.
    func accept(json: Any) throws(EngineOptionProblem) -> EngineOptionValue {
        let scalar = JSONScalar(json)
        switch (kind, scalar) {
        case (.double(_, let range), .number(let value)):
            return try checked(.double(value), inRange: value.isFinite && range.contains(value))
        case (.int(_, let range), .number(let value)):
            guard value.rounded() == value, let integer = Int(exactly: value) else {
                throw mismatch(got: scalar.description)
            }
            return try checked(.int(integer), inRange: range.contains(integer))
        case (.bool, .bool(let value)):
            return .bool(value)
        case (.choice(_, let allowed), .string(let value)) where allowed.contains(value):
            return .string(value)
        default:
            throw mismatch(got: scalar.description)
        }
    }

    private func checked(_ value: EngineOptionValue, inRange: Bool) throws(EngineOptionProblem) -> EngineOptionValue {
        guard inRange else { throw mismatch(got: value.description) }
        return value
    }

    private func mismatch(got: String) -> EngineOptionProblem {
        EngineOptionProblem("\(key) takes \(constraint), got \(got).")
    }
}

/// Why a value was refused, without saying where it came from. The caller adds the
/// config file path or the `--engine-option` argument.
struct EngineOptionProblem: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

enum EngineOptionValue: Sendable, Equatable, CustomStringConvertible {
    case double(Double)
    case int(Int)
    case bool(Bool)
    case string(String)

    var description: String {
        switch self {
        case .double(let value): formatOptionNumber(value)
        case .int(let value): String(value)
        case .bool(let value): String(value)
        case .string(let value): value
        }
    }

    /// The value as `JSONSerialization` writes it, for `--doctor --json`.
    var jsonObject: Any {
        switch self {
        case .double(let value): jsonNumber(value)
        case .int(let value): value
        case .bool(let value): value
        case .string(let value): value
        }
    }
}

/// A Double that `JSONSerialization` writes in its shortest round-trip form. Written
/// as is, 0.4 comes out as 0.40000000000000002.
func jsonNumber(_ value: Double) -> NSDecimalNumber {
    NSDecimalNumber(string: String(value))
}

/// The layer an effective value came from, for an engine option and for the engine
/// itself (`resolveEngineSelection`). Each later case overrides the earlier ones.
enum EngineOptionSource: String, Sendable {
    case `default`
    case config
    case cli
}

struct ResolvedEngineOption: Sendable {
    let spec: EngineOptionSpec
    let value: EngineOptionValue
    let source: EngineOptionSource
}

/// One option of an engine with an open schema (`external`), kept as text because
/// only the engine's own command knows what it means.
struct PassthroughEngineOption: Sendable, Equatable {
    let key: String
    let value: String
    let source: EngineOptionSource
}

/// The effective options of one engine for one run, in schema order. An engine reads
/// them once, when it is constructed.
struct EngineOptions: Sendable {
    let engine: EngineKind
    let resolved: [ResolvedEngineOption]
    /// Set only for an engine that passes its options through. Config file keys come
    /// first in key order, then `--engine-option` keys in the order first given. A key
    /// set in both appears once, at its CLI position with its CLI value.
    var passthrough: [PassthroughEngineOption] = []

    /// The value of a key the engine's own schema declares. Asking for any other key
    /// is a programming error.
    func value(_ key: String) -> EngineOptionValue {
        guard let option = resolved.first(where: { $0.spec.key == key }) else {
            preconditionFailure("engine \(engine.rawValue) declares no option \(key)")
        }
        return option.value
    }

    func double(_ key: String) -> Double {
        guard case .double(let value) = value(key) else {
            preconditionFailure("option \(key) of engine \(engine.rawValue) is not a number")
        }
        return value
    }

    func string(_ key: String) -> String {
        guard case .string(let value) = value(key) else {
            preconditionFailure("option \(key) of engine \(engine.rawValue) is not text")
        }
        return value
    }
}

extension EngineKind {
    var optionSchema: [EngineOptionSpec] {
        switch self {
        case .apple: AppleEngine.optionSchema
        case .parakeet: ParakeetEngine.optionSchema
        case .whisperkit: WhisperKitEngine.optionSchema
        case .external: ExternalEngine.optionSchema
        }
    }

    /// The engine takes any key and leaves checking it to its command, which Escuta knows
    /// nothing about. Its schema stays empty.
    var passesOptionsThrough: Bool { self == .external }
}

/// The engine a run uses. `--engine` wins over the config file's `defaults.engine`,
/// which wins over parakeet. Resolved before the options and the `--src` / `--dst` rules,
/// which both depend on it. A nil `configFile` failed to load (`--doctor` reports it)
/// and sets no default.
func resolveEngineSelection(
    cli: EngineSelection?,
    configFile: EngineConfigFile?
) -> (selection: EngineSelection, source: EngineOptionSource) {
    if let cli { return (cli, .cli) }
    if let configured = configFile?.defaultEngine { return (configured, .config) }
    return (.parakeet, .default)
}

/// Combine the three layers for `engine`. Later layers win: the schema defaults, the
/// config file, then each `--engine-option key=value` in order.
func resolveEngineOptions(
    engine: EngineKind,
    configFile: EngineConfigFile,
    assignments: [String]
) throws -> EngineOptions {
    if engine.passesOptionsThrough {
        // The segmenter and its endpointing keys are Escuta's, the rest the command's.
        return try externalEngineOptions(
            try resolvePassthroughOptions(engine: engine, configFile: configFile, assignments: assignments),
            configPath: configFile.path
        )
    }
    let schema = engine.optionSchema
    var values = schema.map { (value: $0.defaultValue, source: EngineOptionSource.default) }
    for (key, value) in try configFile.values(for: engine) {
        if let index = schema.firstIndex(where: { $0.key == key }) {
            values[index] = (value, .config)
        }
    }
    for assignment in assignments {
        let (index, value) = try parseEngineOptionAssignment(assignment, engine: engine)
        values[index] = (value, .cli)
    }
    let options = EngineOptions(
        engine: engine,
        resolved: zip(schema, values).map { ResolvedEngineOption(spec: $0, value: $1.value, source: $1.source) }
    )
    try checkSegmenterOptions(options, configPath: configFile.path)
    return options
}

/// Config file values, then each `--engine-option key=value`. The last value of a key
/// wins and takes the position where the CLI first set it.
private func resolvePassthroughOptions(
    engine: EngineKind,
    configFile: EngineConfigFile,
    assignments: [String]
) throws -> [PassthroughEngineOption] {
    var options = try configFile.passthroughValues(for: engine).map {
        PassthroughEngineOption(key: $0.key, value: $0.value, source: .config)
    }
    for assignment in assignments {
        let flag = "--engine-option \(assignment)"
        guard let equals = assignment.firstIndex(of: "=") else {
            throw ValidationError("\(flag): expected key=value.")
        }
        let key = assignment[..<equals].trimmingCharacters(in: .whitespaces)
        if let problem = passthroughKeyProblem(key) {
            throw ValidationError("\(flag): \(problem)")
        }
        let option = PassthroughEngineOption(
            key: key, value: String(assignment[assignment.index(after: equals)...]), source: .cli)
        if let index = options.firstIndex(where: { $0.key == key }) {
            if options[index].source == .cli {
                options[index] = option
                continue
            }
            options.remove(at: index)
        }
        options.append(option)
    }
    return options
}

/// Keys Escuta sets itself on the command line of an external engine.
private let reservedPassthroughKeys: Set<String> = ["channel", "lang"]

/// Why `key` cannot become `--key` on an engine's command line, or nil when it can.
private func passthroughKeyProblem(_ key: String) -> String? {
    if key.isEmpty { return "the key is empty." }
    if key.hasPrefix("-") { return "write the key without leading dashes, Escuta adds \"--\"." }
    if key.contains(where: { $0.isWhitespace || $0 == "=" }) {
        return "the key \"\(key)\" contains a space or \"=\"."
    }
    if reservedPassthroughKeys.contains(key) {
        return "Escuta sets --\(key) itself, from the channel and --src."
    }
    return nil
}

/// One `--engine-option key=value`, checked against the engine's schema. Returns the
/// schema index of the key and the parsed value.
private func parseEngineOptionAssignment(
    _ assignment: String,
    engine: EngineKind
) throws -> (Int, EngineOptionValue) {
    let schema = engine.optionSchema
    let flag = "--engine-option \(assignment)"
    guard !schema.isEmpty else {
        throw ValidationError("\(flag): \(noOptionsReason(engine))")
    }
    guard let equals = assignment.firstIndex(of: "=") else {
        throw ValidationError(withOptionsHelp("\(flag): expected key=value.", engine: engine))
    }
    let key = assignment[..<equals].trimmingCharacters(in: .whitespaces)
    let text = String(assignment[assignment.index(after: equals)...])
    guard let index = schema.firstIndex(where: { $0.key == key }) else {
        throw ValidationError(withOptionsHelp("\(flag): \(unknownOptionReason(key, engine: engine))", engine: engine))
    }
    do {
        return (index, try schema[index].parse(text))
    } catch {
        throw ValidationError(withOptionsHelp("\(flag): \(error.reason)", engine: engine))
    }
}

private func noOptionsReason(_ engine: EngineKind) -> String {
    "engine \(engine.rawValue) has no options."
}

private func unknownOptionReason(_ key: String, engine: EngineKind) -> String {
    engine.optionSchema.isEmpty
        ? noOptionsReason(engine)
        : "engine \(engine.rawValue) has no option \"\(key)\"."
}

/// `reason` followed by the engine's options and what each accepts, so every option
/// error shows the valid keys. An engine without options has nothing to list.
private func withOptionsHelp(_ reason: String, engine: EngineKind) -> String {
    engine.optionSchema.isEmpty ? reason : "\(reason)\n\(engineOptionsHelp(engine))"
}

private func engineOptionsHelp(_ engine: EngineKind) -> String {
    let schema = engine.optionSchema
    let width = schema.map(\.key.count).max() ?? 0
    let lines = schema.map { spec in
        "  \(spec.key.padding(toLength: width, withPad: " ", startingAt: 0))  "
            + "\(spec.constraint), default \(spec.defaultValue). \(spec.summary)"
    }
    return (["Options of engine \(engine.rawValue):"] + lines).joined(separator: "\n")
}

/// `%g` keeps option numbers short ("0.5", "14", "0.256") in messages and `--doctor`.
func formatOptionNumber(_ value: Double) -> String {
    String(format: "%g", value)
}

// MARK: - Config file

/// `$ESCUTA_CONFIG` when set, otherwise `${XDG_CONFIG_HOME:-~/.config}/escuta/config.json`. An
/// empty variable counts as unset, as `${VAR:-default}` does in the shell.
func engineConfigFilePath(environment: [String: String], homeDirectory: String) -> String {
    if let path = environment["ESCUTA_CONFIG"], !path.isEmpty {
        return (path as NSString).expandingTildeInPath
    }
    let base: String
    if let xdg = environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
        base = (xdg as NSString).expandingTildeInPath
    } else {
        base = (homeDirectory as NSString).appendingPathComponent(".config")
    }
    return (base as NSString).appendingPathComponent("escuta/config.json")
}

/// The user's config file, `{"defaults": {"engine": "<engine>"}, "engines": {"<engine>":
/// {"<key>": <value>}}}`.
///
/// Other top-level keys are ignored, so a later section can be added without breaking an
/// older Escuta that reads the same file.
struct EngineConfigFile {
    let path: String
    let exists: Bool
    /// `defaults.engine`, the engine of a run without `--engine`.
    var defaultEngine: EngineSelection? = nil
    /// Each engine's section as decoded, checked only when that engine resolves its
    /// options.
    private let sections: [EngineKind: Any]

    /// Where this user's file is, from the process environment.
    static var userPath: String {
        let environment = ProcessInfo.processInfo.environment
        return engineConfigFilePath(
            environment: environment, homeDirectory: environment["HOME"] ?? NSHomeDirectory())
    }

    /// A missing file is no error and is not created. Every option keeps its default.
    static func load(path: String) throws -> EngineConfigFile {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            return EngineConfigFile(path: path, exists: false, sections: [:])
        }
        guard !isDirectory.boolValue else {
            throw AppError.invalidConfigFile(path: path, reason: "it is a directory, not a JSON file.")
        }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw AppError.invalidConfigFile(path: path, reason: "it could not be read (\(describeError(error))).")
        }
        return try parse(data, path: path)
    }

    static func parse(_ data: Data, path: String) throws -> EngineConfigFile {
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data)
        } catch {
            // JSONSerialization's localized text says only that the format is wrong. The
            // debug description says where.
            var detail = (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? describeError(error)
            if detail.hasSuffix(".") { detail.removeLast() }
            throw AppError.invalidConfigFile(path: path, reason: "it is not valid JSON (\(detail)).")
        }
        guard let object = root as? [String: Any] else {
            throw AppError.invalidConfigFile(path: path, reason: "the top level must be a JSON object, got \(JSONScalar(root)).")
        }
        let defaultEngine = try parseDefaults(object["defaults"], path: path)
        guard let enginesValue = object["engines"] else {
            return EngineConfigFile(path: path, exists: true, defaultEngine: defaultEngine, sections: [:])
        }
        guard let engines = enginesValue as? [String: Any] else {
            throw AppError.invalidConfigFile(
                path: path, reason: "\"engines\" must be an object keyed by engine name, got \(JSONScalar(enginesValue)).")
        }
        var sections: [EngineKind: Any] = [:]
        for (name, section) in engines {
            guard let engine = EngineKind(rawValue: name) else {
                let known = EngineKind.allCases.map(\.rawValue).joined(separator: ", ")
                throw AppError.invalidConfigFile(
                    path: path, reason: "\"engines\" names unknown engine \"\(name)\". Known engines: \(known).")
            }
            sections[engine] = section
        }
        return EngineConfigFile(path: path, exists: true, defaultEngine: defaultEngine, sections: sections)
    }

    /// The `defaults` section, what a flag means when it is not given. Checked on every
    /// run, since every run reads it.
    private static func parseDefaults(_ value: Any?, path: String) throws -> EngineSelection? {
        guard let value else { return nil }
        guard let defaults = value as? [String: Any] else {
            throw AppError.invalidConfigFile(
                path: path, reason: "\"defaults\" must be an object, got \(JSONScalar(value)).")
        }
        var engine: EngineSelection?
        for key in defaults.keys.sorted() {
            guard key == "engine" else {
                throw AppError.invalidConfigFile(
                    path: path, reason: "\"defaults\" has no key \"\(key)\". Known keys: engine.")
            }
            let raw = defaults[key]!
            guard case .string(let text) = JSONScalar(raw), let selection = EngineSelection(argument: text) else {
                let allowed = EngineSelection.allValueStrings.joined(separator: ", ")
                throw AppError.invalidConfigFile(
                    path: path, reason: "\"defaults\": engine takes one of \(allowed), got \(JSONScalar(raw)).")
            }
            engine = selection
        }
        return engine
    }

    /// The values the file sets for `engine`, each checked against its schema.
    ///
    /// Only this engine's section is checked key by key. A mistake in another engine's
    /// section should not stop a run that does not use that engine, so those sections
    /// are left alone until their own engine runs. Engine names are still checked for
    /// every run, in `parse`, so a misspelled engine is caught right away.
    func values(for engine: EngineKind) throws -> [String: EngineOptionValue] {
        guard let section = sections[engine] else { return [:] }
        let prefix = "engine \(engine.rawValue)"
        guard let options = section as? [String: Any] else {
            throw AppError.invalidConfigFile(
                path: path,
                reason: withOptionsHelp(
                    "\(prefix) must be an object of options, got \(JSONScalar(section)).", engine: engine))
        }
        let schema = engine.optionSchema
        var values: [String: EngineOptionValue] = [:]
        for key in options.keys.sorted() {
            guard let spec = schema.first(where: { $0.key == key }) else {
                throw AppError.invalidConfigFile(
                    path: path, reason: withOptionsHelp(unknownOptionReason(key, engine: engine), engine: engine))
            }
            do {
                values[key] = try spec.accept(json: options[key]!)
            } catch {
                throw AppError.invalidConfigFile(
                    path: path, reason: withOptionsHelp("\(prefix): \(error.reason)", engine: engine))
            }
        }
        return values
    }
}

extension EngineConfigFile {
    /// The values the file sets for an engine that passes its options through, as the
    /// text its command line gets, in key order. Strings stay as written, numbers in
    /// their shortest form, booleans as true or false.
    func passthroughValues(for engine: EngineKind) throws -> [(key: String, value: String)] {
        guard let section = sections[engine] else { return [] }
        let prefix = "engine \(engine.rawValue)"
        guard let options = section as? [String: Any] else {
            throw AppError.invalidConfigFile(
                path: path, reason: "\(prefix) must be an object of options, got \(JSONScalar(section)).")
        }
        return try options.keys.sorted().map { key in
            if let problem = passthroughKeyProblem(key) {
                throw AppError.invalidConfigFile(path: path, reason: "\(prefix): \(problem)")
            }
            switch JSONScalar(options[key]!) {
            case .string(let value):
                return (key, value)
            case .bool(let value):
                return (key, String(value))
            case .number(let value) where value.isFinite:
                if value.rounded() == value, let integer = Int(exactly: value) {
                    return (key, String(integer))
                }
                return (key, String(value))
            case let other:
                throw AppError.invalidConfigFile(
                    path: path, reason: "\(prefix): \(key) takes a string, a number or a boolean, got \(other).")
            }
        }
    }
}

/// A decoded JSON value reduced to what option checks need. `JSONSerialization` gives
/// booleans and numbers alike as NSNumber, and `as? Bool` accepts both, so booleans are
/// told apart by their CF type.
private enum JSONScalar: CustomStringConvertible {
    case bool(Bool)
    case number(Double)
    case string(String)
    case other(String)

    init(_ value: Any) {
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else {
                self = .number(number.doubleValue)
            }
        } else if let string = value as? String {
            self = .string(string)
        } else if value is [Any] {
            self = .other("an array")
        } else if value is [String: Any] {
            self = .other("an object")
        } else {
            self = .other("null")
        }
    }

    var description: String {
        switch self {
        case .bool(let value): String(value)
        case .number(let value): formatOptionNumber(value)
        case .string(let value): "\"\(value)\""
        case .other(let kind): kind
        }
    }
}

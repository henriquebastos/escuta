import Foundation

// The dependency kind. A run checks every dependency first and fetches the missing ones
// before any capture opens and before any component loads. So a component loads only
// from disk and knows nothing of downloads, notices or network errors.

/// Something a run needs before it starts: a model on disk, a speech asset, a
/// translation model, a command.
protocol Dependency: Sendable {
    /// Named in the download notice and in a fetch error.
    var name: String { get }
    /// True when it is there. False when it is missing and `fetch()` can get it. Throws
    /// when the run cannot have it at all, such as an unsupported locale, a translation
    /// model that only System Settings installs, or a missing command. Must only read,
    /// and quickly, because it runs before capture opens.
    func check() async throws -> Bool
    /// Gets the dependency. Called only after `check()` returned false.
    func fetch() async throws
}

extension Dependency {
    func fetch() async throws {
        preconditionFailure("\(name) cannot be fetched, so its check must throw when it is missing")
    }
}

/// Check every dependency, then fetch the missing ones in order, between one `download`
/// event that names them all, whose stderr line is the one notice, and one at the end. Every check runs before the first fetch, so a dependency the run
/// cannot have fails the run before any download. A network failure becomes
/// `AppError.dependencyUnreachable` with the dependency's name. Returns the names of the
/// fetched dependencies.
@discardableResult
func resolveDependencies(
    _ dependencies: [any Dependency],
    notify: (Event) -> Void = { report($0) }
) async throws -> [String] {
    var missing: [any Dependency] = []
    var seen: Set<String> = []
    for dependency in dependencies where seen.insert(dependency.name).inserted {
        if try await !dependency.check() { missing.append(dependency) }
    }
    guard !missing.isEmpty else { return [] }

    let names = missing.map(\.name)
    let started = ContinuousClock.now
    notify(.downloadStarted(names))
    for dependency in missing {
        do {
            try await dependency.fetch()
        } catch let error as URLError {
            throw AppError.dependencyUnreachable(name: dependency.name, underlying: error)
        }
    }
    notify(.downloadEnded(names, seconds: (ContinuousClock.now - started) / .seconds(1)))
    return names
}

/// "a", "a and b", "a, b and c".
func spokenList(_ items: [String]) -> String {
    guard items.count > 1 else { return items.first ?? "" }
    return items.dropLast().joined(separator: ", ") + " and " + items.last!
}

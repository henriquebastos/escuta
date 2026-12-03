import CryptoKit
import Foundation

/// `$HF_HUB_CACHE`, else `$HF_HOME/hub`, else `$XDG_CACHE_HOME/huggingface/hub`, else
/// `~/.cache/huggingface/hub`, the order of the Python huggingface_hub library and of
/// examples/engine-rs. An empty variable counts as unset.
func huggingFaceHubCacheDirectory(environment: [String: String], homeDirectory: String) -> URL {
    func set(_ name: String) -> String? {
        guard let value = environment[name], !value.isEmpty else { return nil }
        return (value as NSString).expandingTildeInPath
    }
    if let hub = set("HF_HUB_CACHE") { return URL(fileURLWithPath: hub, isDirectory: true) }
    let home: URL
    if let hfHome = set("HF_HOME") {
        home = URL(fileURLWithPath: hfHome, isDirectory: true)
    } else {
        let cache = set("XDG_CACHE_HOME") ?? (homeDirectory as NSString).appendingPathComponent(".cache")
        home = URL(fileURLWithPath: cache, isDirectory: true).appendingPathComponent("huggingface", isDirectory: true)
    }
    return home.appendingPathComponent("hub", isDirectory: true)
}

/// One repository of the Hugging Face Hub at one commit, as the Hub cache lays it out:
/// `models--<org>--<name>/blobs/<etag>` holds the content, and
/// `models--<org>--<name>/snapshots/<commit>/<path>` is a relative symlink to its blob.
/// The snapshot folder is named by the commit itself, so finding it needs neither the
/// `refs` folder nor the network.
struct HubRepoSnapshot: Sendable, Equatable {
    let repo: String
    /// A full commit hash. A branch name would let an upstream push change the model.
    let revision: String

    var cacheFolderName: String { "models--" + repo.replacingOccurrences(of: "/", with: "--") }

    func repoDirectory(hub: URL) -> URL {
        hub.appendingPathComponent(cacheFolderName, isDirectory: true)
    }

    func blobsDirectory(hub: URL) -> URL {
        repoDirectory(hub: hub).appendingPathComponent("blobs", isDirectory: true)
    }

    func directory(hub: URL) -> URL {
        repoDirectory(hub: hub)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
    }

    /// The symlink target of a snapshot file at `path`, relative to the folder that
    /// holds the link, as huggingface_hub writes it.
    static func blobLinkTarget(forPath path: String, blob: String) -> String {
        let depth = path.split(separator: "/").count - 1
        return String(repeating: "../", count: depth + 2) + "blobs/" + blob
    }
}

/// One file of a repository listing.
struct HubFile: Sendable, Equatable, Decodable {
    struct LFS: Sendable, Equatable, Decodable {
        /// SHA-256 of the content.
        let oid: String
        let size: Int
    }

    let type: String
    let path: String
    /// The git blob id, the SHA-1 of the blob header and the content.
    let oid: String
    let size: Int
    let lfs: LFS?

    /// The name of the file's blob in the cache, the ETag the Hub serves it with: the
    /// SHA-256 for an LFS file, the git blob id otherwise.
    var blobName: String { lfs?.oid ?? oid }
    var contentSize: Int { lfs?.size ?? size }
}

enum HubDownloadError: Error, CustomStringConvertible {
    case unreachable(URLError)
    case http(url: URL, status: Int)
    case checksumMismatch(path: String)
    case missingFiles(repo: String, folder: String)
    case offline(repo: String)

    var description: String {
        switch self {
        case .unreachable(let error):
            error.localizedDescription
        case .http(let url, let status):
            "\(url.absoluteString) answered HTTP \(status)."
        case .checksumMismatch(let path):
            "\(path) does not match its published checksum."
        case .missingFiles(let repo, let folder):
            "\(repo) lacks files in \(folder) at the pinned revision."
        case .offline(let repo):
            "\(repo) is not cached and HF_HUB_OFFLINE is set."
        }
    }
}

/// Fills a pinned snapshot in the Hugging Face Hub cache, so Escuta shares one copy of a
/// model with every other tool that asks for the same repository and revision.
struct HubDownloader: Sendable {
    let hub: URL
    /// `$HF_ENDPOINT`, else huggingface.co.
    let endpoint: URL
    /// `$HF_HUB_OFFLINE`, which forbids every network request.
    let offline: Bool
    let session: URLSession

    init(environment: [String: String] = ProcessInfo.processInfo.environment, session: URLSession = .shared) {
        hub = huggingFaceHubCacheDirectory(
            environment: environment, homeDirectory: environment["HOME"] ?? NSHomeDirectory())
        let configured = environment["HF_ENDPOINT"].flatMap { $0.isEmpty ? nil : URL(string: $0) }
        endpoint = configured ?? URL(string: "https://huggingface.co")!
        offline = ["1", "ON", "YES", "TRUE"].contains((environment["HF_HUB_OFFLINE"] ?? "").uppercased())
        self.session = session
    }

    /// The files of `snapshot` under `folder` ("" for the repository root), recursively.
    func listFiles(_ snapshot: HubRepoSnapshot, folder: String) async throws -> [HubFile] {
        var url = endpoint.appendingPathComponent("api/models")
        for component in snapshot.repo.split(separator: "/") { url.appendPathComponent(String(component)) }
        url.appendPathComponent("tree")
        url.appendPathComponent(snapshot.revision)
        for component in folder.split(separator: "/") { url.appendPathComponent(String(component)) }
        url = url.appending(queryItems: [URLQueryItem(name: "recursive", value: "true")])
        let data = try await get(url)
        return try JSONDecoder().decode([HubFile].self, from: data).filter { $0.type == "file" }
    }

    /// The folder `folder` of `snapshot`, one path component or "" for the repository
    /// root, with the files `include` selects. A folder that `isComplete` accepts is
    /// used as cached, with no network request. Otherwise the folder is listed at the
    /// pinned revision and each blob the cache lacks is downloaded and checked against
    /// its published checksum before it enters the cache. `notice` runs once, before the
    /// first download.
    func folder(
        _ snapshot: HubRepoSnapshot,
        folder: String,
        include: (HubFile) -> Bool,
        isComplete: (URL) -> Bool,
        notice: () -> Void
    ) async throws -> URL {
        precondition(!folder.contains("/"))
        let root = snapshot.directory(hub: hub)
        let target = folder.isEmpty ? root : root.appendingPathComponent(folder, isDirectory: true)
        if isComplete(target) { return target }
        guard !offline else { throw HubDownloadError.offline(repo: snapshot.repo) }

        let files = try await listFiles(snapshot, folder: folder).filter(include)
        let fileManager = FileManager.default
        // A new folder is linked under a temporary name and renamed when complete, so an
        // interrupted download never leaves a folder that looks cached. The temporary
        // folder sits at the target's depth, so the relative links stay valid.
        let staging: URL
        if folder.isEmpty || fileManager.fileExists(atPath: target.path) {
            staging = target
        } else {
            staging = root.appendingPathComponent(".\(folder).\(UUID().uuidString).incomplete", isDirectory: true)
        }
        let blobs = snapshot.blobsDirectory(hub: hub)
        try fileManager.createDirectory(at: blobs, withIntermediateDirectories: true)
        var announced = false
        for file in files {
            let blob = blobs.appendingPathComponent(file.blobName)
            if !fileManager.fileExists(atPath: blob.path) {
                if !announced {
                    notice()
                    announced = true
                }
                try await download(snapshot, file: file, to: blob)
            }
            let inFolder = folder.isEmpty ? file.path : String(file.path.dropFirst(folder.count + 1))
            let link = staging.appendingPathComponent(inFolder)
            try fileManager.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fileManager.removeItem(at: link)
            try fileManager.createSymbolicLink(
                atPath: link.path,
                withDestinationPath: HubRepoSnapshot.blobLinkTarget(forPath: file.path, blob: file.blobName))
        }
        if staging != target {
            do {
                try fileManager.moveItem(at: staging, to: target)
            } catch where fileManager.fileExists(atPath: target.path) {
                // Another Escuta finished the same folder first.
                try? fileManager.removeItem(at: staging)
            }
        }
        guard isComplete(target) else {
            throw HubDownloadError.missingFiles(repo: snapshot.repo, folder: folder.isEmpty ? "/" : folder)
        }
        return target
    }

    private func download(_ snapshot: HubRepoSnapshot, file: HubFile, to blob: URL) async throws {
        var url = endpoint
        for component in snapshot.repo.split(separator: "/") { url.appendPathComponent(String(component)) }
        url.appendPathComponent("resolve")
        url.appendPathComponent(snapshot.revision)
        for component in file.path.split(separator: "/") { url.appendPathComponent(String(component)) }
        guard !offline else { throw HubDownloadError.offline(repo: snapshot.repo) }
        let (temporary, response): (URL, URLResponse)
        do {
            (temporary, response) = try await session.download(from: url)
        } catch let error as URLError {
            throw HubDownloadError.unreachable(error)
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw HubDownloadError.http(url: url, status: http.statusCode)
        }
        guard try Self.matches(file, contentsOf: temporary) else {
            throw HubDownloadError.checksumMismatch(path: file.path)
        }
        // A unique name first, so a concurrent Escuta never sees a partial blob.
        let staged = blob.deletingLastPathComponent()
            .appendingPathComponent(".\(blob.lastPathComponent).\(UUID().uuidString).incomplete")
        try FileManager.default.moveItem(at: temporary, to: staged)
        do {
            try FileManager.default.moveItem(at: staged, to: blob)
        } catch where FileManager.default.fileExists(atPath: blob.path) {
            try? FileManager.default.removeItem(at: staged)
        }
    }

    private func get(_ url: URL) async throws -> Data {
        guard !offline else { throw HubDownloadError.offline(repo: url.path) }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(from: url)
        } catch let error as URLError {
            throw HubDownloadError.unreachable(error)
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw HubDownloadError.http(url: url, status: http.statusCode)
        }
        return data
    }

    /// Whether the content at `url` is `file`: its SHA-256 for an LFS file, its git blob
    /// id otherwise.
    static func matches(_ file: HubFile, contentsOf url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if let lfs = file.lfs {
            var hash = SHA256()
            while let chunk = try handle.read(upToCount: 1 << 22), !chunk.isEmpty { hash.update(data: chunk) }
            return hex(hash.finalize()) == lfs.oid
        }
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? -1
        var hash = Insecure.SHA1()
        hash.update(data: Data("blob \(size)\0".utf8))
        while let chunk = try handle.read(upToCount: 1 << 22), !chunk.isEmpty { hash.update(data: chunk) }
        return hex(hash.finalize()) == file.oid
    }

    private static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

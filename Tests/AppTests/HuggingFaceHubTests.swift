import Foundation
import Testing
@testable import App

@Suite("Hugging Face Hub cache")
struct HuggingFaceHubTests {
    private func hub(_ environment: [String: String]) -> String {
        huggingFaceHubCacheDirectory(environment: environment, homeDirectory: "/Users/me").path
    }

    /// The huggingface_hub order, with an empty variable counting as unset.
    @Test func cacheDirectoryFollowsHuggingFaceHub() {
        #expect(hub([:]) == "/Users/me/.cache/huggingface/hub")
        #expect(hub(["XDG_CACHE_HOME": "/x"]) == "/x/huggingface/hub")
        #expect(hub(["HF_HOME": "/h", "XDG_CACHE_HOME": "/x"]) == "/h/hub")
        #expect(hub(["HF_HUB_CACHE": "/c", "HF_HOME": "/h"]) == "/c")
        #expect(hub(["HF_HUB_CACHE": "", "HF_HOME": ""]) == "/Users/me/.cache/huggingface/hub")
        #expect(hub(["HF_HOME": "~/hf"]) == (NSString(string: "~/hf").expandingTildeInPath + "/hub"))
    }

    @Test func snapshotUsesTheCacheLayout() {
        let snapshot = HubRepoSnapshot(repo: "argmaxinc/whisperkit-coreml", revision: "abc")
        let root = URL(fileURLWithPath: "/c", isDirectory: true)
        #expect(snapshot.cacheFolderName == "models--argmaxinc--whisperkit-coreml")
        #expect(snapshot.directory(hub: root).path == "/c/models--argmaxinc--whisperkit-coreml/snapshots/abc")
        #expect(snapshot.blobsDirectory(hub: root).path == "/c/models--argmaxinc--whisperkit-coreml/blobs")
    }

    /// A link climbs out of its folders and the snapshot to the repository's blobs.
    @Test func blobLinksAreRelative() {
        #expect(HubRepoSnapshot.blobLinkTarget(forPath: "tokenizer.json", blob: "b") == "../../blobs/b")
        #expect(HubRepoSnapshot.blobLinkTarget(forPath: "m/A.mlmodelc/weights/weight.bin", blob: "b")
            == "../../../../../blobs/b")
    }

    @Test func listingDecodesLFSAndGitFiles() throws {
        let json = #"""
        [{"type":"directory","oid":"d","size":0,"path":"m/A.mlmodelc"},
         {"type":"file","oid":"0803b55b","size":135,"path":"m/A.mlmodelc/weights/weight.bin",
          "lfs":{"oid":"bcd0879f","size":16000000,"pointerSize":135}},
         {"type":"file","oid":"543fc73d","size":2200,"path":"m/config.json"}]
        """#
        let entries = try JSONDecoder().decode([HubFile].self, from: Data(json.utf8))
        let files = entries.filter { $0.type == "file" }
        #expect(files.map(\.blobName) == ["bcd0879f", "543fc73d"])
        #expect(files.map(\.contentSize) == [16_000_000, 2200])
    }

    /// An LFS file is checked by SHA-256, any other by its git blob id, the ids `git
    /// hash-object` and `sha256sum` give for "hello\n".
    @Test func downloadsAreCheckedAgainstTheirPublishedIds() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("escuta-hub-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("hello\n".utf8).write(to: url)
        let git = HubFile(type: "file", path: "a", oid: "ce013625030ba8dba906f756967f9e9ca394464a", size: 6, lfs: nil)
        let lfs = HubFile(
            type: "file", path: "a", oid: "x", size: 130,
            lfs: .init(oid: "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03", size: 6))
        #expect(try HubDownloader.matches(git, contentsOf: url))
        #expect(try HubDownloader.matches(lfs, contentsOf: url))
        try Data("hullo\n".utf8).write(to: url)
        #expect(try !HubDownloader.matches(git, contentsOf: url))
        #expect(try !HubDownloader.matches(lfs, contentsOf: url))
    }

    /// A complete cached folder is used as is, with no request, and a missing one under
    /// HF_HUB_OFFLINE fails without one.
    @Test func cachedFolderNeedsNoNetwork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("escuta-hub-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let downloader = HubDownloader(
            environment: ["HF_HUB_CACHE": root.path, "HF_HUB_OFFLINE": "1", "HF_ENDPOINT": "http://127.0.0.1:9"])
        let snapshot = HubRepoSnapshot(repo: "org/repo", revision: "rev")
        let cached = snapshot.directory(hub: root).appendingPathComponent("m")
        try FileManager.default.createDirectory(at: cached, withIntermediateDirectories: true)

        let found = try await downloader.folder(
            snapshot, folder: "m", include: { _ in true }, isComplete: { _ in true }, notice: {})
        #expect(found.standardizedFileURL == cached.standardizedFileURL)

        await #expect(throws: HubDownloadError.self) {
            try await downloader.folder(
                snapshot, folder: "other", include: { _ in true }, isComplete: { _ in false }, notice: {})
        }
    }
}

import Foundation
import Testing
@testable import App

/// A scratch Hugging Face Hub cache with real blobs and relative snapshot links.
private struct Hub {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("escuta-hub-\(UUID().uuidString)")

    /// Link `path` of `snapshot` to a blob of `bytes` bytes, as HubDownloader does.
    func link(_ snapshot: HubRepoSnapshot, _ path: String, bytes: Int, blob: String? = nil) throws {
        let blobName = blob ?? UUID().uuidString
        let blobURL = snapshot.blobsDirectory(hub: url).appendingPathComponent(blobName)
        try FileManager.default.createDirectory(at: blobURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: blobURL.path) {
            try Data(repeating: 0x2A, count: bytes).write(to: blobURL)
        }
        let link = snapshot.directory(hub: url).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: link.path, withDestinationPath: HubRepoSnapshot.blobLinkTarget(forPath: path, blob: blobName))
    }

    func installModel(_ model: WhisperKitModel, at snapshot: HubRepoSnapshot = whisperKitModelRepository, bytes: Int = 10) throws {
        for file in whisperModelRequiredFiles {
            try link(snapshot, "\(model.folder)/\(file)", bytes: bytes)
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

private let small = WhisperKitModel.named("small")!

@Suite("WhisperKit models for escuta --doctor")
struct WhisperKitModelReportTests {
    @Test func emptyCacheReportsBothAsNotInstalledAtTheirPinnedPaths() {
        let hub = Hub()
        defer { hub.remove() }
        let reports = whisperKitModelReports(model: small, hub: hub.url)
        #expect(reports.map(\.name) == ["Whisper small", "Whisper tokenizer"])
        #expect(reports.allSatisfy { $0.engine == .whisperkit && $0.status == .notInstalled && $0.sizeBytes == nil })
        #expect(reports[0].path == hub.url.path
            + "/models--argmaxinc--whisperkit-coreml/snapshots/\(whisperKitModelRepository.revision)/openai_whisper-small")
        #expect(reports[0].pinnedRevision == whisperKitModelRepository.revision)
        #expect(reports[0].cachedRevision == nil)
        #expect(reports[1].path == small.tokenizer.directory(hub: hub.url).path)
        #expect(reports[1].pinnedRevision == "973afd24965f72e36ca33b3055d56a652f456b4d")
        #expect(reports[1].format == "JSON, openai/whisper-small")
        // Reading never creates the cache.
        #expect(!FileManager.default.fileExists(atPath: hub.url.path))
    }

    /// The size follows the links to their blobs, which is where the bytes are.
    @Test func linkedModelIsInstalledWithItsBlobSize() throws {
        let hub = Hub()
        defer { hub.remove() }
        try hub.installModel(small, bytes: 10)
        for file in whisperTokenizerFiles {
            try hub.link(small.tokenizer, file, bytes: 100)
        }
        let reports = whisperKitModelReports(model: small, hub: hub.url)
        #expect(reports.map(\.status) == [.installed, .installed])
        #expect(reports[0].sizeBytes == Int64(10 * whisperModelRequiredFiles.count))
        #expect(reports[0].cachedRevision == whisperKitModelRepository.revision)
        #expect(reports[1].sizeBytes == 300)
        #expect(modelSummaryLine(reports[0]).hasPrefix("Whisper small, Core ML, argmaxinc/whisperkit-coreml. Installed, 90 B."))
    }

    @Test func missingFileOrDanglingLinkIsIncomplete() throws {
        let hub = Hub()
        defer { hub.remove() }
        try hub.installModel(small)
        let folder = whisperKitModelRepository.directory(hub: hub.url).appendingPathComponent(small.folder)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("TextDecoder.mlmodelc/weights/weight.bin"))
        let blob = folder.appendingPathComponent("AudioEncoder.mlmodelc/model.mil").resolvingSymlinksInPath()
        try FileManager.default.removeItem(at: blob)

        let report = whisperKitModelReports(model: small, hub: hub.url)[0]
        #expect(report.status == .incomplete)
        #expect(report.missing == ["AudioEncoder.mlmodelc/model.mil", "TextDecoder.mlmodelc/weights/weight.bin"])
        #expect(modelNeedsNetwork(report.status))
    }

    /// A copy at another commit is not what a run loads, so the model reads as not
    /// installed, with that commit as the cached revision.
    @Test func copyAtAnotherCommitIsNotInstalled() throws {
        let hub = Hub()
        defer { hub.remove() }
        let other = HubRepoSnapshot(repo: whisperKitModelRepository.repo, revision: "1111111111111111111111111111111111111111")
        try hub.installModel(small, at: other)
        let report = whisperKitModelReports(model: small, hub: hub.url)[0]
        #expect(report.status == .notInstalled)
        #expect(report.cachedRevision == other.revision)
        #expect(report.pinnedRevision == whisperKitModelRepository.revision)
    }

    @Test func resolvedSizeCountsEachBlobOnce() throws {
        let hub = Hub()
        defer { hub.remove() }
        let snapshot = HubRepoSnapshot(repo: "org/repo", revision: "r")
        try hub.link(snapshot, "a.bin", bytes: 7, blob: "same")
        try hub.link(snapshot, "b/c.bin", bytes: 7, blob: "same")
        try hub.link(snapshot, "d.bin", bytes: 5)
        let directory = snapshot.directory(hub: hub.url)
        #expect(resolvedDirectorySize(at: directory) == 12)
        #expect(directorySize(at: directory) == 0)
    }

    /// Doctor shows the model a run would load, from the config file or the flags.
    @Test func doctorShowsTheEffectiveModel() throws {
        let file = try EngineConfigFile.parse(
            Data(#"{"engines": {"whisperkit": {"model": "base"}}}"#.utf8), path: "/tmp/escuta-test/config.json")
        let configured = engineOptionsReports(configFile: file, selected: .parakeet, assignments: [])
        #expect(doctorWhisperKitModel(configured).id == "base")
        let flagged = engineOptionsReports(configFile: file, selected: .whisperkit, assignments: ["model=tiny"])
        #expect(doctorWhisperKitModel(flagged).id == "tiny")
        #expect(doctorWhisperKitModel(engineOptionsReports(configFile: nil, selected: .whisperkit, assignments: [])).id
            == WhisperKitEngine.defaultModel)
    }

    @Test func sileroIsTheSameFolderForBothVADEngines() {
        #expect(parakeetCachedModels.contains { $0.directory == sileroCachedModel.directory })
        #expect(sileroCachedModel.pinnedRevision == sileroModelRevision)
    }
}

import FluidAudio
import Foundation
import Speech
import Testing
@testable import App

/// A scratch folder laid out like a FluidAudio repository cache.
private struct CacheFolder {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("escuta-models-\(UUID().uuidString)")

    func write(_ relativePath: String, bytes: Int) throws {
        let file = url.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x2A, count: bytes).write(to: file)
    }

    /// A compiled Core ML bundle as a complete download leaves it.
    func writeBundle(_ name: String, bytes: Int) throws {
        try write("\(name)/coremldata.bin", bytes: bytes)
    }

    func writeMarker(_ revision: String) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try (revision + "\n").write(to: url.appendingPathComponent(".fluidaudio-revision"), atomically: true, encoding: .utf8)
    }

    func spec(pinned: String? = "abc") -> CachedModelSpec {
        CachedModelSpec(
            name: "Model", format: "Core ML", directory: url,
            requiredEntries: ["A.mlmodelc", "vocab.json"], pinnedRevision: pinned)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

@Suite("Model inventory for escuta --doctor")
struct ModelInventoryTests {
    @Test func byteCountUsesDecimalUnits() {
        #expect(formatByteCount(0) == "0 B")
        #expect(formatByteCount(999) == "999 B")
        #expect(formatByteCount(1000) == "1.0 kB")
        #expect(formatByteCount(1_900_000) == "1.9 MB")
        #expect(formatByteCount(483_412_345) == "483.4 MB")
        #expect(formatByteCount(2_500_000_000) == "2.5 GB")
    }

    /// A value that rounds up to 1000 of a unit moves to the next unit, so the text
    /// never reads `1000.0 kB`.
    @Test func byteCountRoundsIntoTheNextUnit() {
        #expect(formatByteCount(999_960) == "1.0 MB")
        #expect(formatByteCount(999_940) == "999.9 kB")
    }

    @Test func directorySizeCountsNestedAndHiddenFiles() throws {
        let folder = CacheFolder()
        defer { folder.remove() }
        try folder.write("a.bin", bytes: 10)
        try folder.write("nested/b.bin", bytes: 20)
        try folder.writeMarker("abc")  // 4 bytes with the newline
        #expect(directorySize(at: folder.url) == 34)
    }

    @Test func directorySizeDoesNotFollowLinks() throws {
        let folder = CacheFolder()
        defer { folder.remove() }
        try folder.write("a.bin", bytes: 10)
        try FileManager.default.createSymbolicLink(
            at: folder.url.appendingPathComponent("link.bin"), withDestinationURL: folder.url.appendingPathComponent("a.bin"))
        #expect(directorySize(at: folder.url) == 10)
    }

    @Test func directorySizeOfAMissingFolderIsNil() {
        #expect(directorySize(at: CacheFolder().url) == nil)
    }

    @Test func missingFolderIsNotInstalled() {
        let folder = CacheFolder()
        let report = inspectCachedModel(folder.spec(), engine: .parakeet)
        #expect(report.status == .notInstalled)
        #expect(report.path == folder.url.path)
        #expect(report.sizeBytes == nil)
        #expect(report.cachedRevision == nil)
        #expect(report.pinnedRevision == "abc")
    }

    @Test func completeFolderAtThePinnedRevisionIsInstalled() throws {
        let folder = CacheFolder()
        defer { folder.remove() }
        try folder.writeBundle("A.mlmodelc", bytes: 100)
        try folder.write("vocab.json", bytes: 50)
        try folder.writeMarker("abc")
        let report = inspectCachedModel(folder.spec(), engine: .parakeet)
        #expect(report.status == .installed)
        #expect(report.sizeBytes == 154)
        #expect(report.cachedRevision == "abc")
        #expect(report.missing.isEmpty)
        #expect(report.note == nil)
    }

    /// FluidAudio treats a cache without the marker, or with another revision, as cold,
    /// and checks it online on the next run.
    @Test func folderWithoutTheMarkerOrAnotherRevisionNeedsCheck() throws {
        let folder = CacheFolder()
        defer { folder.remove() }
        try folder.writeBundle("A.mlmodelc", bytes: 1)
        try folder.write("vocab.json", bytes: 1)
        #expect(inspectCachedModel(folder.spec(), engine: .parakeet).status == .needsCheck)
        try folder.writeMarker("def")
        let report = inspectCachedModel(folder.spec(), engine: .parakeet)
        #expect(report.status == .needsCheck)
        #expect(report.cachedRevision == "def")
    }

    @Test func unpinnedModelNeedsNoMarker() throws {
        let folder = CacheFolder()
        defer { folder.remove() }
        try folder.writeBundle("A.mlmodelc", bytes: 1)
        try folder.write("vocab.json", bytes: 1)
        #expect(inspectCachedModel(folder.spec(pinned: nil), engine: .parakeet).status == .installed)
    }

    /// A bundle without `coremldata.bin` is what an interrupted download leaves.
    @Test func bundleWithoutCoreMLDataIsIncomplete() throws {
        let folder = CacheFolder()
        defer { folder.remove() }
        try folder.write("A.mlmodelc/weights/weight.bin", bytes: 1)
        try folder.writeMarker("abc")
        let report = inspectCachedModel(folder.spec(), engine: .parakeet)
        #expect(report.status == .incomplete)
        #expect(report.missing == ["A.mlmodelc", "vocab.json"])
    }

    @Test func partialDownloadIsIncomplete() throws {
        let folder = CacheFolder()
        defer { folder.remove() }
        try folder.writeBundle("A.mlmodelc", bytes: 1)
        try folder.write("vocab.json", bytes: 1)
        try folder.write("A.mlmodelc/weights/weight.bin.partial", bytes: 1)
        try folder.writeMarker("abc")
        let report = inspectCachedModel(folder.spec(), engine: .parakeet)
        #expect(report.status == .incomplete)
        #expect(report.missing.isEmpty)
    }

    /// Inspection must leave the cache as it found it, since a lost cache costs a
    /// download of hundreds of megabytes.
    @Test func inspectionChangesNothingOnDisk() throws {
        let folder = CacheFolder()
        defer { folder.remove() }
        try folder.write("A.mlmodelc/weights/weight.bin.partial", bytes: 3)
        try folder.write("stale.bin", bytes: 5)
        try folder.writeMarker("old")
        let before = try FileManager.default.subpathsOfDirectory(atPath: folder.url.path).sorted()
        _ = inspectCachedModel(folder.spec(), engine: .parakeet)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: folder.url.path).sorted() == before)
        #expect(directorySize(at: folder.url) == 12)
    }

    /// The parakeet entries name the folders FluidAudio loads from and every file a run
    /// needs, the 32 ms Silero model Escuta loads itself included.
    @Test func parakeetModelsPointAtTheFluidAudioCache() {
        let names = parakeetCachedModels.map(\.name)
        #expect(names == ["Parakeet TDT 0.6b v3", "Silero VAD v6.0, 32 ms windows"])
        let asr = parakeetCachedModels[0]
        #expect(asr.directory.path.hasSuffix("FluidAudio/Models/parakeet-tdt-0.6b-v3"))
        #expect(asr.requiredEntries.isSuperset(of: [
            "Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecisionv3.mlmodelc",
            "parakeet_vocab.json",
        ]))
        #expect(asr.pinnedRevision == parakeetModelRevisions[Repo.parakeetV3.remotePath])
        let vad = parakeetCachedModels[1]
        #expect(vad.directory.path.hasSuffix("FluidAudio/Models/silero-vad"))
        #expect(vad.requiredEntries.isSuperset(of: [
            "silero-vad-unified-v6.0.0.mlmodelc", "silero-vad-unified-256ms-v6.2.1.mlmodelc",
        ]))
        #expect(vad.pinnedRevision == parakeetModelRevisions[Repo.vad.remotePath])
    }

    @Test func appleStatusMapsToReportStatus() {
        #expect(appleModelReport(locale: "en-US", installed: false, status: .installed).status == .installed)
        #expect(appleModelReport(locale: "en-US", installed: false, status: .supported).status == .notInstalled)
        #expect(appleModelReport(locale: "en-US", installed: false, status: .downloading).status == .downloading)
        #expect(appleModelReport(locale: "en-US", installed: false, status: .unsupported).status == .unsupported)
        #expect(appleModelReport(locale: "xx-XX", installed: false, status: nil).status == .unsupported)
        let report = appleModelReport(locale: "ja-JP", installed: true, status: .installed)
        #expect(report.locale == "ja-JP")
        #expect(report.path == nil)
        #expect(report.sizeBytes == nil)
        #expect(report.assetInventoryStatus == "installed")
    }

    /// A run skips the download for a locale in `installedLocales`, so that list decides,
    /// and `AssetInventory`'s own answer stays visible beside it.
    @Test func installedLocaleWinsOverAssetInventory() {
        let report = appleModelReport(locale: "en-US", installed: true, status: .supported)
        #expect(report.status == .installed)
        #expect(report.assetInventoryStatus == "supported")
        #expect(report.note == nil)
        #expect(modelSummaryLine(report)
            == "SpeechTranscriber model (en-US), Apple speech asset, managed by macOS. Installed. AssetInventory reports supported.")
        #expect(modelPayload(report)["assetInventoryStatus"] as? String == "supported")
    }

    @Test func summaryLineCarriesStatusSizeAndNote() {
        var report = ModelReport(
            engine: .parakeet, name: "Parakeet TDT 0.6b v3", format: "Core ML, int8 encoder", status: .installed,
            path: "/x", sizeBytes: 483_412_345)
        #expect(modelSummaryLine(report) == "Parakeet TDT 0.6b v3, Core ML, int8 encoder. Installed, 483.4 MB.")
        report.status = .incomplete
        report.missing = ["A.mlmodelc"]
        report.note = "The next run downloads the missing files."
        #expect(modelSummaryLine(report)
            == "Parakeet TDT 0.6b v3, Core ML, int8 encoder. Incomplete, 483.4 MB. Missing A.mlmodelc. The next run downloads the missing files.")
        let apple = appleModelReport(locale: "pt-BR", installed: true, status: .installed)
        #expect(modelSummaryLine(apple) == "SpeechTranscriber model (pt-BR), Apple speech asset, managed by macOS. Installed.")
        #expect(modelSummaryLine(externalModelReport()) == externalModelReport().note)
    }

    @Test func notInstalledAssetLineDoesNotRepeatAssetInventory() {
        let report = appleModelReport(locale: "ja-JP", installed: false, status: .supported)
        #expect(modelSummaryLine(report)
            == "SpeechTranscriber model (ja-JP), Apple speech asset, managed by macOS. Not installed. A run with this --src downloads it.")
    }

    @Test func doctorReportsTheGivenSourceLocales() {
        #expect(doctorSpeechLocales(src: "ja-JP, en-US,") == ["ja-JP", "en-US"])
        #expect(doctorSpeechLocales(src: nil) == [systemDefaultSourceLocale()])
        #expect(doctorSpeechLocales(src: " ") == [systemDefaultSourceLocale()])
    }

    /// The summary warns about the effective engine only when its next run goes online.
    @Test func onlyMissingOrUncheckedModelsNeedNetwork() {
        let online = ModelReport.Status.allCases.filter(modelNeedsNetwork)
        #expect(online == [.needsCheck, .incomplete, .notInstalled, .downloading])
    }

    @Test func payloadOmitsAbsentValues() throws {
        let apple = modelPayload(appleModelReport(locale: "en-US", installed: true, status: .installed))
        #expect(Set(apple.keys) == ["engine", "name", "format", "status", "locale", "assetInventoryStatus"])
        #expect(apple["status"] as? String == "installed")
        #expect(apple["engine"] as? String == "apple")

        let external = modelPayload(externalModelReport())
        #expect(Set(external.keys) == ["engine", "name", "format", "status", "note"])
        #expect(external["status"] as? String == "external")
    }

    @Test func payloadCarriesPathSizeRevisionAndMissing() throws {
        let report = ModelReport(
            engine: .parakeet, name: "M", format: "Core ML", status: .incomplete, path: "/x", sizeBytes: 7,
            pinnedRevision: "abc", cachedRevision: "def", missing: ["A.mlmodelc"], note: "n")
        let payload = modelPayload(report)
        #expect(payload["status"] as? String == "incomplete")
        #expect(payload["path"] as? String == "/x")
        #expect(payload["sizeBytes"] as? Int64 == 7)
        let revision = try #require(payload["revision"] as? [String: Any])
        #expect(revision["pinned"] as? String == "abc")
        #expect(revision["cached"] as? String == "def")
        #expect(payload["missing"] as? [String] == ["A.mlmodelc"])
        #expect(JSONSerialization.isValidJSONObject(payload))
    }

    @Test func statusNamesAreStableForJSON() {
        let names = ModelReport.Status.allCases.map(\.rawValue)
        #expect(names == [
            "installed", "needs-check", "incomplete", "not-installed", "downloading", "unsupported", "external",
        ])
    }
}

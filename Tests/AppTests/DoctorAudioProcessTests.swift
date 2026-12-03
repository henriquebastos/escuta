import Foundation
import Testing
@testable import App

private let idleChrome = AudioProcess(pid: 9, bundleID: "com.google.Chrome", responsiblePID: 9, responsibleBundleID: "com.google.Chrome", isRunningOutput: false, isRunningInput: false)
private let chromeAudio = AudioProcess(pid: 12, bundleID: "com.google.Chrome.helper", responsiblePID: 9, responsibleBundleID: "com.google.Chrome", isRunningOutput: true, isRunningInput: false)
private let safariGPU = AudioProcess(pid: 20, bundleID: "com.apple.WebKit.GPU", responsiblePID: 19, responsibleBundleID: "com.apple.Safari", isRunningOutput: true, isRunningInput: false)
private let say = AudioProcess(pid: 30, bundleID: "", responsiblePID: nil, responsibleBundleID: "", isRunningOutput: false, isRunningInput: true)
private let ownProcess = AudioProcess(pid: 40, bundleID: "", responsiblePID: 9, responsibleBundleID: "com.google.Chrome", isRunningOutput: false, isRunningInput: false)

private func report(speakerApps: [SpeakerAppTarget]) -> AudioProcessReport {
    AudioProcessReport(
        processes: [say, safariGPU, idleChrome, ownProcess, chromeAudio],
        responsibleLookup: true,
        speakerApps: speakerApps,
        excluded: [30, 40],
        ownPID: 40,
        isInstalled: { $0 != "com.example.Missing" }
    )
}

/// The payload as a JSON reader sees it.
private func json(_ report: AudioProcessReport) throws -> [String: Any] {
    let data = try JSONSerialization.data(withJSONObject: report.payload, options: [.sortedKeys])
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Suite("Doctor audio processes")
struct DoctorAudioProcessTests {
    @Test func playingProcessesComeFirstThenByPid() {
        #expect(report(speakerApps: []).processes.map(\.pid) == [12, 20, 9, 30])
    }

    @Test func doctorLeavesOutOnlyItsOwnProcess() throws {
        let pids = try #require(try json(report(speakerApps: []))["processes"] as? [[String: Any]]).map { $0["pid"] as? Int }
        #expect(!pids.contains(40))
        // An excluded pid, as from ESCUTA_TAP_EXCLUDE_PIDS, is a real process and stays listed.
        #expect(pids.contains(30))
    }

    @Test func eachProcessHasItsFieldsAndNullForWhatItLacks() throws {
        let processes = try #require(try json(report(speakerApps: []))["processes"] as? [[String: Any]])
        let safari = try #require(processes.first { $0["pid"] as? Int == 20 })
        #expect(safari["bundleID"] as? String == "com.apple.WebKit.GPU")
        #expect(safari["responsiblePID"] as? Int == 19)
        #expect(safari["responsibleBundleID"] as? String == "com.apple.Safari")
        #expect(safari["runningOutput"] as? Bool == true)
        #expect(safari["runningInput"] as? Bool == false)
        let sayProcess = try #require(processes.first { $0["pid"] as? Int == 30 })
        #expect(sayProcess["bundleID"] is NSNull)
        #expect(sayProcess["responsiblePID"] is NSNull)
        #expect(sayProcess["responsibleBundleID"] is NSNull)
        #expect(sayProcess["runningInput"] as? Bool == true)
    }

    @Test func withoutSpeakerAppsThereIsNoSpeakerAppsKey() throws {
        let payload = try json(report(speakerApps: []))
        #expect(payload["speakerApps"] == nil)
        #expect(payload["responsibleLookup"] as? Bool == true)
    }

    @Test func eachSpeakerAppShowsWhatARunWouldTapNow() throws {
        let targets = [SpeakerAppTarget(bundleID: "com.google.Chrome", name: "Google Chrome"), SpeakerAppTarget(bundleID: "com.apple.Safari"), SpeakerAppTarget(bundleID: "com.example.Missing")]
        let apps = try #require(try json(report(speakerApps: targets))["speakerApps"] as? [[String: Any]])
        #expect(apps.map { $0["bundleID"] as? String } == ["com.google.Chrome", "com.apple.Safari", "com.example.Missing"])
        #expect(apps[0]["name"] as? String == "Google Chrome")
        #expect(apps[1]["name"] is NSNull)
        // Escuta itself (pid 40) is charged to Chrome here but never tapped.
        #expect(apps[0]["pids"] as? [Int] == [9, 12])
        #expect(apps[1]["pids"] as? [Int] == [20])
        #expect(apps[2]["pids"] as? [Int] == [])
        #expect(apps.map { $0["installed"] as? Bool } == [true, true, false])
    }
}

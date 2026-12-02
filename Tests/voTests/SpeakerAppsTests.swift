import CoreAudio
import ArgumentParser
import Foundation
import Testing
@testable import vo

// The Chrome, Safari and terminal shapes were recorded on macOS 26.6 (docs/app-tap.md).
// The Mail and Zoom shapes follow the same rules and are not recorded.
private let chromeAudioService = AudioProcess(pid: 10, bundleID: "com.google.Chrome.helper", responsiblePID: 9, responsibleBundleID: "com.google.Chrome", isRunningOutput: true, isRunningInput: false)
private let chromeMain = AudioProcess(pid: 9, bundleID: "com.google.Chrome", responsiblePID: 9, responsibleBundleID: "com.google.Chrome", isRunningOutput: false, isRunningInput: false)
private let safariGPU = AudioProcess(pid: 20, bundleID: "com.apple.WebKit.GPU", responsiblePID: 19, responsibleBundleID: "com.apple.Safari", isRunningOutput: true, isRunningInput: false)
private let mailGPU = AudioProcess(pid: 30, bundleID: "com.apple.WebKit.GPU", responsiblePID: 29, responsibleBundleID: "com.apple.mail", isRunningOutput: true, isRunningInput: false)
private let zoomHelper = AudioProcess(pid: 40, bundleID: "us.zoom.CptHost", responsiblePID: 39, responsibleBundleID: "us.zoom.xos", isRunningOutput: true, isRunningInput: true)
private let terminalSay = AudioProcess(pid: 50, bundleID: "", responsiblePID: 49, responsibleBundleID: "dev.herdr.core", isRunningOutput: true, isRunningInput: false)
private let chromeLookalike = AudioProcess(pid: 60, bundleID: "com.google.ChromeX", responsiblePID: 60, responsibleBundleID: "com.google.ChromeX", isRunningOutput: true, isRunningInput: false)
private let noResponsibleLookup = AudioProcess(pid: 70, bundleID: "com.apple.WebKit.GPU", responsiblePID: nil, responsibleBundleID: "", isRunningOutput: true, isRunningInput: false)

private let everyProcess = [chromeAudioService, chromeMain, safariGPU, mailGPU, zoomHelper, terminalSay, chromeLookalike, noResponsibleLookup]

@Suite("Speaker app process matching")
struct SpeakerAppMatchingTests {
    @Test func ownBundleIDMatchesItselfAndItsDotChildren() {
        #expect(speakerApp(of: chromeMain, in: ["com.google.Chrome"]) == "com.google.Chrome")
        #expect(speakerApp(of: chromeAudioService, in: ["com.google.Chrome"]) == "com.google.Chrome")
    }

    @Test func caseIsIgnoredAndTheGivenIDIsReported() {
        #expect(speakerApp(of: chromeAudioService, in: ["COM.GOOGLE.CHROME"]) == "COM.GOOGLE.CHROME")
        #expect(speakerApp(of: safariGPU, in: ["com.apple.safari"]) == "com.apple.safari")
        #expect(speakerApp(of: chromeLookalike, in: ["COM.google.chrome"]) == nil)
    }

    @Test func aLongerNameIsNotADotChild() {
        #expect(speakerApp(of: chromeLookalike, in: ["com.google.Chrome"]) == nil)
        #expect(speakerApp(of: chromeAudioService, in: ["com.google.Chr"]) == nil)
    }

    @Test func aSharedXPCServiceMatchesOnlyItsResponsibleApp() {
        #expect(speakerApp(of: safariGPU, in: ["com.apple.Safari"]) == "com.apple.Safari")
        #expect(speakerApp(of: mailGPU, in: ["com.apple.Safari"]) == nil)
    }

    @Test func aHelperOutsideTheAppsNameMatchesByResponsibleApp() {
        #expect(speakerApp(of: zoomHelper, in: ["us.zoom.xos"]) == "us.zoom.xos")
    }

    @Test func withoutTheResponsibleLookupOnlyTheOwnBundleIDMatches() {
        #expect(speakerApp(of: noResponsibleLookup, in: ["com.apple.Safari"]) == nil)
        #expect(speakerApp(of: noResponsibleLookup, in: ["com.apple.WebKit"]) == "com.apple.WebKit")
    }

    @Test func aProcessWithoutABundleMatchesThroughItsTerminal() {
        #expect(speakerApp(of: terminalSay, in: ["com.google.Chrome"]) == nil)
        #expect(speakerApp(of: terminalSay, in: ["dev.herdr.core"]) == "dev.herdr.core")
    }

    @Test func pidsAreSortedAndLeaveOutTheExcluded() {
        let pids = speakerAppPIDs(everyProcess, apps: ["com.apple.Safari", "com.google.Chrome"], excluding: [9])
        #expect(pids == [10, 20])
        #expect(speakerAppPIDs(everyProcess, apps: ["com.google.Chrome"], excluding: []) == [9, 10])
    }
}

@Suite("Speaker app tap rebuild decision")
struct SpeakerAppRebuildTests {
    @Test func anAddedPidNeedsARebuild() {
        #expect(speakerAppPIDsToAdd(tapped: [1, 2], matched: [1, 2, 3]) == [3])
        #expect(speakerAppPIDsToAdd(tapped: [], matched: [4]) == [4])
    }

    @Test func aPidThatLeftNeedsNone() {
        #expect(speakerAppPIDsToAdd(tapped: [1, 2], matched: [2]) == [])
        #expect(speakerAppPIDsToAdd(tapped: [1, 2], matched: [1, 2]) == [])
        #expect(speakerAppPIDsToAdd(tapped: [1], matched: []) == [])
    }

    @Test func aReplacedPidNeedsARebuildForTheNewOne() {
        #expect(speakerAppPIDsToAdd(tapped: [1, 2], matched: [2, 5]) == [5])
    }

    @Test func aPidWithoutAnObjectIsNotTappedSoItsLaterObjectIsAdded() {
        let tapped = tappableProcesses([1, 2, 3]) { $0 == 2 ? nil : AudioObjectID(100 + $0) }
        #expect(tapped.map(\.pid) == [1, 3])
        #expect(tapped.map(\.object) == [101, 103])
        #expect(speakerAppPIDsToAdd(tapped: tapped.map(\.pid), matched: [1, 2, 3]) == [2])
    }

    @Test func theWaitingNoticeIsPrintedOncePerRun() {
        let log = Lines()
        let processes = ProcessList([terminalSay])
        let apps = SpeakerApps(apps: ["com.google.Chrome"], excluded: [], listProcesses: { processes.current }, progress: log.append)
        #expect(apps.pidsToTap() == [])
        #expect(apps.pidsToTap() == [])
        #expect(log.all == ["vo: no audio process of com.google.Chrome is running yet. The speaker channel waits for one."])
    }

    @Test func aNewProcessIsFoundWithItsApp() {
        let processes = ProcessList([chromeMain])
        let apps = SpeakerApps(apps: ["com.apple.Safari", "com.google.Chrome"], excluded: [], listProcesses: { processes.current }, progress: { _ in })
        let tapped = apps.pidsToTap()
        #expect(tapped == [9])

        processes.current = [chromeMain, terminalSay, mailGPU]
        #expect(apps.addition(tapped: tapped) == nil)

        processes.current = [chromeMain, chromeAudioService, safariGPU]
        #expect(apps.addition(tapped: tapped) == SpeakerAppsAddition(pids: [10, 20], apps: ["com.apple.Safari", "com.google.Chrome"]))
    }

    @Test func anUpdateIsAnnouncedWithoutAChangeTime() {
        let log = Lines()
        let apps = SpeakerApps(apps: ["com.google.Chrome"], excluded: [], listProcesses: { [] }, progress: log.append)
        apps.announce(SpeakerAppsAddition(pids: [10], apps: ["com.google.Chrome"]), rebuilding: false)
        #expect(log.all == ["vo: com.google.Chrome started audio process 10. Added to the speaker tap."])
        #expect(apps.takeSecondsSinceChange() == nil)
    }

    @Test func aRebuildIsAnnouncedWithItsChangeTime() {
        let log = Lines()
        let apps = SpeakerApps(apps: ["com.apple.Safari", "com.google.Chrome"], excluded: [], listProcesses: { [] }, progress: log.append)
        apps.announce(SpeakerAppsAddition(pids: [10, 20], apps: ["com.apple.Safari", "com.google.Chrome"]), rebuilding: true)
        #expect(log.all == ["vo: com.apple.Safari, com.google.Chrome started audio process 10, 20. Rebuilding the speaker tap."])
        #expect(apps.takeSecondsSinceChange() != nil)
        #expect(apps.takeSecondsSinceChange() == nil)
    }

    @Test func excludedPidsAreNeverAdded() {
        let processes = ProcessList([])
        let apps = SpeakerApps(apps: ["com.google.Chrome"], excluded: [10], listProcesses: { processes.current }, progress: { _ in })
        processes.current = [chromeAudioService]
        #expect(apps.addition(tapped: []) == nil)
    }

    @Test func aSpeakerAppRebuildSaysNothingOnSuccess() {
        let notices = ReopenNotices(channel: .speaker, change: .speakerApps)
        #expect(notices.reopened == nil)
        #expect(ReopenNotices(channel: .speaker, change: .device).reopened == "vo: the system audio output device changed. Following the new default.")
    }
}

@Suite("Speaker app live tap update")
struct SpeakerAppTapUpdateTests {
    private static func object(_ pid: pid_t) -> AudioObjectID? { AudioObjectID(100 + pid) }

    @Test func anAcceptedSetUpdatesTheLiveTapWithEveryProcess() {
        var sets: [[AudioObjectID]] = []
        let update = updateSpeakerAppTap(tapped: [3, 1], adding: [2], object: Self.object) { sets.append($0); return noErr }
        #expect(update == .updated([1, 2, 3]))
        #expect(sets == [[101, 102, 103]])
    }

    @Test func aRefusedSetRebuildsTheCapture() {
        let permissions = OSStatus(kAudioDevicePermissionsError)
        let update = updateSpeakerAppTap(tapped: [1], adding: [2], object: Self.object) { _ in permissions }
        #expect(update == .rebuild(permissions))
    }

    @Test func aTappedPidThatExitedLeavesTheList() {
        var sets: [[AudioObjectID]] = []
        let update = updateSpeakerAppTap(tapped: [1, 3], adding: [2], object: { $0 == 3 ? nil : Self.object($0) }) { sets.append($0); return noErr }
        #expect(update == .updated([1, 2]))
        #expect(sets == [[101, 102]])
    }

    @Test func aNewPidWithoutAnObjectChangesNothing() {
        var called = false
        let update = updateSpeakerAppTap(tapped: [1], adding: [2], object: { $0 == 2 ? nil : Self.object($0) }) { _ in called = true; return noErr }
        #expect(update == .unchanged)
        #expect(!called)
    }

    @Test func aNewPidWithoutAnObjectStaysOutSoItsLaterObjectIsAdded() {
        let update = updateSpeakerAppTap(tapped: [1], adding: [2, 4], object: { $0 == 4 ? nil : Self.object($0) }) { _ in noErr }
        #expect(update == .updated([1, 2]))
        #expect(speakerAppPIDsToAdd(tapped: [1, 2], matched: [1, 2, 4]) == [4])
    }
}

@Suite("--speaker-app validation")
struct SpeakerAppValidationTests {
    @Test func noAppsIsTheGlobalTap() throws {
        #expect(try validateSpeakerApps([], speaker: false, fileInput: true) == [])
    }

    @Test func repeatsAreDroppedInOrder() throws {
        #expect(try validateSpeakerApps(["com.google.Chrome", " us.zoom.xos ", "com.google.Chrome"], speaker: true, fileInput: false) == ["com.google.Chrome", "us.zoom.xos"])
    }

    @Test func repeatsDifferingOnlyInCaseAreDropped() throws {
        #expect(try validateSpeakerApps(["com.google.Chrome", "COM.GOOGLE.CHROME"], speaker: true, fileInput: false) == ["com.google.Chrome"])
    }

    @Test func itNeedsTheSpeakerChannel() {
        #expect(throws: ValidationError.self) { try validateSpeakerApps(["com.google.Chrome"], speaker: false, fileInput: false) }
    }

    @Test func itDoesNotApplyToAFile() {
        #expect(throws: ValidationError.self) { try validateSpeakerApps(["com.google.Chrome"], speaker: true, fileInput: true) }
    }

    @Test(arguments: ["", "  ", "com google", ".com.google", "com.google."])
    func aMalformedBundleIDIsRejected(_ id: String) {
        #expect(throws: ValidationError.self) { try validateSpeakerApps([id], speaker: true, fileInput: false) }
    }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    @Sendable func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

private final class ProcessList: @unchecked Sendable {
    private let lock = NSLock()
    private var processes: [AudioProcess]
    init(_ processes: [AudioProcess]) { self.processes = processes }
    var current: [AudioProcess] {
        get { lock.withLock { processes } }
        set { lock.withLock { processes = newValue } }
    }
}

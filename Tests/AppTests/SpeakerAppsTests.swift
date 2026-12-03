import CoreAudio
import ArgumentParser
import Foundation
import Testing
@testable import App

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
        let apps = SpeakerApps(apps: ["com.google.Chrome"], excluded: [], listProcesses: { processes.current }, progress: { log.append($0.text) })
        #expect(apps.pidsToTap() == [])
        #expect(apps.pidsToTap() == [])
        #expect(log.all == ["No audio process of com.google.Chrome is running yet. The speaker channel waits for one."])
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
        let apps = SpeakerApps(apps: ["com.google.Chrome"], excluded: [], listProcesses: { [] }, progress: { log.append($0.text) })
        apps.announce(SpeakerAppsAddition(pids: [10], apps: ["com.google.Chrome"]), rebuilding: false)
        #expect(log.all == ["com.google.Chrome started audio process 10. Added to the speaker tap."])
        #expect(apps.takeSecondsSinceChange() == nil)
    }

    @Test func aRebuildIsAnnouncedWithItsChangeTime() {
        let log = Lines()
        let apps = SpeakerApps(apps: ["com.apple.Safari", "com.google.Chrome"], excluded: [], listProcesses: { [] }, progress: { log.append($0.text) })
        apps.announce(SpeakerAppsAddition(pids: [10, 20], apps: ["com.apple.Safari", "com.google.Chrome"]), rebuilding: true)
        #expect(log.all == ["com.apple.Safari, com.google.Chrome started audio process 10, 20. Rebuilding the speaker tap."])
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
        #expect(ReopenNotices(channel: .speaker, change: .device).reopened == "The system audio output device changed. Following the new default.")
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
    private func validate(_ apps: [String], speaker: Bool = true, fileInput: Bool = false) throws -> [SpeakerAppTarget] {
        try validateSpeakerApps(apps, speaker: speaker, fileInput: fileInput, installed: { installedApps })
    }

    @Test func noAppsIsTheGlobalTap() throws {
        #expect(try validateSpeakerApps([], speaker: false, fileInput: true, installed: { Issue.record("no scan without apps"); return [] }) == [])
    }

    @Test func repeatsAreDroppedInOrder() throws {
        #expect(try validate(["com.google.Chrome", " us.zoom.xos ", "com.google.Chrome"]).map(\.bundleID) == ["com.google.Chrome", "us.zoom.xos"])
    }

    @Test func repeatsDifferingOnlyInCaseAreDropped() throws {
        #expect(try validate(["com.google.Chrome", "COM.GOOGLE.CHROME"]).map(\.bundleID) == ["com.google.Chrome"])
    }

    @Test func aNameAndTheBundleIDOfOneAppAreOneApp() throws {
        #expect(try validate(["Google Chrome", "com.google.Chrome"]) == [SpeakerAppTarget(bundleID: "com.google.Chrome", name: "Google Chrome")])
    }

    @Test func itNeedsTheSpeakerChannel() {
        #expect(throws: ValidationError.self) { try validate(["com.google.Chrome"], speaker: false) }
    }

    @Test func itDoesNotApplyToAFile() {
        #expect(throws: ValidationError.self) { try validate(["com.google.Chrome"], fileInput: true) }
    }

    @Test(arguments: ["", "  ", ".com.google", "com.google."])
    func aMalformedValueIsRejected(_ id: String) {
        #expect(throws: ValidationError.self) { try validate([id]) }
    }
}

private let chromeApp = InstalledApp(bundleID: "com.google.Chrome", names: ["Google Chrome"], path: "/Applications/Google Chrome.app")
private let zoomApp = InstalledApp(bundleID: "us.zoom.xos", names: ["zoom.us"], path: "/Applications/zoom.us.app")
private let teamsApp = InstalledApp(bundleID: "com.microsoft.teams2", names: ["Microsoft Teams", "Microsoft Teams (work or school)"], path: "/Applications/Microsoft Teams.app")
private let olderTeams = InstalledApp(bundleID: "com.microsoft.teams2", names: ["Microsoft Teams"], path: "/Users/me/Applications/Microsoft Teams.app")
private let classicTeams = InstalledApp(bundleID: "com.microsoft.teams", names: ["Microsoft Teams classic", "Microsoft Teams"], path: "/Applications/Microsoft Teams classic.app")
// An app whose name is another app's bundle ID, to check which one wins.
private let impostor = InstalledApp(bundleID: "com.example.impostor", names: ["us.zoom.xos"], path: "/Applications/us.zoom.xos.app")
private let installedApps = [chromeApp, zoomApp, teamsApp]

@Suite("--speaker-app app names")
struct SpeakerAppNameTests {
    @Test func aBundleIDStaysAsGiven() throws {
        #expect(try resolveSpeakerApp("com.google.Chrome", installed: installedApps) == SpeakerAppTarget(bundleID: "com.google.Chrome"))
    }

    @Test(arguments: ["Google Chrome", "google chrome", "GOOGLE CHROME"])
    func aNameResolvesWithoutRegardToCase(_ name: String) throws {
        #expect(try resolveSpeakerApp(name, installed: installedApps) == SpeakerAppTarget(bundleID: "com.google.Chrome", name: name))
    }

    @Test func everyNameOfAnAppResolves() throws {
        #expect(try resolveSpeakerApp("zoom.us", installed: installedApps).bundleID == "us.zoom.xos")
        #expect(try resolveSpeakerApp("Microsoft Teams (work or school)", installed: installedApps).bundleID == "com.microsoft.teams2")
    }

    @Test func anInstalledBundleIDWinsOverAnAppName() throws {
        #expect(try resolveSpeakerApp("us.zoom.xos", installed: [impostor, zoomApp]) == SpeakerAppTarget(bundleID: "us.zoom.xos"))
    }

    @Test func twoCopiesOfOneAppAreOneMatch() throws {
        #expect(try resolveSpeakerApp("Microsoft Teams", installed: [teamsApp, olderTeams]).bundleID == "com.microsoft.teams2")
    }

    @Test func aNameOfTwoAppsFailsAndListsThem() throws {
        let error = try #require(throws: ValidationError.self) { try resolveSpeakerApp("microsoft teams", installed: [teamsApp, classicTeams]) }
        #expect(error.message.contains("com.microsoft.teams (/Applications/Microsoft Teams classic.app), com.microsoft.teams2 (/Applications/Microsoft Teams.app)"))
    }

    @Test func aValueThatMatchesNothingStaysAsGiven() throws {
        #expect(try resolveSpeakerApp("Microsoft Teams", installed: [chromeApp]) == SpeakerAppTarget(bundleID: "Microsoft Teams"))
        #expect(try resolveSpeakerApp("dev.herdr.core", installed: [chromeApp]) == SpeakerAppTarget(bundleID: "dev.herdr.core"))
    }

    @Test func aPartialNameDoesNotMatch() throws {
        #expect(try resolveSpeakerApp("Chrome", installed: installedApps) == SpeakerAppTarget(bundleID: "Chrome"))
    }

    @Test func theLabelNamesTheAppAndItsBundleID() {
        #expect(SpeakerAppTarget(bundleID: "us.zoom.xos", name: "zoom.us").label == "zoom.us (us.zoom.xos)")
        #expect(SpeakerAppTarget(bundleID: "us.zoom.xos").label == "us.zoom.xos")
    }

    @Test func theNoticesUseTheLabel() throws {
        let log = Lines()
        let processes = ProcessList([])
        let apps = SpeakerApps(apps: ["com.google.Chrome"], labels: ["Google Chrome (com.google.Chrome)"], excluded: [], listProcesses: { processes.current }, progress: { log.append($0.text) })
        #expect(apps.pidsToTap() == [])
        processes.current = [chromeAudioService]
        let addition = try #require(apps.addition(tapped: []))
        #expect(addition.apps == ["Google Chrome (com.google.Chrome)"])
        #expect(log.all == ["No audio process of Google Chrome (com.google.Chrome) is running yet. The speaker channel waits for one."])
    }
}

@Suite("Speaker-app events")
struct SpeakerAppEventTests {
    @Test func everyNoticeIsASpeakerAppRecord() {
        let events = EventList()
        let apps = SpeakerApps(apps: ["com.google.Chrome"], labels: ["Google Chrome"], excluded: [], listProcesses: { [] }, progress: events.report)
        _ = apps.pidsToTap()
        apps.tapStarted(pids: [], seconds: 0.25)
        apps.announce(SpeakerAppsAddition(pids: [10], apps: ["Google Chrome"]), rebuilding: false, tapped: [9, 10], seconds: 0.004)
        apps.announce(SpeakerAppsAddition(pids: [11], apps: ["Google Chrome"]), rebuilding: true)
        apps.updateFailed(status: 560947818)
        apps.firstBuffer(seconds: 0.5, sinceChange: 0.25)

        let all = events.all
        #expect(all.map(\.type) == [.speakerApp, .speakerApp, .speakerApp, .speakerApp, .trace, .trace])
        #expect(all.allSatisfy { $0.channel == .speaker })
        #expect(all.prefix(4).map { $0.fields["state"] } == ["waiting", "tapped", "tapped", "rebuilding"])
        #expect(all[0].fields["apps"] == .array(["Google Chrome"]))
        #expect(all[0].stderr == [.notice(.info, "No audio process of Google Chrome is running yet. The speaker channel waits for one.", code: "speaker-app-waiting")])
        #expect(all[1].stderr == [.trace(.trace, "escuta trace: speaker-app pids= start=0.250")])
        #expect(all[2].fields["pids"] == .array([.int(10)]))
        #expect(all[2].fields["tapped"] == .array([.int(9), .int(10)]))
        #expect(all[2].stderr == [
            .notice(.info, "Google Chrome started audio process 10. Added to the speaker tap.", code: "speaker-app-added"),
            .trace(.trace, "escuta trace: speaker-app pids=9,10 update=0.004"),
        ])
        #expect(all[3].stderr == [.notice(.info, "Google Chrome started audio process 11. Rebuilding the speaker tap.", code: "speaker-app-rebuilding")])
        #expect(all[4].fields["name"] == "speaker-app-update-failed")
        #expect(all[4].stderr == [.trace(.trace, "escuta trace: speaker-app update failed status=560947818")])
        #expect(all[5].fields["name"] == "speaker-app-first-buffer")
        #expect(all[5].stderr == [.trace(.trace, "escuta trace: speaker-app first-buffer=0.500 since-change=0.250")])
    }

    /// A warning's stderr line is its message only, so the message keeps every
    /// consequence the user needs.
    @Test func theStartupWarningsKeepTheirWholeText() {
        let targets = [
            SpeakerAppTarget(bundleID: "com.example.gone", name: nil),
            SpeakerAppTarget(bundleID: "com.apple.Safari", name: "Safari"),
        ]
        let warnings = speakerAppStartupWarnings(targets, lookupAvailable: false, isInstalled: { _ in false })
        #expect(warnings.compactMap { $0.stderr.first?.rendered(gates: .none) } == [
            "escuta: warning: This macOS cannot tell which app a helper process belongs to, so --speaker-app takes only processes whose own bundle ID is the app's or under it. Helpers such as Safari's WebKit processes are missed. [speaker-app-lookup-unavailable]",
            "escuta: warning: No installed app has the name or bundle ID com.example.gone. escuta still follows the processes whose bundle ID matches it. [speaker-app-not-installed]",
        ])
        #expect(warnings[0].fields["hint"] == nil)
        #expect(warnings[1].fields["hint"] == "Check the name or bundle ID. escuta --doctor lists the processes that play audio.")
        #expect(speakerAppStartupWarnings(targets, lookupAvailable: true, isInstalled: { _ in true }).isEmpty)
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

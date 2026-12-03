import Foundation
import Testing
@testable import App

@Suite("AppError messages")
struct AppErrorTests {
    /// An unsupported locale whose language has supported regional variants should
    /// suggest exactly those variants and nothing from other languages.
    @Test func unsupportedLocaleSuggestsRegionalVariants() {
        let err = AppError.unsupportedSpeechLocale(
            Locale(identifier: "en"),
            supported: ["en-US", "en-GB", "ja-JP"]
        )
        let msg = err.description

        #expect(msg.contains("regional variants"))
        #expect(msg.contains("en-US"))
        #expect(msg.contains("en-GB"))
        #expect(!msg.contains("ja-JP"))
    }

    /// When no regional variant matches, fall back to pointing at `--doctor`.
    @Test func unsupportedLocaleWithoutNearbyPointsToDoctor() {
        let err = AppError.unsupportedSpeechLocale(
            Locale(identifier: "xx"),
            supported: ["en-US", "ja-JP"]
        )
        let msg = err.description

        #expect(msg.contains("--doctor"))
        #expect(!msg.contains("regional variants"))
    }

    /// A supported-but-not-downloaded translation pair names both locales and the
    /// System Settings path the user must follow, since a CLI can't trigger the download.
    @Test func translationModelNotInstalledNamesPairAndInstallPath() {
        let err = AppError.translationModelNotInstalled(
            source: Locale(identifier: "en-US"),
            target: Locale(identifier: "ja-JP")
        )
        let msg = err.description

        #expect(msg.contains("en-US"))
        #expect(msg.contains("ja-JP"))
        #expect(msg.contains("System Settings"))
    }

    /// An unsupported translation pair names both locales and points at `--doctor`.
    @Test func unsupportedTranslationPairPointsToDoctor() {
        let err = AppError.unsupportedTranslationPair(
            source: Locale(identifier: "en-US"),
            target: Locale(identifier: "xx")
        )
        let msg = err.description

        #expect(msg.contains("en-US"))
        #expect(msg.contains("not supported"))
        #expect(msg.contains("--doctor"))
    }

    /// A failure to open `--input` includes the supplied path and the underlying
    /// error message, so a user can tell from stderr which file was wrong.
    @Test func inputFileOpenFailedIncludesPathAndUnderlying() {
        let url = URL(fileURLWithPath: "/tmp/escuta-test-missing.wav")
        let underlying = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileReadNoSuchFileError,
            userInfo: [NSLocalizedDescriptionKey: "No such file"]
        )
        let err = AppError.inputFileOpenFailed(url: url, underlying: underlying)
        let msg = err.description

        #expect(msg.contains("Could not open"))
        #expect(msg.contains("/tmp/escuta-test-missing.wav"))
        #expect(msg.contains("No such file"))
    }

    /// A mid-stream read failure distinguishes itself from the open-time error and
    /// hints at the likely causes (corruption, disconnect) so a user does not
    /// confuse it with a missing-file case.
    @Test func inputFileReadFailedNamesCorruptionAndPath() {
        let url = URL(fileURLWithPath: "/tmp/escuta-test-truncated.wav")
        let underlying = NSError(
            domain: NSOSStatusErrorDomain,
            code: -50,
            userInfo: [NSLocalizedDescriptionKey: "I/O error"]
        )
        let err = AppError.inputFileReadFailed(url: url, underlying: underlying)
        let msg = err.description

        #expect(msg.contains("Read failure"))
        #expect(msg.contains("/tmp/escuta-test-truncated.wav"))
        #expect(msg.contains("corrupt"))
        #expect(msg.contains("I/O error"))
    }

    /// A device caught mid-switch names the channel and the format it reported, and says
    /// the condition is transient, so the user retries instead of hunting for a setting.
    @Test func audioDeviceNotReadyNamesChannelAndFormat() {
        let err = AppError.audioDeviceNotReady(channel: .mic, format: "2 ch, 44100 Hz, Float32")
        let msg = err.description

        #expect(msg.contains("microphone input device"))
        #expect(msg.contains("2 ch, 44100 Hz, Float32"))
        #expect(msg.contains("Retry"))
    }

    /// Every engine throws this from `inputFormat()`, so it must not name one engine's API.
    @Test func noCompatibleAudioFormatNamesNoEngine() {
        let msg = AppError.noCompatibleAudioFormat.description
        #expect(msg.contains("transcription engine"))
        #expect(!msg.contains("SpeechTranscriber"))
    }

    /// The reason attached to a stderr notice has to be the error's own actionable text.
    /// AppError and CoreAudioError conform to no Foundation error protocol, so
    /// localizedDescription would replace it with NSError's generic wording.
    @Test func describeErrorPrefersTheTypesOwnDescription() {
        let notReady = AppError.audioDeviceNotReady(channel: .mic, format: "0 ch, 0 Hz")
        #expect(describeError(notReady) == notReady.description)
        #expect(!describeError(notReady).contains("operation couldn"))

        let coreAudio = CoreAudioError(code: -50, op: "DeviceStart")
        #expect(describeError(coreAudio) == coreAudio.description)

        // An error that does carry a localized message keeps it.
        let cocoa = NSError(
            domain: NSCocoaErrorDomain,
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Device busy"]
        )
        #expect(describeError(cocoa) == "Device busy")
    }

    /// A stderr notice carries one event per line, so a multi-line reason has to collapse
    /// before it is embedded in one. `audioDeviceNotReady`, the likeliest reason a reopen
    /// keeps failing, is exactly such a description.
    @Test func singleLineCollapsesAMultiLineDescription() {
        let err = AppError.audioDeviceNotReady(channel: .mic, format: "0 ch, 0 Hz")
        #expect(err.description.contains("\n"))

        let flattened = singleLine(err.description)
        #expect(!flattened.contains("\n"))
        #expect(flattened.contains("is not ready yet"))
        #expect(flattened.contains("Retry in a moment."))
        #expect(!flattened.contains("  "))
    }

    /// A tap install that failed carries the framework's own reason, which is the only
    /// thing distinguishing a format mismatch from a permission or device error.
    @Test func audioTapInstallFailedIncludesUnderlying() {
        let underlying = NSError(
            domain: "com.apple.coreaudio.avfaudio",
            code: 0,
            userInfo: [NSLocalizedDescriptionKey: "Failed to create tap due to format mismatch"]
        )
        let err = AppError.audioTapInstallFailed(channel: .mic, underlying: underlying)
        let msg = err.description

        #expect(msg.contains("microphone input device"))
        #expect(msg.contains("format mismatch"))
    }

    /// FoundationModels availability error names the reason and points to System Settings / doctor.
    @Test func foundationModelNotAvailableNamesReasonAndSettings() {
        let err = AppError.foundationModelNotAvailable(reason: "Apple Intelligence is turned off.")
        let msg = err.description

        #expect(msg.contains("Apple Intelligence"))
        #expect(msg.contains("Apple Intelligence is turned off."))
        #expect(msg.contains("System Settings"))
        #expect(msg.contains("--doctor"))
    }

    /// Summarization failure includes the specific failure reason.
    @Test func summarizationFailedIncludesReason() {
        let err = AppError.summarizationFailed(reason: "Context window exceeded")
        let msg = err.description

        #expect(msg.contains("Failed to generate summary"))
        #expect(msg.contains("Context window exceeded"))
    }

    /// An unreachable download names the dependency and the network error, and says one
    /// online run is needed, also for a cache that predates the pinned revisions.
    @Test func dependencyUnreachableAsksForAnOnlineRun() {
        let err = AppError.dependencyUnreachable(name: "Parakeet TDT v3", underlying: URLError(.notConnectedToInternet))
        let msg = err.description

        #expect(msg.hasPrefix("Could not download Parakeet TDT v3: "))
        #expect(msg.contains(URLError(.notConnectedToInternet).localizedDescription))
        #expect(msg.contains("one online run"))
        #expect(msg.contains("pinned revision"))
    }

    @Test func dependencyUnavailableNamesTheDependencyAndReason() {
        let err = AppError.dependencyUnavailable(name: "Whisper tiny", reason: "it is gone.")
        #expect(err.description == "Could not download Whisper tiny: it is gone.")
    }
}

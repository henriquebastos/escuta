import Foundation
import Testing
@testable import App

@Suite("Default --src from the preferred languages")
struct DefaultSourceLocaleTests {
    /// The case the release binary got wrong: an English speaker in Brazil keeps
    /// English, whatever language the embedded Info.plist develops in.
    @Test func firstPreferredLanguageAtTheCurrentRegion() {
        #expect(defaultSourceLocaleIdentifier(preferredLanguages: ["en-BR"], region: "BR") == "en-BR")
        #expect(defaultSourceLocaleIdentifier(preferredLanguages: ["pt-BR", "en-US"], region: "BR") == "pt-BR")
    }

    /// The current region wins over the region inside the preferred language, as it
    /// did when the default came from Locale.current.
    @Test func currentRegionOverridesTheLanguageRegion() {
        #expect(defaultSourceLocaleIdentifier(preferredLanguages: ["en-US"], region: "BR") == "en-BR")
        #expect(defaultSourceLocaleIdentifier(preferredLanguages: ["ja"], region: "US") == "ja-US")
    }

    /// Without a current region the preferred language's own region is used, and a
    /// bare language stays bare.
    @Test func missingRegionFallsBackToTheLanguage() {
        #expect(defaultSourceLocaleIdentifier(preferredLanguages: ["ja-JP"], region: nil) == "ja-JP")
        #expect(defaultSourceLocaleIdentifier(preferredLanguages: ["en"], region: nil) == "en")
    }

    /// A script the region already implies is dropped, so the result matches the form
    /// SpeechTranscriber lists (zh-CN, zh-TW). A script the region does not imply stays.
    @Test func impliedScriptIsDropped() {
        #expect(defaultSourceLocaleIdentifier(preferredLanguages: ["zh-Hans-CN"], region: "CN") == "zh-CN")
        #expect(defaultSourceLocaleIdentifier(preferredLanguages: ["zh-Hant-TW"], region: "TW") == "zh-TW")
        #expect(defaultSourceLocaleIdentifier(preferredLanguages: ["zh-Hant"], region: "CN") == "zh-Hant-CN")
    }

    @Test func emptyListHasNoDefault() {
        #expect(defaultSourceLocaleIdentifier(preferredLanguages: [], region: "BR") == nil)
    }
}

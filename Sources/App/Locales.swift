import Foundation
import Speech
import Translation

struct SpeechLocaleInfo: Sendable {
    let identifier: String   // BCP-47, e.g. "en-US"
    let installed: Bool
}

/// All SpeechTranscriber locales (sorted), annotated with installation status.
func collectSpeechLocales() async -> [SpeechLocaleInfo] {
    let supported = await SpeechTranscriber.supportedLocales
    let installed = Set(
        (await SpeechTranscriber.installedLocales).map { $0.identifier(.bcp47) }
    )
    return supported
        .map { l -> SpeechLocaleInfo in
            let id = l.identifier(.bcp47)
            return SpeechLocaleInfo(identifier: id, installed: installed.contains(id))
        }
        .sorted { $0.identifier < $1.identifier }
}

/// BCP-47 identifiers of all Translation languages available on this device,
/// e.g. "ja-JP". A language code is the minimum BCP-47 unit, so entries
/// without one are dropped rather than emitted as a placeholder.
func collectTranslationLanguages() async -> [String] {
    let availability = LanguageAvailability()
    let supported = await availability.supportedLanguages
    return Set(supported.compactMap { languageRegionIdentifier($0) }).sorted()
}

/// The default `--src`, the user's first preferred language at their region.
func systemDefaultSourceLocale() -> String {
    defaultSourceLocaleIdentifier(
        preferredLanguages: Locale.preferredLanguages,
        region: Locale.current.region?.identifier
    ) ?? Locale.current.identifier(.bcp47)
}

/// BCP-47 identifier built from the first entry of `preferredLanguages` and `region`.
/// Returns nil when there is no usable first entry.
///
/// `Locale.current` cannot supply the language. Foundation resolves its language
/// against the main bundle's localizations, and the release binary embeds an
/// Info.plist whose CFBundleDevelopmentRegion is `ja` with no other localization, so
/// every user whose first language is not Japanese got `ja-<region>` from the release
/// build and their real language from a plain `swift build`. `Locale.preferredLanguages`
/// is not filtered by the bundle. The region still comes from the current locale, as
/// before, because the bundle does not touch it.
func defaultSourceLocaleIdentifier(preferredLanguages: [String], region: String?) -> String? {
    guard let first = preferredLanguages.first else { return nil }
    let preferred = Locale.Language(identifier: first)
    guard let languageCode = preferred.languageCode else { return nil }
    let languageRegion = region.map { Locale.Region($0) } ?? preferred.region
    // Drop a script the language already implies in that region (zh-Hans in CN), so
    // the result reads `zh-CN` the way Locale.current and SpeechTranscriber's
    // supported locales spell it. A non-default script (zh-Hant in CN) is kept.
    var script = preferred.script
    if let given = script {
        let likely = Locale.Language(languageCode: languageCode, script: nil, region: languageRegion)
        if Locale.Language(identifier: likely.maximalIdentifier).script == given {
            script = nil
        }
    }
    let components = Locale.Components(languageCode: languageCode, script: script, languageRegion: languageRegion)
    return Locale(components: components).identifier(.bcp47)
}

// Script subtag is dropped so the output matches the `--src` / `--dst` option
// format and the Speech locale list. Returns nil without a language code, since
// a region alone is not a usable identifier.
private func languageRegionIdentifier(_ lang: Locale.Language) -> String? {
    guard let code = lang.languageCode?.identifier else { return nil }
    if let region = lang.region?.identifier { return "\(code)-\(region)" }
    return code
}

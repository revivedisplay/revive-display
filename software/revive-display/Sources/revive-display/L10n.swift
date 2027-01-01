import AVFoundation
import Foundation

/// Every sentence the user sees or hears goes through L(). The English text is the key and the fallback; the
/// other languages are in Localization/<lang>.lproj/Localizable.strings (English table: make-strings.py).
/// The language follows the Mac's (System Settings ▸ General ▸ Language & Region, or per app there); the installer's
/// language pick writes AppleLanguages for this app.
func L(_ key: String, _ args: CVarArg...) -> String {
    let s = Bundle.main.localizedString(forKey: key, value: key, table: nil)
    return args.isEmpty ? s : String(format: s, arguments: args)
}

/// The voice for the spoken steps: the language the app is showing, not the system's (a German Mac with an
/// English Revive Display speaks English).
let speechVoice: AVSpeechSynthesisVoice? = {
    let lang = Bundle.main.preferredLocalizations.first ?? "en"
    let map = ["en": "en-US", "es": "es-ES", "fr": "fr-FR", "de": "de-DE", "it": "it-IT", "zh-Hans": "zh-CN", "pt-BR": "pt-BR",
               "zh-Hant": "zh-TW", "ja": "ja-JP", "ko": "ko-KR", "ru": "ru-RU", "uk": "uk-UA", "ar": "ar-001", "th": "th-TH",
               "vi": "vi-VN", "nl": "nl-NL", "sv": "sv-SE", "da": "da-DK", "nb": "nb-NO", "fi": "fi-FI", "pl": "pl-PL",
               "cs": "cs-CZ", "hu": "hu-HU", "ro": "ro-RO", "el": "el-GR", "tr": "tr-TR", "id": "id-ID", "hi": "hi-IN"]
    // a language whose voice isn't on this Mac: any voice of that language, then English
    let code = map[lang] ?? "en-US"
    return AVSpeechSynthesisVoice(language: code)
        ?? AVSpeechSynthesisVoice.speechVoices().first { $0.language.hasPrefix(String(code.prefix(2))) }
        ?? AVSpeechSynthesisVoice(language: "en-US")
}()

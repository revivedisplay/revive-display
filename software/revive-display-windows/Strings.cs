using System.Globalization;
using System.Reflection;
using System.Text.RegularExpressions;

namespace ReviveDisplay;

/// Every sentence the user sees goes through L(): English is the key and the fallback. The translations are the Mac
/// app's own (software/revive-display/Localization/<lang>.lproj/Localizable.strings, built into this app), so the PC
/// menu reads exactly like the Mac menu in every language; PC-only sentences are in WindowsStrings/<lang>.strings.
/// %@ is filled in order, as on the Mac.
static class Strings
{
    static readonly Dictionary<string, string> table = Load();

    static Dictionary<string, string> Load()
    {
        var d = new Dictionary<string, string>();
        var ui = CultureInfo.CurrentUICulture;
        var want = ui.Name switch
        {
            var n when Regex.IsMatch(n, "^zh-(TW|HK|MO|Hant)", RegexOptions.IgnoreCase) => "zh-Hant",
            var n when n.StartsWith("zh") => "zh-Hans",
            var n when n.StartsWith("nb") || n.StartsWith("nn") || n.StartsWith("no") => "nb",
            var n when n.StartsWith("pt") => "pt-BR",
            _ => ui.TwoLetterISOLanguageName,
        };
        if (want == "en") return d;
        var asm = Assembly.GetExecutingAssembly();
        foreach (var res in asm.GetManifestResourceNames())
        {
            // embedded as Strings.<lang>.<file>.strings (see ReviveDisplay.csproj)
            if (!res.Contains($".{want}.", StringComparison.Ordinal)) continue;
            using var s = asm.GetManifestResourceStream(res);
            using var r = new StreamReader(s!);
            foreach (Match m in Regex.Matches(r.ReadToEnd(), "^\"((?:[^\"\\\\]|\\\\.)*)\"\\s*=\\s*\"((?:[^\"\\\\]|\\\\.)*)\";", RegexOptions.Multiline))
                d[Unescape(m.Groups[1].Value)] = Unescape(m.Groups[2].Value);
        }
        return d;
    }

    static string Unescape(string s) => s.Replace("\\n", "\n").Replace("\\\"", "\"").Replace("\\\\", "\\");

    public static string L(string key, params object[] args)
    {
        var s = table.TryGetValue(key, out var t) ? t : key;
        foreach (var a in args)
        {
            int i = s.IndexOf("%@", StringComparison.Ordinal);
            if (i < 0) break;
            s = s[..i] + a + s[(i + 2)..];
        }
        return s;
    }
}

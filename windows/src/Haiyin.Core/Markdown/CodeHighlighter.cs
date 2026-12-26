using System.Text.RegularExpressions;

namespace Haiyin.Core.Markdown;

/// <summary>代码语法着色的词元类别（颜色由界面按浅色/暗夜主题映射）。</summary>
public enum CodeTokenKind
{
    Plain,
    Keyword,
    StringLiteral,
    Comment,
    Number,
}

/// <summary>一段连续着色区间（偏移与长度均按 UTF-16 字符计）。</summary>
public readonly record struct CodeSpan(CodeTokenKind Kind, int Start, int Length);

/// <summary>
/// 轻量代码语法着色器（零第三方依赖，对齐 Mac 端 <c>CodeHighlighter</c> 并补充 C#/PowerShell/SQL）：
/// 覆盖注释、字符串、关键字、数字；超过 50,000 字自动降级纯文本，避免超大代码卡界面。
/// </summary>
public static class CodeHighlighter
{
    public const int MaxHighlightChars = 50_000;

    private static readonly TimeSpan MatchTimeout = TimeSpan.FromMilliseconds(200);

    private sealed class Rule(string pattern, (int Group, CodeTokenKind Kind)[] groups)
    {
        public Regex Regex { get; } = new(pattern, RegexOptions.Compiled | RegexOptions.CultureInvariant, MatchTimeout);
        public (int Group, CodeTokenKind Kind)[] Groups { get; } = groups;
    }

    private static Rule MakeRule(params (string Pattern, CodeTokenKind Kind)[] parts)
    {
        var combined = string.Join('|', parts.Select(p => $"({p.Pattern})"));
        var groups = new (int, CodeTokenKind)[parts.Length];
        for (var i = 0; i < parts.Length; i++)
        {
            groups[i] = (i + 1, parts[i].Kind);
        }
        return new Rule(combined, groups);
    }

    private static readonly Rule CSharpRule = MakeRule(
        (@"/\*[\s\S]*?\*/|//[^\n]*", CodeTokenKind.Comment),
        ("\"\"\"[\\s\\S]*?\"\"\"|@\"(?:\"\"|[^\"])*\"|\\$?\"(?:\\\\.|[^\"\\\\\\n])*\"|'(?:\\\\.|[^'\\\\\\n])*'", CodeTokenKind.StringLiteral),
        (@"\b(?:abstract|as|async|await|base|bool|break|byte|case|catch|char|checked|class|const|continue|decimal|default|delegate|do|double|else|enum|event|explicit|extern|false|finally|fixed|float|for|foreach|goto|if|implicit|in|init|int|interface|internal|is|lock|long|namespace|new|nint|nuint|null|object|operator|out|override|params|partial|private|protected|public|readonly|record|ref|required|return|sbyte|scoped|sealed|short|sizeof|stackalloc|static|string|struct|switch|this|throw|true|try|typeof|uint|ulong|unchecked|unsafe|ushort|using|var|virtual|void|volatile|where|while|with|yield)\b", CodeTokenKind.Keyword),
        (@"\b(?:0x[0-9a-fA-F_]+|0b[01_]+|\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d[\d_]*)?[fFdDmMuUlL]*)\b", CodeTokenKind.Number));

    private static readonly Rule SwiftRule = MakeRule(
        (@"/\*[\s\S]*?\*/|//[^\n]*", CodeTokenKind.Comment),
        ("\"\"\"[\\s\\S]*?\"\"\"|\"(?:\\\\.|[^\"\\\\\\n])*\"", CodeTokenKind.StringLiteral),
        (@"\b(?:import|struct|class|enum|protocol|extension|func|var|let|if|else|guard|switch|case|default|for|while|repeat|in|return|break|continue|throw|throws|rethrows|try|catch|do|defer|async|await|actor|nonisolated|isolated|private|fileprivate|internal|public|open|static|final|override|mutating|weak|unowned|lazy|some|any|where|as|is|nil|true|false|self|Self|super|init|deinit|typealias|associatedtype|inout)\b|@[A-Za-z_][A-Za-z0-9_]*", CodeTokenKind.Keyword),
        (@"\b(?:0x[0-9a-fA-F_]+|0b[01_]+|0o[0-7_]+|\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d[\d_]*)?)\b", CodeTokenKind.Number));

    private static readonly Rule BashRule = MakeRule(
        (@"(?m)(?:^|(?<=\s))#[^\n]*", CodeTokenKind.Comment),
        (@"""(?:\\.|[^""\\])*""|'[^']*'", CodeTokenKind.StringLiteral),
        (@"\b(?:if|then|else|elif|fi|for|in|do|done|while|until|case|esac|function|return|exit|local|export|readonly|unset|shift|break|continue|true|false|echo|printf|cd|pwd|ls|grep|sed|awk|find|xargs|sudo|set|trap|source)\b", CodeTokenKind.Keyword),
        (@"\b\d+(?:\.\d+)?\b", CodeTokenKind.Number));

    private static readonly Rule PowerShellRule = MakeRule(
        (@"<#[\s\S]*?#>|#[^\n]*", CodeTokenKind.Comment),
        (@"""(?:`.|[^""`])*""|'[^']*'", CodeTokenKind.StringLiteral),
        (@"\b(?:param|function|filter|if|elseif|else|switch|foreach|for|while|do|until|break|continue|return|throw|try|catch|finally|trap|begin|process|end|class|enum|using|in)\b|\$(?:true|false|null)\b", CodeTokenKind.Keyword),
        (@"\b(?:0x[0-9a-fA-F]+|\d+(?:\.\d+)?)\b", CodeTokenKind.Number));

    private static readonly Rule JsonRule = MakeRule(
        (@"/\*[\s\S]*?\*/|//[^\n]*", CodeTokenKind.Comment),
        (@"""(?:\\.|[^""\\\n])*""", CodeTokenKind.StringLiteral),
        (@"\b(?:true|false|null)\b", CodeTokenKind.Keyword),
        (@"(?<![A-Za-z0-9_])-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b", CodeTokenKind.Number));

    private static readonly Rule PythonRule = MakeRule(
        (@"#[^\n]*", CodeTokenKind.Comment),
        ("\"\"\"[\\s\\S]*?\"\"\"|'''[\\s\\S]*?'''|[rRbBfFuU]{0,2}\"(?:\\\\.|[^\"\\\\\\n])*\"|[rRbBfFuU]{0,2}'(?:\\\\.|[^'\\\\\\n])*'", CodeTokenKind.StringLiteral),
        (@"\b(?:def|class|return|if|elif|else|for|while|break|continue|pass|import|from|as|try|except|finally|raise|with|yield|lambda|async|await|and|or|not|in|is|None|True|False|global|nonlocal|del|assert|match|case)\b|@[A-Za-z_][A-Za-z0-9_]*", CodeTokenKind.Keyword),
        (@"\b(?:0x[0-9a-fA-F_]+|0b[01_]+|0o[0-7_]+|\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d[\d_]*)?)\b", CodeTokenKind.Number));

    private static readonly Rule JavaScriptRule = MakeRule(
        (@"/\*[\s\S]*?\*/|//[^\n]*", CodeTokenKind.Comment),
        (@"`(?:\\.|[^`\\])*`|""(?:\\.|[^""\\\n])*""|'(?:\\.|[^'\\\n])*'", CodeTokenKind.StringLiteral),
        (@"\b(?:async|await|break|case|catch|class|const|continue|debugger|default|delete|do|else|enum|export|extends|false|finally|for|from|function|if|implements|import|in|instanceof|interface|let|new|null|of|package|private|protected|public|return|static|super|switch|this|throw|true|try|type|typeof|undefined|var|void|while|with|yield)\b", CodeTokenKind.Keyword),
        (@"\b(?:0x[0-9a-fA-F_]+|\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d[\d_]*)?)\b", CodeTokenKind.Number));

    private static readonly Rule HtmlRule = MakeRule(
        (@"<!--[\s\S]*?-->", CodeTokenKind.Comment),
        (@"""(?:\\.|[^""\\\n])*""|'(?:\\.|[^'\\\n])*'", CodeTokenKind.StringLiteral),
        (@"</?[A-Za-z][A-Za-z0-9:.-]*|/?>|<!DOCTYPE\b", CodeTokenKind.Keyword),
        (@"\b\d+(?:\.\d+)?(?:px|rem|em|%)?\b", CodeTokenKind.Number));

    private static readonly Rule CssRule = MakeRule(
        (@"/\*[\s\S]*?\*/", CodeTokenKind.Comment),
        (@"""(?:\\.|[^""\\\n])*""|'(?:\\.|[^'\\\n])*'", CodeTokenKind.StringLiteral),
        (@"@[a-zA-Z-]+|#[0-9a-fA-F]{3,8}\b|\b(?:var|rgb|rgba|hsl|calc|flex|grid|block|none|auto|solid|important)\b", CodeTokenKind.Keyword),
        (@"\b\d+(?:\.\d+)?(?:px|rem|em|vh|vw|%|s|ms|deg)?\b", CodeTokenKind.Number));

    private static readonly Rule RustRule = MakeRule(
        (@"/\*[\s\S]*?\*/|//[^\n]*", CodeTokenKind.Comment),
        (@"""(?:\\.|[^""\\\n])*""", CodeTokenKind.StringLiteral),
        (@"\b(?:as|async|await|break|const|continue|crate|dyn|else|enum|extern|false|fn|for|if|impl|in|let|loop|match|mod|move|mut|pub|ref|return|self|Self|static|struct|super|trait|true|type|unsafe|use|where|while)\b", CodeTokenKind.Keyword),
        (@"\b(?:0x[0-9a-fA-F_]+|\d[\d_]*(?:\.\d[\d_]*)?)\b", CodeTokenKind.Number));

    private static readonly Rule GoRule = MakeRule(
        (@"/\*[\s\S]*?\*/|//[^\n]*", CodeTokenKind.Comment),
        (@"`[^`]*`|""(?:\\.|[^""\\\n])*""", CodeTokenKind.StringLiteral),
        (@"\b(?:break|case|chan|const|continue|default|defer|else|fallthrough|for|func|go|goto|if|import|interface|map|package|range|return|select|struct|switch|type|var|true|false|nil|iota)\b", CodeTokenKind.Keyword),
        (@"\b(?:0x[0-9a-fA-F_]+|\d[\d_]*(?:\.\d[\d_]*)?)\b", CodeTokenKind.Number));

    private static readonly Rule SqlRule = MakeRule(
        (@"--[^\n]*|/\*[\s\S]*?\*/", CodeTokenKind.Comment),
        (@"'(?:''|[^'])*'", CodeTokenKind.StringLiteral),
        (@"(?i)\b(?:SELECT|FROM|WHERE|INSERT|INTO|VALUES|UPDATE|SET|DELETE|CREATE|TABLE|INDEX|DROP|ALTER|JOIN|LEFT|RIGHT|INNER|OUTER|ON|GROUP|BY|ORDER|ASC|DESC|LIMIT|OFFSET|AND|OR|NOT|NULL|IS|AS|DISTINCT|COUNT|SUM|CASE|WHEN|THEN|ELSE|END|PRIMARY|KEY|UNIQUE|CONFLICT|DO|BEGIN|COMMIT|ROLLBACK|PRAGMA)\b", CodeTokenKind.Keyword),
        (@"\b\d+(?:\.\d+)?\b", CodeTokenKind.Number));

    private static readonly Rule MarkdownRule = MakeRule(
        (@"<!--[\s\S]*?-->|(?m)^>[^\n]*", CodeTokenKind.Comment),
        (@"`[^`\n]+`", CodeTokenKind.StringLiteral),
        (@"(?m)^#{1,6}\s+[^\n]*|\*\*[^*\n]+\*\*", CodeTokenKind.Keyword),
        (@"(?m)^\s*\d+\.", CodeTokenKind.Number));

    /// <summary>识别语言并切出连续着色区间；未知语言或超长代码返回整段 Plain。</summary>
    public static IReadOnlyList<CodeSpan> Highlight(string code, string? language)
    {
        if (string.IsNullOrEmpty(code))
        {
            return [];
        }
        var rule = ResolveRule(language);
        if (rule is null || code.Length > MaxHighlightChars)
        {
            return [new CodeSpan(CodeTokenKind.Plain, 0, code.Length)];
        }

        var spans = new List<CodeSpan>();
        var cursor = 0;
        try
        {
            foreach (Match match in rule.Regex.Matches(code))
            {
                if (!match.Success || match.Length == 0)
                {
                    continue;
                }
                if (match.Index > cursor)
                {
                    spans.Add(new CodeSpan(CodeTokenKind.Plain, cursor, match.Index - cursor));
                }
                var kind = CodeTokenKind.Plain;
                foreach (var (groupIndex, groupKind) in rule.Groups)
                {
                    if (match.Groups[groupIndex].Success)
                    {
                        kind = groupKind;
                        break;
                    }
                }
                spans.Add(new CodeSpan(kind, match.Index, match.Length));
                cursor = match.Index + match.Length;
            }
        }
        catch (RegexMatchTimeoutException)
        {
            return [new CodeSpan(CodeTokenKind.Plain, 0, code.Length)];
        }

        if (cursor < code.Length)
        {
            spans.Add(new CodeSpan(CodeTokenKind.Plain, cursor, code.Length - cursor));
        }
        return spans;
    }

    private static Rule? ResolveRule(string? language) => (language ?? "").Trim().ToLowerInvariant() switch
    {
        "cs" or "csharp" or "c#" => CSharpRule,
        "swift" => SwiftRule,
        "bash" or "sh" or "zsh" or "shell" => BashRule,
        "ps1" or "powershell" or "pwsh" => PowerShellRule,
        "json" or "jsonc" => JsonRule,
        "py" or "python" => PythonRule,
        "js" or "javascript" or "ts" or "typescript" or "jsx" or "tsx" or "mjs" or "cjs" => JavaScriptRule,
        "html" or "htm" or "xml" or "xaml" or "svg" => HtmlRule,
        "css" or "scss" or "less" => CssRule,
        "rs" or "rust" => RustRule,
        "go" or "golang" => GoRule,
        "sql" or "sqlite" => SqlRule,
        "md" or "markdown" => MarkdownRule,
        _ => null,
    };
}

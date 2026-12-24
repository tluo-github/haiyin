using System.Reflection;
using System.Text;
using Haiyin.Core;
using Haiyin.Core.Models;

namespace Haiyin.Cli;

/// <summary>
/// haiyin.exe：轻量 CLI。
/// <list type="bullet">
/// <item><c>haiyin hook &lt;claude|agy&gt;</c>：供各家 CLI 的 <c># haiyin-hook</c> 调用、落盘会话状态（W03 实现）。</item>
/// <item><c>haiyin inbox [路径...]</c>：供微信流唤起收件（W06 实现）。</item>
/// </list>
/// </summary>
internal static class Program
{
    private const string Usage = """
        海印命令行（haiyin.exe）

        用法：
          haiyin hook <claude|agy>   由 AI CLI 的 hooks 调用，从标准输入读取事件（不要手动运行）
          haiyin inbox [路径...]     微信流收件：把文件或文件夹交给海印
          haiyin paths               显示本机数据目录
          haiyin --version           显示版本
          haiyin help                显示本帮助
        """;

    public static int Main(string[] args)
    {
        Console.OutputEncoding = Encoding.UTF8;
        var command = args.Length == 0 ? "help" : args[0].ToLowerInvariant();
        var rest = args.Skip(1).ToArray();

        return command switch
        {
            "hook" => Hook(rest),
            "inbox" => Inbox(rest),
            "paths" => ShowPaths(),
            "--version" or "-v" or "version" => ShowVersion(),
            "help" or "--help" or "-h" or "/?" => ShowUsage(Console.Out, 0),
            _ => UnknownCommand(command),
        };
    }

    /// <summary>
    /// hooks 入口骨架：无论如何都以 0 退出、不往标准输出写东西，
    /// 绝不能因为海印自身问题阻断或干扰用户的 AI CLI（Claude Code 把退出码 2 当作「阻止」）。
    /// </summary>
    private static int Hook(string[] args)
    {
        try
        {
            if (args.Length == 0 || !SessionTools.TryParse(args[0], out _))
            {
                Console.Error.WriteLine("haiyin hook：需要指定 claude 或 agy");
                return 0;
            }
            if (Console.IsInputRedirected)
            {
                // W03：解析事件 JSON 并写入 hooks/state/。骨架阶段先读完丢弃，避免上游管道阻塞。
                _ = Console.In.ReadToEnd();
            }
        }
#pragma warning disable CA1031 // hooks 必须吞掉一切异常
        catch (Exception ex)
#pragma warning restore CA1031
        {
            Console.Error.WriteLine($"haiyin hook：{ex.Message}");
        }
        return 0;
    }

    private static int Inbox(string[] args)
    {
        _ = args;
        Console.Error.WriteLine("haiyin inbox：微信流收件尚未接入（W06）");
        return 0;
    }

    private static int ShowPaths()
    {
        var paths = HaiyinPaths.Default;
        Console.WriteLine($"数据目录  {paths.Root}");
        Console.WriteLine($"数据库    {paths.Database}");
        return 0;
    }

    private static int ShowVersion()
    {
        var version = typeof(Program).Assembly
            .GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion ?? "0.0.0";
        var plus = version.IndexOf('+', StringComparison.Ordinal);
        Console.WriteLine($"haiyin {(plus >= 0 ? version[..plus] : version)}");
        return 0;
    }

    private static int ShowUsage(TextWriter writer, int exitCode)
    {
        writer.WriteLine(Usage);
        return exitCode;
    }

    private static int UnknownCommand(string command)
    {
        Console.Error.WriteLine($"未知命令：{command}");
        return ShowUsage(Console.Error, 1);
    }
}

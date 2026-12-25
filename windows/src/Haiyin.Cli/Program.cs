using System.Reflection;
using System.Text;
using Haiyin.Core;
using Haiyin.Core.Hooks;
using Haiyin.Core.Models;
using Haiyin.Core.WeChat;

namespace Haiyin.Cli;

/// <summary>
/// haiyin.exe：轻量 CLI。
/// <list type="bullet">
/// <item><c>haiyin hook &lt;claude|agy&gt;</c>：供各家 CLI 的 <c># haiyin-hook</c> 调用、落盘会话状态（W03 实现）。</item>
/// <item><c>haiyin attach &lt;会话 id&gt;</c>：把当前终端接到海印后台的会话上（W16）。</item>
/// <item><c>haiyin inbox --chat 群名 -- 文件...</c>：供微信流唤起收件（经命名管道交给 App）。</item>
/// </list>
/// </summary>
internal static class Program
{
    private const string Usage = """
        海印命令行（haiyin.exe）

        用法：
          haiyin hook <claude|agy>   由 AI CLI 的 hooks 调用，从标准输入读取事件（不要手动运行）
          haiyin hook install|uninstall|status [claude|agy]
                                     接入 / 移除 / 查看带 # haiyin-hook 标记的 hooks 条目
          haiyin inbox --source wechatflow --chat "<群名>" [--agent claude|agy] [--skill <id>]
                       [--meta <json>] [--json] -- <聊天.md> [附件...]
                                     微信流收件：把材料交给海印，在收件窗里选择交给谁
          haiyin attach <会话 id>    在当前终端查看并操作海印后台的会话（Ctrl+] 断开，会话继续运行）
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
            "attach" => AttachCommand.Run(rest),
            "paths" => ShowPaths(),
            "--version" or "-v" or "version" => ShowVersion(),
            "help" or "--help" or "-h" or "/?" => ShowUsage(Console.Out, 0),
            _ => UnknownCommand(command),
        };
    }

    private static int Hook(string[] args)
    {
        var sub = args.Length == 0 ? "" : args[0].ToLowerInvariant();
        if (SessionTools.TryParse(sub, out var tool))
        {
            return IngestQuietly(tool);
        }
        var tools = args.Skip(1).Where(a => !a.StartsWith('-')).ToList();
        var selected = new List<SessionTool>();
        foreach (var raw in tools)
        {
            if (!SessionTools.TryParse(raw, out var t))
            {
                Console.Error.WriteLine($"不支持的工具：{raw}（可选 claude / agy）");
                return 1;
            }
            selected.Add(t);
        }
        if (selected.Count == 0)
        {
            selected.AddRange([SessionTool.Claude, SessionTool.Agy]);
        }

        var profile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var cliPath = HaiyinPaths.Default.CliExe;
        try
        {
            switch (sub)
            {
                case "install":
                case "uninstall":
                    foreach (var t in selected)
                    {
                        var path = HookInstaller.TargetPath(t, profile);
                        var result = sub == "install" ? HookInstaller.Install(t, path, cliPath) : HookInstaller.Uninstall(t, path);
                        var backup = result.BackedUp ? "（已备份 .haiyin-bak）" : "";
                        Console.WriteLine($"  [{ActionText(result.Action)}] {t.ToWire()}：{path}{backup}");
                    }
                    return 0;
                case "status":
                    foreach (var t in selected)
                    {
                        var status = HookInstaller.Status(t, HookInstaller.TargetPath(t, profile));
                        Console.WriteLine($"  {(status.Installed ? "✓ 已接入" : "✗ 未接入")} | {t.ToWire()} | {status.Path}{(status.HasBackup ? " · 有备份" : "")}");
                    }
                    return 0;
                default:
                    Console.Error.WriteLine("用法：haiyin hook <claude|agy>（供 hooks 调用）或 haiyin hook install|uninstall|status [claude|agy]");
                    return 1;
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidDataException or System.Text.Json.JsonException)
        {
            Console.Error.WriteLine($"hook {sub} 失败：{ex.Message}");
            return 1;
        }
    }

    /// <summary>
    /// hooks 高频入口铁律：不联网、stdout/stderr 一字不吐、任何异常都以 0 退出，
    /// 绝不阻断或干扰用户的 AI CLI（Claude Code 把退出码 2 当作「阻止」）。命令行多余参数一律忽略。
    /// </summary>
    private static int IngestQuietly(SessionTool tool)
    {
        try
        {
            using var stdin = Console.OpenStandardInput();
            using var buffer = new MemoryStream();
            stdin.CopyTo(buffer);
            HookStore.Ingest(
                HaiyinPaths.Default,
                tool,
                buffer.GetBuffer().AsSpan(0, (int)buffer.Length),
                Environment.GetEnvironmentVariable(HookStore.PaneIdEnvironmentVariable),
                DateTimeOffset.Now);
        }
#pragma warning disable CA1031 // hooks 必须吞掉一切异常
        catch (Exception)
#pragma warning restore CA1031
        {
        }
        return 0;
    }

    private static string ActionText(HookAction action) => action switch
    {
        HookAction.Installed => "已接入",
        HookAction.Updated => "已更新",
        HookAction.Removed => "已移除",
        _ => "无变化",
    };

    private static int Inbox(string[] args)
    {
        var json = args.Contains("--json");
        InboxResult result;
        if (!InboxArgs.TryParse(args, out var parsed, out var error))
        {
            result = new InboxResult { Ok = false, Error = error, ExitCode = 2 };
        }
        else
        {
            result = InboxClient.RunAsync(parsed, HaiyinPaths.Default).GetAwaiter().GetResult();
        }
        if (json)
        {
            Console.Out.WriteLine(InboxJson.Serialize(result));
        }
        else if (result.Ok)
        {
            Console.Out.WriteLine($"已交给海印：{parsed.Chat}（在海印的收件窗里选择交给谁）");
        }
        if (!result.Ok)
        {
            Console.Error.WriteLine("haiyin inbox：" + result.Error);
        }
        return result.ExitCode;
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

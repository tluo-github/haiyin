using System.Diagnostics;

namespace Haiyin.Core.WeChat;

/// <summary><c>haiyin inbox</c> 的结果（<c>--json</c> 输出；只增不删字段，与 Mac 端兼容）。</summary>
public sealed record InboxResult
{
    public bool Ok { get; init; }
    public bool Pending { get; init; }
    public string? Agent { get; init; }
    public string? Skill { get; init; }
    public string? SkillSource { get; init; }
    public string? Workspace { get; init; }
    public string? InboxDir { get; init; }
    public string? Member { get; init; }
    public string? MemberId { get; init; }
    public string? SessionMode { get; init; }
    public IReadOnlyList<string> Warnings { get; init; } = [];
    public string? Error { get; init; }
    /// <summary>进程退出码：0 成功；2 参数 / 文件有误；4 海印没开且拉不起来（未收件，可安全重试）；1 其他失败。</summary>
    [System.Text.Json.Serialization.JsonIgnore]
    public int ExitCode { get; init; }
}

/// <summary>
/// CLI 侧收件流程：先确认海印 App 在线（没开就拉起并等就绪），再处理材料（临时目录里的才复制），
/// 最后经命名管道交给 App，App 立即回执 <c>pending:true</c>，由收件窗里点选后开会话。整条约 10 秒内结束。
/// </summary>
public static class InboxClient
{
    public static readonly TimeSpan TotalBudget = TimeSpan.FromSeconds(9);

    public static async Task<InboxResult> RunAsync(
        InboxArgs args,
        HaiyinPaths paths,
        Func<bool>? launchApp = null,
        TimeProvider? clock = null,
        IEnumerable<string>? tempRoots = null)
    {
        ArgumentNullException.ThrowIfNull(args);
        ArgumentNullException.ThrowIfNull(paths);
        var time = clock ?? TimeProvider.System;
        var started = time.GetTimestamp();

        var missing = args.Files.Where(f => !File.Exists(f) && !Directory.Exists(f)).ToList();
        if (missing.Count > 0)
        {
            return Fail(2, "找不到文件：" + string.Join("、", missing));
        }

        // 1. 先连 App（没开就拉起），连不上就在复制材料前退出，保证重试不会多出一份收件。
        var pipe = await InboxPipe.ConnectAsync(paths.InboxPipeName, TimeSpan.FromMilliseconds(400)).ConfigureAwait(false);
        if (pipe is null)
        {
            var launched = (launchApp ?? (() => LaunchApp(paths)))();
            if (!launched)
            {
                return Fail(4, "海印没有运行，也没找到可以自动打开的海印程序；请先打开海印再试");
            }
            while (pipe is null && time.GetElapsedTime(started) < TotalBudget - TimeSpan.FromSeconds(1.5))
            {
                pipe = await InboxPipe.ConnectAsync(paths.InboxPipeName, TimeSpan.FromMilliseconds(500)).ConfigureAwait(false);
            }
            if (pipe is null)
            {
                return Fail(4, "海印正在启动但还没就绪，请稍后重试");
            }
        }

        await using (pipe)
        {
            // 2. 材料：长期目录留原处，临时目录复制到 ~/.haiyin/inbox/<时间>-<聊天名>/。
            IReadOnlyList<string> files;
            try
            {
                files = WeChatInbox.PrepareMaterials(args.Files, args.Chat!, paths.Inbox, time.GetLocalNow(), tempRoots);
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                return Fail(1, "复制临时材料失败：" + ex.Message);
            }
            var copied = files.Where(f => f.StartsWith(Path.TrimEndingDirectorySeparator(paths.Inbox) + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)).ToList();
            var inboxDir = copied.Count > 0 ? WeChatInbox.ChatDirectoryOf(copied) ?? Path.GetDirectoryName(copied[0]) : null;

            var request = new InboxRequest
            {
                Source = args.Source,
                Chat = args.Chat!,
                Agent = args.Agent,
                Skill = args.Skill,
                Meta = WeChatMeta.TryLoad(args.MetaPath),
                Files = files,
                InboxDir = inboxDir,
                ReceivedAt = time.GetUtcNow(),
            };

            // 微信流在后台调起时，海印自己抢前台会被系统拦下（只闪任务栏）；由调用方先把前台权限让出去。
            _ = NativeMethods.AllowSetForegroundWindow(NativeMethods.AsfwAny);

            using var cts = new CancellationTokenSource(TotalBudget - time.GetElapsedTime(started) is { } left && left > TimeSpan.FromSeconds(1) ? left : TimeSpan.FromSeconds(1));
            InboxReply reply;
            try
            {
                reply = await InboxPipe.ExchangeAsync(pipe, request, cts.Token).ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is OperationCanceledException or IOException)
            {
                return Fail(1, "海印没有及时回执：" + ex.Message);
            }
            if (!reply.Ok)
            {
                return Fail(1, reply.Error ?? "海印拒收");
            }
            return new InboxResult
            {
                Ok = true,
                Pending = reply.Pending,
                Agent = args.Agent,
                Workspace = reply.Workspace ?? WeChatInbox.ChatDirectoryOf(files),
                InboxDir = inboxDir,
                Warnings = reply.Warnings,
            };
        }
    }

    /// <summary>按 App 登记的 exe 路径拉起海印。</summary>
    public static bool LaunchApp(HaiyinPaths paths)
    {
        ArgumentNullException.ThrowIfNull(paths);
        try
        {
            if (!File.Exists(paths.AppPathFile))
            {
                return false;
            }
            var exe = File.ReadAllText(paths.AppPathFile).Trim();
            if (!File.Exists(exe))
            {
                return false;
            }
            var psi = new ProcessStartInfo(exe) { UseShellExecute = true, WorkingDirectory = Path.GetDirectoryName(exe)! };
            if (!string.IsNullOrEmpty(Environment.GetEnvironmentVariable(HaiyinPaths.BaseDirEnvironmentVariable)))
            {
                psi.UseShellExecute = false;
                psi.Environment[HaiyinPaths.BaseDirEnvironmentVariable] = paths.Root;
            }
            using var _ = Process.Start(psi);
            return true;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.ComponentModel.Win32Exception)
        {
            return false;
        }
    }

    private static InboxResult Fail(int code, string error) => new() { Ok = false, Error = error, ExitCode = code };

    private static class NativeMethods
    {
        public const int AsfwAny = -1;

        [System.Runtime.InteropServices.DllImport("user32.dll")]
        [System.Runtime.InteropServices.DefaultDllImportSearchPaths(System.Runtime.InteropServices.DllImportSearchPath.System32)]
        [return: System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.Bool)]
        public static extern bool AllowSetForegroundWindow(int processId);
    }
}

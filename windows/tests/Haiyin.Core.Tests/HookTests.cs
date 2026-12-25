using System.Text;
using System.Text.Json.Nodes;
using Haiyin.Core.Hooks;
using Haiyin.Core.Models;

namespace Haiyin.Core.Tests;

public class HookParserTests
{
    private static readonly DateTimeOffset Now = new(2026, 12, 24, 8, 0, 0, TimeSpan.Zero);

    private static HookStateRecord? Claude(string json, string? pane = "pane-1") =>
        HookParser.Parse(SessionTool.Claude, Encoding.UTF8.GetBytes(json), pane, Now);

    private static HookStateRecord? Agy(string json) =>
        HookParser.Parse(SessionTool.Agy, Encoding.UTF8.GetBytes(json), null, Now);

    [Fact]
    public void ClaudeSessionStartIsIdleWithMetadata()
    {
        var r = Claude("""{"hook_event_name":"SessionStart","session_id":"s1","transcript_path":"C:\\t.jsonl","cwd":"D:\\w","source":"startup"}""")!;

        Assert.Equal(HookState.Idle, r.State);
        Assert.Equal("claude", r.Tool);
        Assert.Equal("s1", r.SessionId);
        Assert.Equal(@"C:\t.jsonl", r.TranscriptPath);
        Assert.Equal(@"D:\w", r.Cwd);
        Assert.Equal("pane-1", r.PaneId);
        Assert.Equal("startup", r.SessionSource);
        Assert.Equal(Now.ToUnixTimeSeconds(), r.StartedAtEpoch);
        Assert.Equal("2026-12-24T08:00:00.000Z", r.UpdatedAt);
    }

    [Fact]
    public void ClaudeUserPromptIsWorkingWithTruncatedPrompt()
    {
        var r = Claude($$"""{"hook_event_name":"UserPromptSubmit","session_id":"s1","prompt":"{{new string('字', 300)}}"}""")!;

        Assert.Equal(HookState.Working, r.State);
        Assert.Equal(201, r.LastPrompt!.Length);
        Assert.EndsWith("…", r.LastPrompt, StringComparison.Ordinal);
    }

    [Fact]
    public void ClaudeAskUserQuestionIsWaitingWithFirstQuestion()
    {
        var r = Claude("""
            {"hook_event_name":"PreToolUse","session_id":"s1","tool_name":"AskUserQuestion",
             "tool_input":{"questions":[{"question":"用哪个数据库？\n请选","options":[]}]}}
            """)!;

        Assert.Equal(HookState.Waiting, r.State);
        Assert.Equal("用哪个数据库？ 请选", r.WaitingDetail);
    }

    [Fact]
    public void ClaudeOtherToolsAreWorkingWithSummary()
    {
        var r = Claude("""{"hook_event_name":"PreToolUse","session_id":"s1","tool_name":"Bash","tool_input":{"command":"dotnet test"}}""")!;

        Assert.Equal(HookState.Working, r.State);
        Assert.Equal("Bash：dotnet test", r.Detail);
    }

    [Fact]
    public void ClaudeStopIsDoneWithLastReply()
    {
        var r = Claude("""{"hook_event_name":"Stop","session_id":"s1","last_assistant_message":"改好了"}""")!;

        Assert.Equal(HookState.Done, r.State);
        Assert.Equal("改好了", r.LastReply);
    }

    [Fact]
    public void ClaudePermissionNotificationIsWaitingButIdlePromptIsIgnored()
    {
        Assert.Equal(HookState.Waiting,
            Claude("""{"hook_event_name":"Notification","session_id":"s1","notification_type":"permission_prompt","message":"允许运行 rm？"}""")!.State);
        Assert.Null(Claude("""{"hook_event_name":"Notification","session_id":"s1","notification_type":"idle_prompt","message":"等你输入"}"""));
    }

    [Fact]
    public void ClaudeStopFailureAndSessionEnd()
    {
        var failure = Claude("""{"hook_event_name":"StopFailure","session_id":"s1","error":{"message":"rate limited"}}""")!;
        Assert.Equal(HookState.Error, failure.State);
        Assert.Equal("rate limited", failure.ErrorDetail);

        Assert.Equal(HookState.Off, Claude("""{"hook_event_name":"SessionEnd","session_id":"s1","reason":"exit"}""")!.State);
    }

    [Theory]
    [InlineData("")]
    [InlineData("not json")]
    [InlineData("[]")]
    [InlineData("""{"session_id":"s1"}""")]
    [InlineData("""{"hook_event_name":"Stop"}""")]
    [InlineData("""{"hook_event_name":"Unknown","session_id":"s1"}""")]
    public void InvalidOrIrrelevantInputReturnsNull(string json)
    {
        Assert.Null(Claude(json));
    }

    [Fact]
    public void AgyAskQuestionIsWaiting()
    {
        var r = Agy("""
            {"hookEventName":"PreToolUse","conversationId":"c1","workspacePaths":["D:\\proj"],
             "toolCall":{"name":"ask_question","args":"{\"questions\":[\"继续吗？\"]}"}}
            """)!;

        Assert.Equal(HookState.Waiting, r.State);
        Assert.Equal("agy", r.Tool);
        Assert.Equal("c1", r.SessionId);
        Assert.Equal(@"D:\proj", r.Cwd);
        Assert.Equal("继续吗？", r.WaitingDetail);
    }

    [Theory]
    [InlineData("""{"hookEventName":"Stop","conversationId":"c1","lastAssistantMessage":"好了"}""", HookState.Done)]
    [InlineData("""{"hookEventName":"Stop","conversationId":"c1","terminationReason":"ERROR"}""", HookState.Error)]
    [InlineData("""{"hookEventName":"Stop","conversationId":"c1","terminationReason":"USER_CANCELED"}""", HookState.Idle)]
    [InlineData("""{"hookEventName":"PreInvocation","conversationId":"c1","lastUserInput":"写测试"}""", HookState.Working)]
    [InlineData("""{"hookEventName":"SessionStart","conversationId":"c1"}""", HookState.Idle)]
    public void AgyEventsMapToStates(string json, HookState expected)
    {
        Assert.Equal(expected, Agy(json)!.State);
    }

    [Fact]
    public void HookStateMapsToSessionStatus()
    {
        Assert.Equal(SessionStatus.Waiting, HookState.Waiting.ToSessionStatus());
        Assert.Equal(SessionStatus.Done, HookState.Done.ToSessionStatus());
        Assert.Equal(SessionStatus.Offline, HookState.Off.ToSessionStatus());
        Assert.True(SessionStatus.IsOnline(HookState.Done.ToSessionStatus()));
    }
}

public class HookStoreTests
{
    private static readonly DateTimeOffset T0 = new(2026, 12, 24, 8, 0, 0, TimeSpan.Zero);

    [Fact]
    public void IngestWritesStateAndAppendsEvents()
    {
        using var dir = new TempDir();
        var paths = new HaiyinPaths(dir.Path);

        HookStore.Ingest(paths, SessionTool.Claude,
            """{"hook_event_name":"SessionStart","session_id":"s1","cwd":"D:\\w","transcript_path":"C:\\t.jsonl"}"""u8, "pane-9", T0);
        var record = HookStore.Ingest(paths, SessionTool.Claude,
            """{"hook_event_name":"UserPromptSubmit","session_id":"s1","prompt":"你好"}"""u8, null, T0.AddSeconds(5))!;

        Assert.Equal(HookState.Working, record.State);
        Assert.Equal(@"D:\w", record.Cwd);
        Assert.Equal(@"C:\t.jsonl", record.TranscriptPath);
        Assert.Equal("pane-9", record.PaneId);
        Assert.Equal(T0.ToUnixTimeSeconds(), record.StartedAtEpoch);

        var statePath = HookStore.StateFilePath(paths, "claude", "s1");
        Assert.Equal(Path.Combine(dir.Path, "hooks", "state", "claude-s1.json"), statePath);
        Assert.Equal(record, HookStore.ReadState(statePath));
        Assert.Contains("你好", File.ReadAllText(statePath), StringComparison.Ordinal);

        var events = File.ReadAllLines(HookStore.EventsFilePath(paths, T0));
        Assert.Equal(2, events.Length);
        Assert.Contains("\"event\":\"UserPromptSubmit\"", events[1], StringComparison.Ordinal);
        Assert.Contains("\"state\":\"working\"", events[1], StringComparison.Ordinal);
    }

    [Fact]
    public void MergeKeepsPromptAndReplyAndClearsStaleWaiting()
    {
        using var dir = new TempDir();
        var paths = new HaiyinPaths(dir.Path);
        HookStore.Ingest(paths, SessionTool.Claude, """{"hook_event_name":"UserPromptSubmit","session_id":"s1","prompt":"问题"}"""u8, null, T0);
        HookStore.Ingest(paths, SessionTool.Claude,
            """{"hook_event_name":"PreToolUse","session_id":"s1","tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"选哪个"}]}}"""u8, null, T0.AddSeconds(1));
        HookStore.Ingest(paths, SessionTool.Claude, """{"hook_event_name":"Stop","session_id":"s1","last_assistant_message":"答完"}"""u8, null, T0.AddSeconds(2));

        var record = HookStore.Ingest(paths, SessionTool.Claude,
            """{"hook_event_name":"PostToolUse","session_id":"s1","tool_name":"Read"}"""u8, null, T0.AddSeconds(3))!;

        Assert.Equal("问题", record.LastPrompt);
        Assert.Equal("答完", record.LastReply);
        Assert.Null(record.WaitingDetail);
    }

    [Fact]
    public void InvalidInputWritesNothing()
    {
        using var dir = new TempDir();
        var paths = new HaiyinPaths(dir.Path);

        Assert.Null(HookStore.Ingest(paths, SessionTool.Claude, "garbage"u8, null, T0));

        Assert.Empty(HookStore.LoadStates(paths));
        Assert.False(File.Exists(HookStore.EventsFilePath(paths, T0)));
    }

    [Fact]
    public void LoadStatesAndLatestForPane()
    {
        using var dir = new TempDir();
        var paths = new HaiyinPaths(dir.Path);
        HookStore.Ingest(paths, SessionTool.Claude, """{"hook_event_name":"SessionStart","session_id":"old"}"""u8, "pane-1", T0);
        HookStore.Ingest(paths, SessionTool.Claude, """{"hook_event_name":"SessionStart","session_id":"new"}"""u8, "pane-1", T0.AddMinutes(1));
        HookStore.Ingest(paths, SessionTool.Agy, """{"hookEventName":"SessionStart","conversationId":"other"}"""u8, "pane-2", T0.AddMinutes(2));
        File.WriteAllText(Path.Combine(paths.HooksState, "broken.json"), "{");

        var all = HookStore.LoadStates(paths);

        Assert.Equal(3, all.Count);
        Assert.Equal("new", HookStore.LatestForPane(all, "pane-1")!.SessionId);
        Assert.Null(HookStore.LatestForPane(all, "pane-x"));
    }

    [Theory]
    [InlineData("abc-123", "abc-123")]
    [InlineData("a/b\\c:d", "a_b_c_d")]
    [InlineData("..", "_")]
    [InlineData("", "_")]
    public void SafeFileNameStripsInvalidCharacters(string raw, string expected)
    {
        Assert.Equal(expected, HookStore.SafeFileName(raw));
    }
}

public class HookInstallerTests
{
    private const string Cli = @"C:\Users\Test User\.haiyin\bin\haiyin.exe";

    private const string ThirdParty = """
        {
          "model": "opus",
          "env": { "HTTPS_PROXY": "http://127.0.0.1:7890" },
          "hooks": {
            "Stop": [ { "hooks": [ { "type": "command", "command": "quotlet notify" } ] } ],
            "PreToolUse": [ { "matcher": "Bash", "hooks": [ { "type": "command", "command": "audit.sh" } ] } ]
          }
        }
        """;

    private static string NewFile(TempDir dir, string? content)
    {
        var path = Path.Combine(dir.Path, ".claude", "settings.json");
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        if (content is not null)
        {
            File.WriteAllText(path, content);
        }
        return path;
    }

    private static JsonObject Read(string path) => JsonNode.Parse(File.ReadAllText(path))!.AsObject();

    [Fact]
    public void HookCommandFitsTheShellEachCliUses()
    {
        Assert.Equal("'C:/Users/Test User/.haiyin/bin/haiyin.exe' hook claude   # haiyin-hook", HookInstaller.HookCommand(SessionTool.Claude, Cli));
        Assert.Equal(@"'C:/O'\''Neil/haiyin.exe' hook claude   # haiyin-hook", HookInstaller.HookCommand(SessionTool.Claude, @"C:\O'Neil\haiyin.exe"));
        Assert.Equal(@"C:\Users\Test^ User\.haiyin\bin\haiyin.exe hook agy   # haiyin-hook", HookInstaller.HookCommand(SessionTool.Agy, Cli));
    }

    [Fact]
    public void AgyCommandRunsUnderCmd()
    {
        using var dir = new TempDir();
        var folder = Path.Combine(dir.Path, "a b (x) & c");
        Directory.CreateDirectory(folder);
        var script = Path.Combine(folder, "t.cmd");
        File.WriteAllText(script, "@echo ran %1 %2");
        using var p = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("cmd.exe")
        {
            ArgumentList = { "/c", HookInstaller.HookCommand(SessionTool.Agy, script) },
            RedirectStandardOutput = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        })!;
        var output = p.StandardOutput.ReadToEnd();
        p.WaitForExit();
        Assert.Equal("ran hook agy", output.Trim());
    }

    [Fact]
    public void RepairAgyOnlyReplacesOwnLegacyCommand()
    {
        using var dir = new TempDir();
        var path = Path.Combine(dir.Path, "hooks.json");
        Assert.False(HookInstaller.RepairAgy(path, Cli));
        HookInstaller.InstallAgy(path, Cli);
        Assert.False(HookInstaller.RepairAgy(path, Cli));

        var root = Read(path);
        var good = root["haiyin"]!.ToJsonString();
        var current = HookInstaller.HookCommand(SessionTool.Agy, Cli);
        var legacy = "'" + Cli.Replace('\\', '/') + "' hook agy   # haiyin-hook";
        foreach (var entries in root["haiyin"]!.AsObject().Select(p => p.Value!.AsArray()))
        {
            var handler = entries[0]!["hooks"] is JsonArray hooks ? hooks[0]! : entries[0]!;
            Assert.Equal(current, handler["command"]!.GetValue<string>());
            handler["command"] = legacy;
        }
        root["other"] = new JsonObject { ["Stop"] = new JsonArray() };
        File.WriteAllText(path, root.ToJsonString());

        Assert.False(HookInstaller.RepairAgy(path, @"D:\elsewhere\haiyin.exe"));
        Assert.True(HookInstaller.RepairAgy(path, Cli));
        Assert.Equal(good, Read(path)["haiyin"]!.ToJsonString());
        Assert.NotNull(Read(path)["other"]);
    }

    [Fact]
    public void ClaudeInstallMergesAfterThirdPartyAndBacksUpOnce()
    {
        using var dir = new TempDir();
        var path = NewFile(dir, ThirdParty);

        var result = HookInstaller.InstallClaude(path, Cli);

        Assert.Equal(HookAction.Installed, result.Action);
        Assert.True(result.BackedUp);
        Assert.Equal(ThirdParty, File.ReadAllText(path + ".haiyin-bak"));
        var root = Read(path);
        Assert.Equal("opus", root["model"]!.GetValue<string>());
        Assert.Equal("http://127.0.0.1:7890", root["env"]!["HTTPS_PROXY"]!.GetValue<string>());
        var stop = root["hooks"]!["Stop"]!.AsArray();
        Assert.Equal(2, stop.Count);
        Assert.Equal("quotlet notify", stop[0]!["hooks"]![0]!["command"]!.GetValue<string>());
        Assert.Contains("# haiyin-hook", stop[1]!["hooks"]![0]!["command"]!.GetValue<string>(), StringComparison.Ordinal);
        Assert.Equal("Bash", root["hooks"]!["PreToolUse"]![0]!["matcher"]!.GetValue<string>());
        Assert.Equal("", root["hooks"]!["PreToolUse"]![1]!["matcher"]!.GetValue<string>());
        Assert.All(HookInstaller.ClaudeEvents, e => Assert.NotNull(root["hooks"]![e]));
        Assert.True(HookInstaller.Status(SessionTool.Claude, path).Installed);
    }

    [Fact]
    public void ClaudeInstallIsIdempotentAndUpdatesChangedPath()
    {
        using var dir = new TempDir();
        var path = NewFile(dir, ThirdParty);
        HookInstaller.InstallClaude(path, Cli);
        var once = File.ReadAllText(path);

        var again = HookInstaller.InstallClaude(path, Cli);
        Assert.Equal(HookAction.Unchanged, again.Action);
        Assert.Equal(once, File.ReadAllText(path));

        var moved = HookInstaller.InstallClaude(path, @"D:\new\haiyin.exe");
        Assert.Equal(HookAction.Updated, moved.Action);
        Assert.False(moved.BackedUp);
        var stop = Read(path)["hooks"]!["Stop"]!.AsArray();
        Assert.Equal(2, stop.Count);
        Assert.StartsWith("'D:/new/haiyin.exe'", stop[1]!["hooks"]![0]!["command"]!.GetValue<string>(), StringComparison.Ordinal);
    }

    [Fact]
    public void ClaudeUninstallRemovesOnlyManagedEntries()
    {
        using var dir = new TempDir();
        var path = NewFile(dir, ThirdParty);
        HookInstaller.InstallClaude(path, Cli);

        var result = HookInstaller.UninstallClaude(path);

        Assert.Equal(HookAction.Removed, result.Action);
        var root = Read(path);
        var hooks = root["hooks"]!.AsObject();
        Assert.Equal(["Stop", "PreToolUse"], hooks.Select(p => p.Key));
        Assert.Equal("quotlet notify", hooks["Stop"]![0]!["hooks"]![0]!["command"]!.GetValue<string>());
        Assert.Single(hooks["PreToolUse"]!.AsArray());
        Assert.DoesNotContain("haiyin-hook", File.ReadAllText(path), StringComparison.Ordinal);
        Assert.False(HookInstaller.Status(SessionTool.Claude, path).Installed);
        Assert.Equal(HookAction.Unchanged, HookInstaller.UninstallClaude(path).Action);
    }

    [Fact]
    public void ClaudeInstallCreatesMissingFileWithoutBackup()
    {
        using var dir = new TempDir();
        var path = NewFile(dir, null);

        var result = HookInstaller.InstallClaude(path, Cli);

        Assert.Equal(HookAction.Installed, result.Action);
        Assert.False(result.BackedUp);
        Assert.False(File.Exists(path + ".haiyin-bak"));
        Assert.True(HookInstaller.Status(SessionTool.Claude, path).Installed);
    }

    [Theory]
    [InlineData("{ not json")]
    [InlineData("[1,2]")]
    [InlineData("""{"hooks": "oops"}""")]
    public void ClaudeInstallRefusesToOverwriteInvalidConfig(string content)
    {
        using var dir = new TempDir();
        var path = NewFile(dir, content);

        Assert.ThrowsAny<Exception>(() => HookInstaller.InstallClaude(path, Cli));
        Assert.Equal(content, File.ReadAllText(path));
        Assert.False(HookInstaller.Status(SessionTool.Claude, path).Installed);
    }

    [Fact]
    public void AgyInstallUsesOwnKeyAndUninstallKeepsOthers()
    {
        using var dir = new TempDir();
        var path = Path.Combine(dir.Path, ".gemini", "config", "hooks.json");
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllText(path, """{"other":{"Stop":[{"type":"command","command":"notify"}]}}""");

        Assert.Equal(HookAction.Installed, HookInstaller.InstallAgy(path, Cli).Action);
        Assert.True(HookInstaller.Status(SessionTool.Agy, path).Installed);
        Assert.Equal(HookAction.Unchanged, HookInstaller.InstallAgy(path, Cli).Action);
        var spec = Read(path)["haiyin"]!;
        Assert.Equal(5, spec["Stop"]![0]!["timeout"]!.GetValue<int>());
        Assert.Equal("", spec["PreToolUse"]![0]!["matcher"]!.GetValue<string>());

        Assert.Equal(HookAction.Removed, HookInstaller.UninstallAgy(path).Action);
        var root = Read(path);
        Assert.Null(root["haiyin"]);
        Assert.Equal("notify", root["other"]!["Stop"]![0]!["command"]!.GetValue<string>());
    }

    [Fact]
    public void AgyUninstallAlsoCleansMarkedEntriesMovedElsewhere()
    {
        using var dir = new TempDir();
        var path = Path.Combine(dir.Path, "hooks.json");
        File.WriteAllText(path, """
            {"mine":{"Stop":[{"type":"command","command":"x hook agy # haiyin-hook"},{"type":"command","command":"keep"}],
                     "PreToolUse":[{"matcher":"","hooks":[{"type":"command","command":"y # haiyin-hook"}]}]}}
            """);

        Assert.Equal(HookAction.Removed, HookInstaller.UninstallAgy(path).Action);

        var mine = Read(path)["mine"]!.AsObject();
        Assert.Equal(["Stop"], mine.Select(p => p.Key));
        Assert.Equal("keep", mine["Stop"]![0]!["command"]!.GetValue<string>());
    }

    [Fact]
    public void TargetPathsFollowEachTool()
    {
        Assert.Equal(@"C:\u\.claude\settings.json", HookInstaller.TargetPath(SessionTool.Claude, @"C:\u"));
        Assert.Equal(@"C:\u\.gemini\config\hooks.json", HookInstaller.TargetPath(SessionTool.Agy, @"C:\u"));
    }
}

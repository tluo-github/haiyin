using Haiyin.Core.Storage;

namespace Haiyin.Core.Tests;

/// <summary>每个测试一个独立临时目录，结束时清掉连接池并删除。</summary>
internal sealed class TempDir : IDisposable
{
    public TempDir()
    {
        Path = System.IO.Path.Combine(System.IO.Path.GetTempPath(), "haiyin-tests", Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(Path);
    }

    public string Path { get; }

    public void Dispose()
    {
        try
        {
            // 先摘掉目录联接（只删联接本身），否则递归删除会把它当卷挂载点处理而报拒绝访问。
            RemoveLinks(Path);
            Directory.Delete(Path, recursive: true);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            // 杀毒软件偶尔占用文件，不影响测试结论。
        }
    }

    private static void RemoveLinks(string dir)
    {
        foreach (var sub in Directory.EnumerateDirectories(dir))
        {
            if (Skills.Junction.IsLink(sub))
            {
                Skills.Junction.Remove(sub);
            }
            else
            {
                RemoveLinks(sub);
            }
        }
    }
}

/// <summary>临时数据目录 + 已迁移的数据库。</summary>
internal sealed class TestDb : IDisposable
{
    private readonly TempDir _dir = new();

    public TestDb()
    {
        Paths = new HaiyinPaths(_dir.Path);
        Db = HaiyinDb.Open(Paths);
    }

    public HaiyinPaths Paths { get; }
    public HaiyinDb Db { get; }

    public void Dispose()
    {
        Db.Dispose();
        _dir.Dispose();
    }
}

/// <summary>可手动拨动的时钟。</summary>
internal sealed class FakeClock(DateTimeOffset start) : TimeProvider
{
    private DateTimeOffset _now = start;

    public override DateTimeOffset GetUtcNow() => _now;

    public void Advance(TimeSpan by) => _now += by;
}

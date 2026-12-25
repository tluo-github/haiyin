namespace Haiyin.Core.Tests;

public class HaiyinPathsTests
{
    [Fact]
    public void ResolveRootDefaultsToDotHaiyinUnderUserProfile()
    {
        var profile = Path.Combine(Path.GetTempPath(), "fake-profile");

        var root = HaiyinPaths.ResolveRoot(null, profile);

        Assert.Equal(Path.Combine(Path.GetFullPath(profile), ".haiyin"), root);
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    public void ResolveRootIgnoresBlankOverride(string overrideDir)
    {
        var profile = Path.Combine(Path.GetTempPath(), "fake-profile");

        Assert.Equal(HaiyinPaths.ResolveRoot(null, profile), HaiyinPaths.ResolveRoot(overrideDir, profile));
    }

    [Fact]
    public void ResolveRootUsesOverrideAndTrimsTrailingSeparator()
    {
        var target = Path.Combine(Path.GetTempPath(), "haiyin-override");

        var root = HaiyinPaths.ResolveRoot(target + Path.DirectorySeparatorChar, "unused");

        Assert.Equal(Path.GetFullPath(target), root);
    }

    [Fact]
    public void ResolveRootExpandsEnvironmentVariables()
    {
        var root = HaiyinPaths.ResolveRoot(@"%TEMP%\haiyin-env", "unused");

        Assert.Equal(Path.GetFullPath(Path.Combine(Environment.GetEnvironmentVariable("TEMP")!, "haiyin-env")), root);
    }

    [Fact]
    public void SubdirectoriesAndDatabaseLiveUnderRoot()
    {
        using var dir = new TempDir();
        var paths = new HaiyinPaths(dir.Path);

        Assert.Equal(Path.Combine(dir.Path, "bin"), paths.Bin);
        Assert.Equal(Path.Combine(dir.Path, "hooks", "state"), paths.HooksState);
        Assert.Equal(Path.Combine(dir.Path, "hooks", "panes"), paths.HooksPanes);
        Assert.Equal(Path.Combine(dir.Path, "skills"), paths.Skills);
        Assert.Equal(Path.Combine(dir.Path, "cards"), paths.Cards);
        Assert.Equal(Path.Combine(dir.Path, "logs"), paths.Logs);
        Assert.Equal(Path.Combine(dir.Path, "haiyin.sqlite"), paths.Database);
    }

    [Fact]
    public void EnsureCreatedBuildsAllDirectoriesAndIsIdempotent()
    {
        using var dir = new TempDir();
        var paths = new HaiyinPaths(Path.Combine(dir.Path, "nested", ".haiyin"));

        paths.EnsureCreated().EnsureCreated();

        Assert.All(paths.Directories, d => Assert.True(Directory.Exists(d), d));
        Assert.False(File.Exists(paths.Database));
    }

    [Fact]
    public void ConstructorRejectsBlankRoot()
    {
        Assert.ThrowsAny<ArgumentException>(() => new HaiyinPaths(" "));
    }
}

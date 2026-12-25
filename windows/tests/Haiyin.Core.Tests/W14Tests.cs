using Haiyin.Core.Storage;

namespace Haiyin.Core.Tests;

/// <summary>W14：对话区背景图设置。</summary>
public class W14Tests
{
    [Fact]
    public void OpacityDefaultsAndClamps()
    {
        using var t = new TestDb();
        var settings = new SettingsStore(t.Db);
        Assert.Equal(0.85, settings.GetWallpaperOpacity());

        settings.SetWallpaperOpacity(0.05);
        Assert.Equal(0.15, settings.GetWallpaperOpacity());
        settings.SetWallpaperOpacity(3);
        Assert.Equal(1.0, settings.GetWallpaperOpacity());
        settings.SetWallpaperOpacity(0.5);
        Assert.Equal(0.5, settings.GetWallpaperOpacity());
        settings.SetWallpaperOpacity(double.NaN);
        Assert.Equal(0.85, settings.GetWallpaperOpacity());

        settings.Set(SettingKeys.WallpaperOpacity, "不是数字");
        Assert.Equal(0.85, settings.GetWallpaperOpacity());
        settings.Set(SettingKeys.WallpaperOpacity, "0.01");
        Assert.Equal(0.15, settings.GetWallpaperOpacity());
    }

    [Fact]
    public void PathRoundTripsAndClears()
    {
        using var t = new TestDb();
        var settings = new SettingsStore(t.Db);
        Assert.Null(settings.GetWallpaperPath());

        settings.SetWallpaperPath(@"  D:\照片\海边.jpg ");
        Assert.Equal(@"D:\照片\海边.jpg", settings.GetWallpaperPath());

        settings.SetWallpaperPath(null);
        Assert.Null(settings.GetWallpaperPath());
        settings.SetWallpaperPath("   ");
        Assert.Null(settings.GetWallpaperPath());
    }
}

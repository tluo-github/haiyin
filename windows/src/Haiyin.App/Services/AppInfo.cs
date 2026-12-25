using System.Reflection;

namespace Haiyin.App.Services;

internal static class AppInfo
{
    /// <summary>程序版本（去掉 +提交哈希 后缀），如 1.6.0。</summary>
    public static string Version
    {
        get
        {
            var version = typeof(AppInfo).Assembly
                .GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion ?? "0.0.0";
            var plus = version.IndexOf('+', StringComparison.Ordinal);
            return plus >= 0 ? version[..plus] : version;
        }
    }
}

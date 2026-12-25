namespace Haiyin.Core.Setup;

/// <summary>
/// 把随 App 打包的 <c>haiyin.exe</c> 及其依赖部署到 <c>%USERPROFILE%\.haiyin\bin\</c>（hooks 固定调用这里）。
/// 只复制缺失或大小 / 修改时间不同的文件；目标被正在运行的 hook 占用时跳过，下次启动再补。
/// </summary>
public static class CliDeployer
{
    public sealed record Result(int Copied, int Skipped, int Locked);

    public static Result Deploy(string sourceDir, string targetDir)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(sourceDir);
        ArgumentException.ThrowIfNullOrWhiteSpace(targetDir);
        if (!Directory.Exists(sourceDir))
        {
            return new Result(0, 0, 0);
        }

        int copied = 0, skipped = 0, locked = 0;
        foreach (var source in Directory.EnumerateFiles(sourceDir, "*", SearchOption.AllDirectories))
        {
            var relative = Path.GetRelativePath(sourceDir, source);
            var target = Path.Combine(targetDir, relative);
            var src = new FileInfo(source);
            var dst = new FileInfo(target);
            if (dst.Exists && dst.Length == src.Length && dst.LastWriteTimeUtc == src.LastWriteTimeUtc)
            {
                skipped++;
                continue;
            }
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(target)!);
                var temp = target + ".haiyin-new";
                File.Copy(source, temp, overwrite: true);
                File.SetLastWriteTimeUtc(temp, src.LastWriteTimeUtc);
                File.Move(temp, target, overwrite: true);
                copied++;
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                locked++;
            }
        }
        return new Result(copied, skipped, locked);
    }
}

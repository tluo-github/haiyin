namespace Haiyin.Core.Updates;

/// <summary>GitHub 最新发布里的 Windows 安装包。</summary>
public sealed record UpdateRelease(string Tag, Version Version, string FileName, string Sha256, Uri DownloadUrl, string? Notes);

/// <summary>检查结果：<see cref="Release"/> 为 null 表示已是最新（<see cref="Reason"/> 说明原因）。</summary>
public sealed record UpdateCheckResult(Version Current, UpdateRelease? Release, string Reason)
{
    public bool HasUpdate => Release is not null;
}

/// <summary>下载进度：已下载 / 总字节（总数未知为 null）。</summary>
public readonly record struct DownloadProgress(long Received, long? Total);

/// <summary>更新失败（网络、校验、发布内容不对），消息直接给人看。</summary>
public sealed class UpdateException(string message, Exception? inner = null) : Exception(message, inner);

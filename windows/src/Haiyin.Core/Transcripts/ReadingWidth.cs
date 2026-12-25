namespace Haiyin.Core.Transcripts;

/// <summary>对话阅读列宽度：960 以内占满（同 Mac 端），窗口更大时占 72%，最宽 1600，全屏不至于只剩中间一条。</summary>
public static class ReadingWidth
{
    public static double For(double available) =>
        Math.Max(200, Math.Min(available, Math.Clamp(available * 0.72, 960, 1600)));

    /// <summary>用户气泡最宽占阅读列的 85%（同 Mac 端）。</summary>
    public static double Bubble(double reading) => reading * 0.85;
}

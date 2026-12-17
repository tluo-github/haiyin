import Foundation

/// 收件面板里「用哪个 AI」的一行：一个工具 + 一个账号（T59）。
/// 额度由 App 从本地文件读好再传进来，这里只做判断，方便单测。
public struct InboxAgentOption: Equatable, Identifiable {
  /// 任一窗口用到这么多就算用尽
  public static let exhaustedPercent = 95.0

  public let agent: String
  /// 内部档案名；nil = 这个工具没存多账号档案，用它自己的登录
  public let account: String?
  /// 本周还剩多少（百分比）；没有额度数据为 nil
  public let weekLeft: Double?
  public let exhausted: Bool
  /// 查额度报错（且没拿到数据时界面写「额度未知（查询出错）」）；不算用尽
  public let failed: Bool

  public var id: String { agent + "|" + (account ?? "") }

  /// usedPercents：界面上展示的几个窗口的已用百分比；weekUsed：本周窗口已用；failed：查额度报错。
  /// 用尽 = 真有数据且任一窗口 ≥95%。报错没数据只算「额度未知」（12-14 大脑定：没开知量的 Mac 查额度常失败，不能把能用的号标红）。
  public init(agent: String, account: String?, usedPercents: [Double], weekUsed: Double?, failed: Bool) {
    self.agent = agent
    self.account = account
    self.failed = failed
    exhausted = usedPercents.contains { $0 >= Self.exhaustedPercent }
    weekLeft = (weekUsed ?? usedPercents.max()).map { max(0, 100 - $0) }
  }

  public func matches(agent: String?, account: String?) -> Bool {
    self.agent == agent && (self.account ?? "") == (account ?? "")
  }

  /// 默认选中：① 这个聊天上次用的，没用尽就选它；② 否则选本周剩余最多的，剩余一样时优先调用方给的工具；
  /// ③ 有数据的都用尽或都没数据时，在额度未知的里选调用方给的工具（没给就第一行）；④ 全都用尽也照样给一个，仍可点。
  public static func defaultChoice(_ options: [Self], memory: InboxMemory?, preferred: String?) -> Self? {
    if let memory, let agent = memory.agent,
       let hit = options.first(where: { $0.matches(agent: agent, account: memory.account) }), !hit.exhausted {
      return hit
    }
    let usable = options.filter { !$0.exhausted }
    let known = usable.filter { $0.weekLeft != nil }
    if !known.isEmpty {
      // 按整数百分比比较，避免 0.3% 的差别压过「优先调用方给的工具」
      func rank(_ o: Self) -> (Int, Int) { (Int((o.weekLeft ?? 0).rounded()), o.agent == preferred ? 1 : 0) }
      return known.enumerated().max { a, b in
        let (x, y) = (rank(a.element), rank(b.element))
        return x != y ? x < y : a.offset > b.offset
      }?.element
    }
    let pool = usable.isEmpty ? options : usable
    return pool.first { $0.agent == preferred } ?? pool.first
  }
}

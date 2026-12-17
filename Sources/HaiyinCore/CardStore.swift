import Foundation

/// 卡片读取与收件卡片标识工具（`~/Documents/海印/config/cards/<分组>/<序号>-<名字>.json`）
/// 支持 `HAIYIN_SKILL_HOME` 隔离测试目录。
public enum CardStore {
  public static let inboxCardPrefix = "card:"

  public struct LoadResult: Sendable {
    public var cards: [HaiyinAction]
    public var errors: [String]
    public init(cards: [HaiyinAction], errors: [String]) {
      self.cards = cards
      self.errors = errors
    }
  }

  /// 当前生效的卡片目录：若设置了 `HAIYIN_SKILL_HOME` 则隔离到其下 `Documents/海印/config/cards`
  public static func effectiveCardsDir(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
    if let raw = env[SkillLinks.homeOverrideEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
      let home = URL(fileURLWithPath: HaiyinPaths.expand(raw)).standardizedFileURL.path
      return home + "/Documents/海印/config/cards"
    }
    return HaiyinPaths.cardsDir
  }

  /// 读取卡片目录下的分组名列表（按 通用 → 其他字母序）
  public static func packNames(in cardsDir: String) -> [String] {
    let fm = FileManager.default
    return ((try? fm.contentsOfDirectory(atPath: cardsDir)) ?? [])
      .filter { !$0.hasPrefix(".") }
      .filter { name in
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: cardsDir + "/" + name, isDirectory: &isDir) && isDir.boolValue
      }
      .sorted { a, b in
        if a == "通用" { return true }
        if b == "通用" { return false }
        return a < b
      }
  }

  /// 从 `cardsDir` 读取全部卡片（可选按 `enabledPacks` 过滤分组）
  public static func loadAll(
    cardsDir: String? = nil,
    enabledPacks: [String]? = nil,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) -> LoadResult {
    let dir = cardsDir ?? effectiveCardsDir(env: env)
    let fm = FileManager.default
    var packs = packNames(in: dir)
    if let enabledPacks {
      let enabledSet = Set(enabledPacks)
      packs = packs.filter { enabledSet.contains($0) }
    }

    var cards: [HaiyinAction] = []
    var errors: [String] = []

    for pack in packs {
      let packPath = dir + "/" + pack
      let names = ((try? fm.contentsOfDirectory(atPath: packPath)) ?? [])
        .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
        .sorted()
      for fileName in names {
        let fullPath = packPath + "/" + fileName
        do {
          let data = try Data(contentsOf: URL(fileURLWithPath: fullPath))
          var card = try JSONDecoder().decode(HaiyinAction.self, from: data)
          card.id = "\(pack)/\(String(fileName.dropLast(5)))"
          card.pack = pack
          card.file = fullPath
          cards.append(card)
        } catch {
          errors.append("cards/\(pack)/\(fileName)：\(describeDecodingError(error))")
        }
      }
    }

    return LoadResult(cards: cards, errors: errors)
  }

  /// 按卡片 ID（`<分组>/<文件名不含.json>` 或带 `card:` 前缀）查找卡片
  public static func loadCard(
    id rawID: String,
    cardsDir: String? = nil,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) -> HaiyinAction? {
    let cleanID = parseInboxCardID(rawID) ?? rawID
    return loadAll(cardsDir: cardsDir, enabledPacks: nil, env: env).cards.first { $0.id == cleanID }
  }

  /// 读取 config.json 中启用的分组（若配置不存在或未填则不限分组）
  public static func enabledPacksFromConfig(configFile: String = HaiyinPaths.configFile) -> [String]? {
    struct PartialConfig: Decodable { var enabledPacks: [String]? }
    guard let data = FileManager.default.contents(atPath: configFile),
          let cfg = try? JSONDecoder().decode(PartialConfig.self, from: data),
          let packs = cfg.enabledPacks, !packs.isEmpty else {
      return nil
    }
    return packs
  }

  /// 构造收件面板与群名记忆使用的卡片选择标识（`card:<分组>/<文件名>`）
  public static func inboxSelection(forCardID cardID: String) -> String {
    inboxCardPrefix + cardID
  }

  /// 解析带 `card:` 前缀的收件选择标识，返回卡片 ID；不是卡片标识返回 nil
  public static func parseInboxCardID(_ selection: String) -> String? {
    guard selection.hasPrefix(inboxCardPrefix) else { return nil }
    let id = String(selection.dropFirst(inboxCardPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    return id.isEmpty ? nil : id
  }

  public static func describeDecodingError(_ error: Error) -> String {
    switch error {
    case DecodingError.keyNotFound(let k, _):
      return "缺少字段 \(k.stringValue)"
    case DecodingError.typeMismatch(_, let c), DecodingError.valueNotFound(_, let c):
      let path = c.codingPath.map(\.stringValue).joined(separator: ".")
      return path.isEmpty ? "字段类型不对" : "字段 \(path) 类型不对"
    case DecodingError.dataCorrupted(let c):
      return "JSON 格式错误：\(c.debugDescription)"
    default:
      return error.localizedDescription
    }
  }
}

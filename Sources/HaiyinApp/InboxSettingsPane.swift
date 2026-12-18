import AccountCore
import HaiyinCore
import SwiftUI

struct InboxSettingsPane: View {
  private let store = InboxStore()
  @State private var rows = [InboxMemory]()
  @State private var cards = [HaiyinAction]()
  @State private var skills = [String]()
  /// 「工具|档案名」→ 登录邮箱，用来把记忆里的内部档案名显示成邮箱
  @State private var emails = [String: String]()
  @State private var recent = [InboxManifest]()
  @State private var failure: String?

  private func selectionLabel(_ raw: String) -> String {
    if raw.isEmpty { return "让 AI 自己选" }
    if let cardID = CardStore.parseInboxCardID(raw) {
      if let matched = cards.first(where: { $0.id == cardID }) {
        return "卡片 · \(matched.name)"
      }
      return "卡片 · \(cardID)"
    }
    return raw
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("收件").font(.headline)
      Text("群名记忆").font(.callout.bold())
      if rows.isEmpty { Text("还没有记住的聊天").foregroundStyle(.secondary) }
      ForEach(rows.indices, id: \.self) { index in
        let row = rows[index]
        HStack {
          VStack(alignment: .leading) {
            Text(row.chat)
            Text(([row.source] + used(row)).joined(separator: " · "))
              .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
          }
          Spacer()
          Menu(selectionLabel(row.skill)) {
            Button("让 AI 自己选") {
              var changed = row
              changed.skill = ""
              changed.updatedAt = HaiyinTime.nowISO()
              save(changed)
            }
            if !cards.isEmpty {
              Divider()
              ForEach(cards) { card in
                Button("卡片 · \(card.name)") {
                  var changed = row
                  changed.skill = CardStore.inboxSelection(forCardID: card.id)
                  changed.updatedAt = HaiyinTime.nowISO()
                  save(changed)
                }
              }
            }
            if !skills.isEmpty {
              Divider()
              ForEach(skills, id: \.self) { skill in
                Button("技能 · \(skill)") {
                  var changed = row
                  changed.skill = skill
                  changed.updatedAt = HaiyinTime.nowISO()
                  save(changed)
                }
              }
            }
          }.frame(maxWidth: 210)
          Button(role: .destructive) { save(row, delete: true) } label: { Image(systemName: "trash") }.help("删除记忆")
        }
      }
      Divider()
      Text("最近收件").font(.callout.bold())
      if recent.isEmpty { Text("还没有收件").foregroundStyle(.secondary) }
      ForEach(recent.indices, id: \.self) { index in
        let item = recent[index]
        HStack {
          VStack(alignment: .leading) {
            Text(item.chat).lineLimit(1)
            Text("\(item.source) · \(HaiyinPaths.pretty(item.directory.path))")
              .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
          }
          Spacer()
          if let date = HaiyinTime.parse(item.receivedAt) {
            Text(date.formatted(date: .numeric, time: .shortened)).font(.caption).foregroundStyle(.secondary)
          }
          Button("打开") {
            if !NSWorkspace.shared.open(item.directory) { failure = "无法打开材料目录：\(item.directory.path)" }
          }
        }
      }
      if let failure { Text(failure).foregroundStyle(.red) }
    }
    .padding(16).surfaceCard(radius: 12)
    .onAppear { reload() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload() }
  }

  /// 上次在收件面板里选的 AI 和账号，如「agy」「alice@example.com」；旧记忆没有就不显示
  private func used(_ row: InboxMemory) -> [String] {
    guard let agent = row.agent else { return [] }
    guard let account = row.account else { return [agent] }
    return [agent, emails[agent + "|" + account] ?? account]
  }

  private func reload() {
    let snapshot = AccountManager.listAll(checkKeychain: false)
    let usage = AccountManager.loadCachedUsage()
    var map = [String: String]()
    for (tool, saved) in [(AccountTool.claude, snapshot.claude), (.agy, snapshot.agy), (.codex, snapshot.codex)] {
      for profile in AccountManager.withCachedIdentity(saved, usage: usage[tool], allowCachedEmail: true) {
        if let email = profile.loginEmail { map[tool.rawValue + "|" + profile.name] = email }
      }
    }
    emails = map
    do { rows = try store.memories(); failure = nil }
    catch { failure = "无法读取群名记忆：\(error.localizedDescription)" }
    cards = CardStore.loadAll(enabledPacks: CardStore.enabledPacksFromConfig()).cards.filter { $0.isAI && !$0.isBuiltin }
    skills = SkillLinks.list().filter { $0.skillFileExists && ($0.agentsLinked || $0.claudeLinked || $0.openCodeLinked) }.map(\.name)
    recent = store.recent()
  }

  private func save(_ row: InboxMemory, delete: Bool = false) {
    do { try store.update(row, delete: delete); reload() }
    catch { failure = "无法更新群名记忆：\(error.localizedDescription)" }
  }
}

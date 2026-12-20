import AppKit
import HaiyinCore
import SwiftUI

// 成员信息卡（T29 建，T28 在群聊 / 会话右侧信息栏复用）：
// 点头像、名字或作战地图节点，就在右侧信息栏（约 264pt）里看「这个 AI 是谁、在干什么、在哪干、干过什么」。
// 数据只读 members.json（Collab.rows）+ TODO.md（Collab.data.boards）+ events.jsonl（Collab.data.events），不写任何文件。
// 本视图只出内容，不带外框与滚动：外层信息栏自己决定标题、关闭 / 返回按钮和 ScrollView。

struct MemberInfoCard: View {
  @Environment(Collab.self) private var collab
  /// 成员 ID（members.json 的 id；分屏 ID 或显示名也认）
  var memberID: String
  @State private var openedTask: TodoItem?

  var body: some View {
    if let row = collab.member(memberID) {
      content(row)
        .sheet(item: $openedTask) { item in
          if let b = collab.board(row.project) { TodoDetail(item: item, board: b) }
        }
    } else {
      InfoEmpty(symbol: "person.crop.circle.badge.questionmark", text: "找不到成员「\(memberID)」，可能已从 members.json 删除")
    }
  }

  private func content(_ row: AgentRow) -> some View {
    let board = collab.board(row.project)
    let currentID = row.task.map(TaskID.base)
    let current = currentID.flatMap { id in board?.items.last { $0.id == id } }
    let mine = collab.events(of: row)
    let handled = collab.tasksHandled(by: row).filter { $0 != currentID }

    return VStack(alignment: .leading, spacing: 16) {
      identity(row)

      if row.isBrain == false || currentID != nil {
        InfoSection(title: row.state == .missing ? "最后的任务" : "当前任务") {
          if let id = currentID {
            currentTask(id: id, item: current, row: row, board: board)
          } else {
            Text("手上没有任务")
              .font(.system(size: 11.5))
              .foregroundStyle(.tertiary)
          }
        }
      }

      InfoSection(title: "干活环境") {
        workplace(row, current: current)
      }

      InfoSection(title: "最近动态") {
        if mine.isEmpty {
          Text("events.jsonl 里还没有它的记录")
            .font(.system(size: 11.5))
            .foregroundStyle(.tertiary)
        } else {
          VStack(alignment: .leading, spacing: 8) {
            ForEach(mine.suffix(3).reversed()) { e in InfoEventLine(event: e) }
          }
        }
      }

      if !handled.isEmpty {
        InfoSection(title: "做过的任务 \(handled.count)") {
          VStack(alignment: .leading, spacing: 4) {
            ForEach(handled.prefix(12), id: \.self) { id in
              let item = board?.items.last { $0.id == id }
              Button { if let item { openedTask = item } } label: {
                HStack(spacing: 6) {
                  Image(systemName: item?.column == .done ? "checkmark.circle.fill" : "circle.dashed")
                    .font(.system(size: 10))
                    .foregroundStyle(item?.column == .done ? Color.green : Color.secondary)
                  Text(id)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                  Text(item?.shortTitle ?? "")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                  Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .disabled(item == nil)
            }
          }
        }
      }

      actions(row, current: current)
    }
  }

  // MARK: 身份

  private func identity(_ row: AgentRow) -> some View {
    let role = MemberVisual.collabRole(for: row, multiCollab: true)
    let account = row.conf?.account ?? row.account
    return VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .center, spacing: 10) {
        MemberAvatar(visual: MemberVisual.forRole(role, tool: row.tool), size: 38)
        VStack(alignment: .leading, spacing: 4) {
          Text(row.title)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(2)
            .textSelection(.enabled)
          HStack(spacing: 5) {
            if let label = MemberVisual.roleLabel(role) {
              RoleTag(label: label, tint: MemberVisual.roleTint(role))
            }
            Text(MemberVisual.toolName(row.tool) ?? row.tool)
              .font(.system(size: 10.5, weight: .medium))
              .foregroundStyle(.secondary)
            StateIndicator(state: row.state)
          }
        }
        Spacer(minLength: 0)
      }

      if row.state == .error, let ed = row.errorDetail, !ed.isEmpty {
        Label(ed, systemImage: "exclamationmark.triangle.fill")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(DS.stateError)
          .padding(.horizontal, 8)
          .padding(.vertical, 6)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.stateError.opacity(0.1)))
      } else if row.state == .waiting, let wd = row.waitingDetail, !wd.isEmpty {
        Label("等批准：\(wd)", systemImage: "hand.raised.fill")
          .font(.system(size: 11))
          .foregroundStyle(AgentState.waiting.color)
          .lineLimit(2)
      }

      VStack(alignment: .leading, spacing: 4) {
        InfoKV(key: "成员 ID", value: row.conf?.id ?? row.id, mono: true)
        if let account, !account.isEmpty { InfoKV(key: "账号", value: account) }
        if !row.project.isEmpty { InfoKV(key: "项目", value: row.project) }
      }
    }
  }

  // MARK: 当前任务

  private func currentTask(id: String, item: TodoItem?, row: AgentRow, board: TodoBoard?) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        TaskIDBadge(id: id, tint: (item?.column ?? .active).color)
        Text(item?.title ?? collab.taskTitle(id, project: row.project) ?? "TODO.md 里没有这一条")
          .font(.system(size: 12.5, weight: .semibold))
          .foregroundStyle(.primary)
          .lineLimit(2)
      }
      if let gist = item?.gist, !gist.isEmpty {
        Text(gist)
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      if let item {
        HStack(spacing: 6) {
          if !item.status.isEmpty {
            Text(item.status.count > 24 ? String(item.status.prefix(24)) + "…" : item.status)
              .font(.system(size: 10.5))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .help(item.status)
          }
        }
        if !item.deps.isEmpty {
          DepsLine(deps: item.deps, board: board)
        }
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(DS.subtleFill))
  }

  // MARK: 干活环境

  private func workplace(_ row: AgentRow, current: TodoItem?) -> some View {
    let path = row.worktree?.worktreeRoot ?? row.path
    let branch = row.worktree?.branch
    let span = row.task.map { collab.taskSpan(TaskID.base($0), project: row.project) }
    let start = span?.start ?? row.since
    let merged = span?.merged
    return VStack(alignment: .leading, spacing: 4) {
      InfoKV(key: row.worktree?.isLinkedWorktree == true ? "副本" : "目录", value: Paths.pretty(path), mono: true, middle: true)
      if let branch, !branch.isEmpty {
        InfoKV(key: "分支", value: branch, mono: true)
      } else if let w = current?.workplace, !w.isEmpty {
        InfoKV(key: "TODO", value: w, mono: true, middle: true)
      }
      if let start {
        InfoKV(key: "开工", value: InfoTime.text(start))
        if let merged, merged >= start {
          InfoKV(key: "合并", value: InfoTime.text(merged) + " · 耗时 " + spanText(merged.timeIntervalSince(start)))
        } else if row.state != .missing {
          InfoKV(key: "已干", value: spanText(Date().timeIntervalSince(start)))
        }
      }
    }
  }

  // MARK: 按钮

  private func actions(_ row: AgentRow, current: TodoItem?) -> some View {
    let path = row.worktree?.worktreeRoot ?? row.path
    let exists = !path.isEmpty && FileManager.default.fileExists(atPath: path)
    return VStack(spacing: 6) {
      Button {
        collab.selected = row.id
        collab.sessionMemberCard = false
        collab.view = .live
        Haiyin.shared.pane = .collab
      } label: {
        Label("看对话", systemImage: "bubble.left.and.bubble.right")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .disabled(row.session == nil && row.state == .missing)

      HStack(spacing: 6) {
        Button { NSWorkspace.shared.open(URL(fileURLWithPath: path)) } label: {
          Label("打开副本", systemImage: "folder")
            .frame(maxWidth: .infinity)
        }
        .disabled(!exists)
        .help(exists ? "在访达里打开 \(Paths.pretty(path))" : "副本文件夹已不存在")

        Button { if let current { openedTask = current } } label: {
          Label("看 TODO 条目", systemImage: "doc.text")
            .frame(maxWidth: .infinity)
        }
        .disabled(current == nil)
      }
      .buttonStyle(.bordered)
    }
    .controlSize(.small)
    .font(.system(size: 11.5, weight: .medium))
  }
}

/// 没派给任何人的任务（排队中的条目）点开时的信息卡：和成员卡同一套排版
struct TaskInfoCard: View {
  @Environment(Collab.self) private var collab
  var taskID: String
  var project: String
  @State private var opened: TodoItem?

  var body: some View {
    let board = collab.board(project)
    let evs = collab.taskEvents(taskID, project: project)
    let fallbackItem: TodoItem? = {
      guard let merge = evs.last(where: { $0.kind == "merge" }) else { return nil }
      let owner = [merge.agent, merge.by]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty } ?? ""
      return TodoItem(
        id: taskID,
        order: "",
        title: TaskBoardView.cleanMergedTitle(merge.text ?? "", taskID: taskID),
        detail: "",
        owner: owner,
        status: "已合并",
        column: .done,
        section: ""
      )
    }()
    let fromBoard = board?.items.last(where: { $0.id == taskID })
    if let item = fromBoard ?? fallbackItem {
      VStack(alignment: .leading, spacing: 16) {
        VStack(alignment: .leading, spacing: 8) {
          HStack(spacing: 6) {
            TaskIDBadge(id: item.id, tint: item.column.color)
            Chip(text: item.column.title, tint: item.column == .paused ? nil : item.column.color)
          }
          Text(item.title)
            .font(.system(size: 14, weight: .semibold))
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
          if !item.gist.isEmpty {
            Text(item.gist)
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }

        InfoSection(title: "安排") {
          VStack(alignment: .leading, spacing: 4) {
            if !item.owner.isEmpty { InfoKV(key: "负责", value: item.owner) }
            if !item.status.isEmpty { InfoKV(key: "状态", value: item.status) }
            if !item.workplace.isEmpty { InfoKV(key: "副本", value: item.workplace, mono: true, middle: true) }
            if !item.deps.isEmpty { DepsLine(deps: item.deps, board: board) }
          }
        }

        InfoSection(title: "最近动态") {
          if evs.isEmpty {
            Text("还没有派活 / 合并记录")
              .font(.system(size: 11.5))
              .foregroundStyle(.tertiary)
          } else {
            VStack(alignment: .leading, spacing: 8) {
              ForEach(evs.suffix(3).reversed()) { e in InfoEventLine(event: e) }
            }
          }
        }

        if fromBoard != nil, board != nil {
          Button { opened = item } label: {
            Label("看 TODO 条目", systemImage: "doc.text")
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
      }
      .sheet(item: $opened) { it in
        if let b = board { TodoDetail(item: it, board: b) }
      }
    } else {
      InfoEmpty(symbol: "checklist", text: "没有找到「\(taskID)」的记录")
    }
  }
}

// MARK: - 群聊 / 会话右栏里的成员卡外框（T28）

/// 群聊、会话页的右侧信息栏换成成员信息卡时用：顶上一条「‹ 返回 · 成员信息」，下面是可滚动的 MemberInfoCard。
/// 点「返回」（或再点一次同一个头像 / 名字）回到原来的右栏内容，由外层决定怎么回去。
struct MemberCardPane: View {
  var memberID: String
  var onBack: () -> Void
  @State private var hoverBack = false

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Button(action: onBack) {
          HStack(spacing: 3) {
            Image(systemName: "chevron.left")
              .font(.system(size: 10.5, weight: .semibold))
            Text("返回")
              .font(.system(size: 12, weight: .medium))
          }
          .foregroundStyle(hoverBack ? Color.primary : Color.secondary)
          .padding(.horizontal, 7)
          .padding(.vertical, 4)
          .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hoverBack ? DS.hoverFill : Color.clear))
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoverBack = $0 }
        .keyboardShortcut(.cancelAction)
        .help("回到原来的信息栏（Esc）")

        Spacer(minLength: 4)
        Text("成员信息")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(.secondary)
      }
      .padding(.leading, 6)
      .padding(.trailing, 14)
      .frame(height: 38)
      Rectangle().fill(DS.divider).frame(height: 1)

      ScrollView {
        MemberInfoCard(memberID: memberID)
          .padding(14)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .id(memberID)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .wallpaperGlass(.bar, solid: DS.listBg)
  }
}

/// 头像、名字这类「点了看成员卡」的小按钮：悬停出小手和一层淡底，选中（卡片正开着）时淡底常亮
struct MemberTapStyle: ButtonStyle {
  var active = false
  var cornerRadius: CGFloat = 6

  func makeBody(configuration: Configuration) -> some View {
    MemberTapBody(configuration: configuration, active: active, cornerRadius: cornerRadius)
  }

  private struct MemberTapBody: View {
    let configuration: ButtonStyleConfiguration
    var active: Bool
    var cornerRadius: CGFloat
    @State private var hover = false

    var body: some View {
      configuration.label
        .background(
          RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(active ? DS.selectedFill : (hover ? DS.hoverFill : Color.clear))
            .padding(-3)
        )
        .opacity(configuration.isPressed ? 0.7 : 1)
        .contentShape(Rectangle())
        .onHover { on in
          hover = on
          if on { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
    }
  }
}

// MARK: - 信息卡小零件

/// 小标题 + 内容
struct InfoSection<Content: View>: View {
  var title: String
  @ViewBuilder var content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      Text(title)
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.secondary)
      content
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

/// 「键  值」一行
struct InfoKV: View {
  var key: String
  var value: String
  var mono = false
  var middle = false

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Text(key)
        .font(.system(size: 10.5))
        .foregroundStyle(.tertiary)
        .frame(width: 44, alignment: .leading)
      Text(value)
        .font(mono ? .system(size: 10.5, design: .monospaced) : .system(size: 11.5))
        .foregroundStyle(.primary)
        .lineLimit(middle ? 1 : 2)
        .truncationMode(middle ? .middle : .tail)
        .textSelection(.enabled)
        .help(value)
      Spacer(minLength: 0)
    }
  }
}

/// 任务编号小方块（等宽字 + 淡底）
struct TaskIDBadge: View {
  var id: String
  var tint: Color

  var body: some View {
    Text(id)
      .font(.system(size: 10.5, weight: .bold, design: .monospaced))
      .foregroundStyle(tint)
      .padding(.horizontal, 5.5)
      .padding(.vertical, 1.5)
      .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(tint.opacity(0.12)))
  }
}

/// 「依赖 T26 ✓ · T29」：已完成的前置打勾变绿
struct DepsLine: View {
  var deps: [String]
  var board: TodoBoard?

  var body: some View {
    HStack(spacing: 4) {
      Image(systemName: "arrow.turn.down.right")
        .font(.system(size: 9.5, weight: .semibold))
        .foregroundStyle(.tertiary)
      Text("依赖")
        .font(.system(size: 10.5))
        .foregroundStyle(.tertiary)
      ForEach(deps.prefix(4), id: \.self) { d in
        let done = board?.items.last { $0.id == d }?.column == .done
        Text(done ? "\(d) ✓" : d)
          .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
          .foregroundStyle(done ? Color.green : Color.secondary)
      }
    }
  }
}

/// 一条协作事件：彩点 + 类型 + 时间 + 一行说明
struct InfoEventLine: View {
  var event: HaiyinEvent

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 5) {
        Circle().fill(event.kindColor).frame(width: 6, height: 6)
        Text(event.kindLabel)
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(event.kindColor)
        if let t = event.task, !t.isEmpty {
          Text(t)
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
        if let d = event.date {
          Text(InfoTime.text(d))
            .font(.system(size: 10).monospacedDigit())
            .foregroundStyle(.tertiary)
        }
      }
      if let text = event.text, !text.isEmpty {
        Text(text)
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
          .lineLimit(2)
          .padding(.leading, 11)
          .help(text)
      }
    }
  }
}

struct InfoEmpty: View {
  var symbol: String
  var text: String

  var body: some View {
    VStack(spacing: 8) {
      Image(systemName: symbol)
        .font(.system(size: 22))
        .foregroundStyle(.tertiary)
      Text(text)
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 30)
  }
}

/// 信息卡里的时间：今天只写时分，昨天写「昨天 时分」，更早写「月/日 时分」
enum InfoTime {
  static func text(_ d: Date) -> String {
    let cal = Calendar.current
    let time = d.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    if cal.isDateInToday(d) { return time }
    if cal.isDateInYesterday(d) { return "昨天 " + time }
    return d.formatted(.dateTime.month(.defaultDigits).day()) + " " + time
  }
}

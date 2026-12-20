import SwiftUI

struct TasksView: View {
  @Environment(Haiyin.self) private var desk

  var body: some View {
    HSplitView {
      VStack(spacing: 0) {
        HStack {
          Text(desk.tasks.isEmpty ? "暂无任务" : "\(desk.tasks.count) 个任务")
            .font(.caption)
            .foregroundStyle(.secondary)
          Spacer()
          if desk.runningCount > 0 {
            HStack(spacing: 4) {
              ProgressView().controlSize(.mini).scaleEffect(0.75)
              Text("\(desk.runningCount) 运行中").font(.caption).foregroundStyle(Color.accentColor)
            }
          }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        Rectangle().fill(DS.divider).frame(height: 1)

        if desk.tasks.isEmpty {
          VStack(spacing: 6) {
            Text("还没有任务").font(.callout).foregroundStyle(.secondary)
            Text("拖文件到工作台开始").font(.caption).foregroundStyle(.tertiary)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          ScrollView {
            LazyVStack(spacing: 3) {
              ForEach(desk.tasks) { t in
                TaskListItem(task: t, selected: desk.selectedTask == t.id) {
                  desk.selectedTask = t.id
                }
                .contextMenu {
                  if t.status.isActive {
                    Button("取消") { desk.cancel(t.id) }
                  } else {
                    Button("重跑") { desk.rerun(t.id) }
                    Button("删除") { desk.remove(t.id) }
                  }
                }
              }
            }
            .padding(10)
          }
        }
      }
      .wallpaperListBackground()
      .frame(minWidth: 260, idealWidth: 310, maxWidth: 420)

      Group {
        if let t = desk.tasks.first(where: { $0.id == desk.selectedTask }) {
          TaskDetail(task: t).id(t.id)
        } else {
          ContentUnavailableView("没有选中任务", systemImage: "list.bullet.rectangle",
                                 description: Text("在工作台拖入文件或点一个动作开始"))
        }
      }
      .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
      .wallpaperReadingBackground()
    }
  }
}

private struct TaskListItem: View {
  @Environment(Haiyin.self) private var desk
  var task: TaskRecord
  var selected: Bool
  var onSelect: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: onSelect) {
      HStack(spacing: 10) {
        StatusIcon(status: task.status)
        VStack(alignment: .leading, spacing: 2.5) {
          Text(task.title)
            .font(.system(size: 13, weight: selected ? .semibold : .medium))
            .lineLimit(1)
            .truncationMode(.middle)
          if task.status == .running {
            LiveLine(log: desk.log(for: task.id))
          } else {
            Text(task.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
          }
        }
        Spacer(minLength: 4)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(selected ? DS.selectedFill : (hover ? DS.hoverFill : Color.clear))
      )
      .overlay(alignment: .leading) {
        if selected {
          RoundedRectangle(cornerRadius: 2)
            .fill(Color.accentColor)
            .frame(width: 2.5, height: 18)
            .padding(.leading, 1.5)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
  }
}

/// 运行中任务的最新一行输出
struct LiveLine: View {
  var log: LiveLog
  var body: some View {
    Text(log.lastLine.isEmpty ? "运行中…" : log.lastLine)
      .font(.system(size: 10.5, design: .monospaced))
      .foregroundStyle(.secondary)
      .lineLimit(1)
      .truncationMode(.tail)
  }
}

struct TaskDetail: View {
  @Environment(Haiyin.self) private var desk
  var task: TaskRecord

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .center, spacing: 12) {
        IconTile(symbol: task.icon, color: .named(task.color), size: 34)
        VStack(alignment: .leading, spacing: 3) {
          Text(task.title).font(.system(size: 15, weight: .semibold)).lineLimit(2)
          HStack(spacing: 6) {
            Image(systemName: task.status.icon).foregroundStyle(task.status.tint)
            TimelineView(.periodic(from: .now, by: 1)) { _ in
              Text(task.subtitle).foregroundStyle(.secondary)
            }
          }
          .font(.caption)
        }
        Spacer(minLength: 12)
        HStack(spacing: 6) {
          if task.status.isActive {
            Button(role: .destructive) { desk.cancel(task.id) } label: { Label("取消", systemImage: "stop.fill") }
          } else {
            Button { desk.rerun(task.id) } label: { Label("重跑", systemImage: "arrow.clockwise") }
          }
          if let f = task.files.first {
            Button { Terminal.reveal(f) } label: { Image(systemName: "folder") }
              .help("在访达里显示 \(Paths.pretty(f))")
          }
          Button { Terminal.run("", in: task.cwd) } label: { Image(systemName: "terminal") }
            .help("在 iTerm 里打开工作目录")
          if !task.terminal {
            Button { Terminal.open(desk.logURL(task.id).path) } label: { Image(systemName: "doc.text") }
              .disabled(!FileManager.default.fileExists(atPath: desk.logURL(task.id).path))
              .help("打开完整日志文件")
          }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 14)

      Rectangle().fill(DS.divider).frame(height: 1)

      LogView(log: desk.log(for: task.id))
        .padding(16)
    }
  }
}

struct LogView: View {
  var log: LiveLog

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 1) {
          ForEach(Array(log.lines.enumerated()), id: \.offset) { _, line in
            Text(line.isEmpty ? " " : line)
          }
          if !log.current.isEmpty { Text(log.current) }
          Color.clear.frame(height: 1).id("end")
        }
        .font(.system(size: 11.5, design: .monospaced))
        .textSelection(.enabled)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DS.codeBg))
      .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DS.border, lineWidth: 1))
      .onChange(of: log.lines.count) { proxy.scrollTo("end", anchor: .bottom) }
      .onChange(of: log.current) { proxy.scrollTo("end", anchor: .bottom) }
      .onAppear { proxy.scrollTo("end", anchor: .bottom) }
    }
  }
}

import Foundation
import HaiyinCore
import SwiftUI

struct MQEventStream: Equatable, Sendable {
  let recentEvents: [MQEvent]

  static func recent(_ events: [MQEvent], limit: Int = 100) -> [MQEvent] {
    Array(events.suffix(max(1, limit)).reversed())
  }

  /// 各 Topic 的序号独立，先各取末尾，再按时间合并。时间相同保留各自的倒序。
  static func loadAll(store: MQStore = .shared, limit: Int = 100) -> Self {
    let topics = topicNames(in: store)
    let events = topics.flatMap { recent(store.readEvents(topic: $0), limit: limit) }
    guard topics.count > 1 else { return Self(recentEvents: events) }
    let ordered = events.map { (event: $0, date: HaiyinTime.parse($0.ts) ?? .distantPast) }
      .sorted { $0.date > $1.date }
    return Self(recentEvents: ordered.prefix(max(1, limit)).map(\.event))
  }

  static func topicNames(in store: MQStore) -> [String] {
    let fm = FileManager.default
    let topicsRoot = store.baseDir + "/topics"
    var topicNames: [String] = []

    if let entries = try? fm.contentsOfDirectory(atPath: topicsRoot) {
      for entry in entries where !entry.hasPrefix(".") {
        var isDir: ObjCBool = false
        let full = topicsRoot + "/" + entry
        if fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue {
          topicNames.append(entry)
        }
      }
    }

    topicNames.sort { a, b in
      if a == MQStore.defaultTopic { return true }
      if b == MQStore.defaultTopic { return false }
      return a.localizedStandardCompare(b) == .orderedAscending
    }

    if topicNames.isEmpty {
      topicNames = [MQStore.defaultTopic]
    }
    return topicNames
  }

  /// 统计各 `kind` 在当前最近事件中的条数
  func count(for filter: MQEventFilterKind) -> Int {
    guard let kind = filter.mqKind else { return recentEvents.count }
    return recentEvents.reduce(0) { $0 + ($1.kind == kind ? 1 : 0) }
  }

  /// 按 `kind` 与关键词过滤最近事件（保持倒序）
  func filteredEvents(kind: MQEventFilterKind, query: String) -> [MQEvent] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return recentEvents.filter { ev in
      if let wantKind = kind.mqKind, ev.kind != wantKind {
        return false
      }
      if trimmed.isEmpty {
        return true
      }
      return Self.matchesQuery(ev, lowercasedQuery: trimmed)
    }
  }

  private static func matchesQuery(_ ev: MQEvent, lowercasedQuery q: String) -> Bool {
    if "#\(ev.seq)".contains(q) || String(ev.seq).contains(q) { return true }
    if ev.id.lowercased().contains(q) { return true }
    if ev.kind.rawValue.lowercased().contains(q) { return true }
    if ev.from.lowercased().contains(q) { return true }
    if ev.to.contains(where: { $0.lowercased().contains(q) }) { return true }
    if ev.summary.lowercased().contains(q) { return true }
    if let p = ev.project, p.lowercased().contains(q) { return true }
    if let r = ev.room, r.lowercased().contains(q) { return true }
    if let d = ev.dedupeKey, d.lowercased().contains(q) { return true }
    if let f = ev.file, f.lowercased().contains(q) { return true }
    if let payload = ev.payload {
      for (k, v) in payload {
        if k.lowercased().contains(q) || v.lowercased().contains(q) {
          return true
        }
      }
    }
    return false
  }
}

struct MQFilterBar: View {
  @Binding var selection: MQEventFilterKind
  var counts: MQMonitorSnapshot?
  static let compactKinds: [MQEventFilterKind] = [.all, .mention, .state, .ask]

  var body: some View {
    HStack(spacing: 6) {
      ForEach(counts == nil ? Self.compactKinds : MQEventFilterKind.allCases) { item in
        let active = selection == item
        let tint = mqFilterTint(item)
        let cnt = counts?.count(for: item) ?? 0

        Button {
          selection = item
        } label: {
          HStack(spacing: 4) {
            Text(counts == nil ? String(item.title.prefix { $0 != " " }) : item.title)
              .font(.system(size: 11.5, weight: active ? .semibold : .regular))
            if cnt > 0 {
              Text("\(cnt)")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(active ? tint : .secondary)
            }
          }
          .foregroundStyle(active ? tint : .secondary)
          .padding(.horizontal, 9)
          .padding(.vertical, 4.5)
          .background(
            Capsule().fill(active ? tint.opacity(0.14) : DS.surface)
          )
          .overlay(
            Capsule().strokeBorder(active ? tint.opacity(0.45) : DS.border, lineWidth: active ? 1 : 0.75)
          )
        }
        .buttonStyle(.plain)
      }
    }
  }

}

struct MQEventDetails: View {
  let ev: MQEvent
  var compact = false

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      // 完整摘要
      VStack(alignment: .leading, spacing: 4) {
        Text("摘要")
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(.secondary)
        Text(ev.summary)
          .font(.system(size: 12.5))
          .foregroundStyle(.primary)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
      }

      // 元数据字段
      let metaPairs: [(String, String)] = {
        var rows: [(String, String)] = [
          ("事件 ID", ev.id),
          ("时间", ev.ts),
          ("发送 → 接收", "\(ev.from) → \(ev.to.joined(separator: ", "))"),
          ("优先级", ev.priority.rawValue),
        ]
        if compact {
          rows.append(("序号", "#\(ev.seq)"))
          rows.append(("类型", ev.kind.rawValue))
        }
        if let project = ev.project, !project.isEmpty {
          rows.append(("project", "\(ProjectLabel.text(project)) (\(project))"))
        }
        if let room = ev.room, !room.isEmpty {
          rows.append(("room", room))
        }
        if let dedupe = ev.dedupeKey, !dedupe.isEmpty {
          rows.append(("dedupeKey", dedupe))
        }
        return rows
      }()

      VStack(alignment: .leading, spacing: 5) {
        ForEach(Array(metaPairs.enumerated()), id: \.offset) { _, pair in
          HStack(alignment: .top, spacing: 10) {
            Text(pair.0)
              .font(.system(size: 11, weight: .medium, design: .monospaced))
              .foregroundStyle(.secondary)
              .frame(width: compact ? 72 : 96, alignment: .leading)
            Text(pair.1)
              .font(.system(size: 11.5, design: .monospaced))
              .foregroundStyle(.primary)
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }

      // 附件文件（如群聊长文 .md）
      if let file = ev.file, !file.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        if compact {
          Text(file)
            .font(.system(size: 11, design: .monospaced))
            .textSelection(.enabled)
          Button("打开原文") { Terminal.open(file) }
            .controlSize(.small)
        } else {
          fullAttachment(file)
        }
      }

      // payload 键值对
      if let payload = ev.payload, !payload.isEmpty {
        VStack(alignment: .leading, spacing: 5) {
          Text("payload")
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(.secondary)
          VStack(alignment: .leading, spacing: 4) {
            ForEach(payload.keys.sorted(), id: \.self) { key in
              HStack(alignment: .top, spacing: 10) {
                Text(key)
                  .font(.system(size: 11, weight: .medium, design: .monospaced))
                  .foregroundStyle(.secondary)
                  .frame(width: compact ? 72 : 116, alignment: .leading)
                Text(payload[key] ?? "")
                  .font(.system(size: 11.5, design: .monospaced))
                  .foregroundStyle(.primary)
                  .textSelection(.enabled)
                  .frame(maxWidth: .infinity, alignment: .leading)
              }
            }
          }
          .padding(9)
          .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.codeBg))
          .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DS.border, lineWidth: 0.75))
        }
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(DS.subtleFill)
  }

  private func fullAttachment(_ file: String) -> some View {
    HStack(spacing: 8) {
      Image(systemName: "doc.text")
        .font(.system(size: 12))
        .foregroundStyle(DS.quotaTime)
      Text(Paths.pretty(file))
        .font(.system(size: 11.5, design: .monospaced))
        .foregroundStyle(.primary)
        .lineLimit(1)
        .truncationMode(.middle)
        .textSelection(.enabled)
      Spacer(minLength: 8)
      Button {
        Terminal.open(file)
      } label: {
        Label("打开文件", systemImage: "arrow.up.forward.app")
          .font(.system(size: 11, weight: .medium))
      }
      .buttonStyle(.bordered)
      .controlSize(.mini)

      Button {
        Terminal.reveal(file)
      } label: {
        Label("在 Finder 显示", systemImage: "folder")
          .font(.system(size: 11, weight: .medium))
      }
      .buttonStyle(.bordered)
      .controlSize(.mini)
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.surface))
    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DS.border, lineWidth: 0.75))
  }
}

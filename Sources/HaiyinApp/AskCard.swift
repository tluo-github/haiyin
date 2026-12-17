import AppKit
import HaiyinCore
import SwiftUI

struct PendingAsksView: View {
  @State private var previewPaths: [String]?
  @State private var previewIndex = 0
  @State private var previewZoom: CGFloat?

  var body: some View {
    let pending = ChatThreadsModel.shared.pendingAsks
    Group {
      if pending.isEmpty {
        ContentUnavailableView("都已处理", systemImage: "checkmark.circle")
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 16) {
            Text("等你拍板").font(.title2.bold())
            ForEach(pending) { ask in
              AskCard(ask: ask).padding(5).chatMessageCard()
            }
          }
          .frame(maxWidth: 800)
          .padding(24)
          .frame(maxWidth: .infinity)
        }
      }
    }
    .sheet(isPresented: Binding(get: { previewPaths != nil }, set: { if !$0 { previewPaths = nil } })) {
      if let paths = previewPaths, !paths.isEmpty {
        ImageViewerSheet(paths: paths, index: previewIndex, externalZoomOverride: previewZoom) {
          previewPaths = nil
        }
      }
    }
    .task { await previewHookLoop() }
  }

  /// 隔离截图自测专用：仅在设置了 HAIYIN_PREVIEW_CMD_FILE 时监听命令，平时零开销。
  private func previewHookLoop() async {
    guard let file = ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"], !file.isEmpty else { return }
    var last = ""
    while !Task.isCancelled {
      try? await Task.sleep(for: .milliseconds(250))
      guard let raw = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
      let cmd = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cmd.isEmpty, cmd != last else { continue }
      last = cmd
      var wantedPaths: [String]?
      var wantedIndex = 0
      var wantedZoom: CGFloat?
      var closeRequested = false
      for opt in cmd.split(separator: ":").map(String.init) {
        if opt == "ask-viewer=off" {
          closeRequested = true
        } else if opt == "ask-viewer=auto" {
          let imgs = ChatThreadsModel.shared.asks.first(where: { !$0.images.isEmpty })?.images
          wantedPaths = imgs
        } else if opt.hasPrefix("ask-viewer=") {
          let rawPaths = String(opt.dropFirst(11))
            .split(separator: ",")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
          if !rawPaths.isEmpty { wantedPaths = rawPaths }
        } else if opt.hasPrefix("ask-idx="), let idx = Int(opt.dropFirst(8)) {
          wantedIndex = idx
        } else if opt.hasPrefix("ask-zoom="), let z = Double(opt.dropFirst(9)) {
          wantedZoom = CGFloat(z)
        }
      }
      if closeRequested {
        previewPaths = nil
        previewZoom = nil
      } else if let paths = wantedPaths, !paths.isEmpty {
        previewIndex = min(max(0, wantedIndex), paths.count - 1)
        previewZoom = wantedZoom
        if previewPaths != paths {
          previewPaths = paths
        }
      }
    }
  }
}

struct AskCard: View {
  let ask: HaiyinAsk
  @State private var selected: Set<Int> = []
  @State private var custom = ""
  @State private var saving = false
  @State private var failure: String?

  private var answer: String {
    var parts = selected.sorted().map { ask.options[$0] }
    let extra = custom.trimmingCharacters(in: .whitespacesAndNewlines)
    if !extra.isEmpty { parts.append(extra) }
    return parts.joined(separator: "、")
  }

  private var askerProject: String? {
    let reg = ChatThreadsModel.shared.registered.first { $0.name == ask.asker || $0.id == ask.asker }
    if let p = reg?.project?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
      return p
    }
    return ask.project
  }

  var body: some View {
    let askerProj = askerProject
    let showSeparateProject = !ask.project.isEmpty && askerProj != ask.project
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        if showSeparateProject {
          Text(ProjectLabel.text(ask.project)).fontWeight(.semibold).foregroundStyle(Color.accentColor)
        }
        if let task = ask.task { Text(task) }
        Text(MemberLabel.text(ask.asker, project: askerProj))
          .fontWeight(showSeparateProject ? .regular : .semibold)
          .foregroundStyle(showSeparateProject ? Color.secondary : Color.accentColor)
        Spacer()
        Text(ask.id).monospacedDigit().textSelection(.enabled)
      }
      .font(.caption).foregroundStyle(.secondary)
      Text(ask.question).font(.system(size: 15, weight: .medium))
        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
      if !ask.images.isEmpty {
        ScrollView(.horizontal) {
          HStack(spacing: 10) {
            ForEach(ask.images.indices, id: \.self) { index in
              AskThumbnail(paths: ask.images, index: index)
            }
          }
        }
      }
      if ask.status == .open {
        controls.disabled(saving)
        if let failure { Text(failure).foregroundStyle(.red) }
      } else {
        let result = ask.answer.map { "已定：" + $0 } ?? "已关闭"
        let time = ask.resolvedAt.flatMap { HaiyinTime.parse($0) }?.formatted(date: .abbreviated, time: .shortened) ?? ""
        Label("\(result)（\(time)）", systemImage: "checkmark.circle.fill")
          .foregroundStyle(.secondary).textSelection(.enabled)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var controls: some View {
    VStack(alignment: .leading, spacing: 10) {
      if !ask.options.isEmpty {
        if ask.multi { Text("可多选").font(.caption).foregroundStyle(.secondary) }
        FlowLayout(spacing: 8) {
          ForEach(ask.options.indices, id: \.self) { i in
            let active = selected.contains(i)
            Button {
              if active { selected.remove(i) }
              else if ask.multi { selected.insert(i) }
              else { selected = [i] }
            } label: {
              HStack(spacing: 6) {
                Image(systemName: ask.multi ? (active ? "checkmark.square.fill" : "square")
                                             : (active ? "largecircle.fill.circle" : "circle"))
                  .foregroundStyle(Color.accentColor)
                Text(ask.options[i]).frame(maxWidth: 300, alignment: .leading).fixedSize(horizontal: false, vertical: true)
              }
              .padding(.horizontal, 11).padding(.vertical, 8)
              .background(active ? Color.accentColor.opacity(0.14) : DS.subtleFill, in: RoundedRectangle(cornerRadius: 8))
              .contentShape(Rectangle())
            }.buttonStyle(.plain)
          }
        }
      }
      HStack(spacing: 10) {
        TextField(ask.options.isEmpty ? "填写答案" : "也可以自己写，或补充一句", text: $custom, axis: .vertical)
          .lineLimit(1...5).textFieldStyle(.plain).padding(9)
          .overlay(RoundedRectangle(cornerRadius: 8).stroke(DS.border))
        Button("提交", action: submit).buttonStyle(.borderedProminent).controlSize(.large)
          .disabled(answer.isEmpty)
      }
    }
  }

  private func submit() {
    let id = ask.id, text = answer
    saving = true
    Task {
      do {
        let result = try await Task.detached { try AskStore.resolve(id, text: text) }.value
        let model = ChatThreadsModel.shared
        if let index = model.asks.firstIndex(where: { $0.id == id }) { model.asks[index] = result }
      } catch {
        failure = error.localizedDescription
      }
      await ChatThreadsModel.shared.refresh(force: true)
      saving = false
    }
  }
}

private struct AskThumbnail: View {
  let paths: [String]
  let index: Int
  @State private var preview = false

  private var path: String { paths[index] }

  var body: some View {
    let resolved = HistoryPaths.resolve(path)
    if let image = NSImage(contentsOfFile: resolved) {
      Button { preview = true } label: {
        Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 240, maxHeight: 130)
          .clipShape(RoundedRectangle(cornerRadius: 7))
          .overlay(RoundedRectangle(cornerRadius: 7).stroke(DS.border))
      }
      .buttonStyle(.plain)
      .help("查看大图")
      .sheet(isPresented: $preview) {
        ImageViewerSheet(paths: paths, index: index) {
          preview = false
        }
      }
    } else {
      Label("配图无法打开", systemImage: "photo").foregroundStyle(.secondary).help(path)
    }
  }
}

import AppKit
import HaiyinCore
import SwiftUI

/// 只读扫描仓库中的项目文档（根目录与 `docs/` 一层的 `.md`）和任务规格（`docs/tasks/*.md`）。
enum ProjectDocs {
  struct Listing: Equatable, Sendable {
    var docs: [String] = []
    var taskSpecs: [String] = []

    var isEmpty: Bool { docs.isEmpty && taskSpecs.isEmpty }
    var totalCount: Int { docs.count + taskSpecs.count }
    var all: [String] { docs + taskSpecs }
  }

  private static let pinnedOrder: [String] = [
    "README.md",
    "AGENTS.md",
    "CLAUDE.md",
    "TODO.md",
  ]

  /// 解析目录所属的主仓库根目录；不是 git 仓库时原样返回。
  static func resolveRepoRoot(for path: String) -> String {
    guard !path.isEmpty else { return "" }
    return WorktreeManager.resolveMainRepo(for: path)?.mainRoot ?? path
  }

  /// 将绝对路径转为相对仓库根目录的展示路径；不在仓库下时退回 `Paths.pretty`。
  static func relativePath(_ path: String, to repoRoot: String) -> String {
    let base = normalizedRoot(repoRoot)
    if !base.isEmpty {
      let prefix = base == "/" ? "/" : base + "/"
      if path.hasPrefix(prefix) {
        return String(path.dropFirst(prefix.count))
      }
    }
    return Paths.pretty(path)
  }

  /// 扫描仓库主目录，返回排序后的项目文档与任务规格（均为绝对路径）。目录不存在时返回空列表。
  static func scan(repoRoot: String) -> Listing {
    let root = normalizedRoot(repoRoot)
    guard !root.isEmpty else { return Listing() }

    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else {
      return Listing()
    }

    var docEntries: [(rel: String, path: String)] = []
    for name in listMarkdownFiles(in: root, fm: fm) {
      docEntries.append((rel: name, path: join(root, name)))
    }

    let docsDir = join(root, "docs")
    for name in listMarkdownFiles(in: docsDir, fm: fm) {
      docEntries.append((rel: "docs/" + name, path: join(docsDir, name)))
    }

    docEntries.sort { lhs, rhs in
      let lp = pinnedRank(lhs.rel)
      let rp = pinnedRank(rhs.rel)
      if lp != rp { return lp < rp }
      return compareNames(lhs.rel, rhs.rel)
    }

    let tasksDir = join(docsDir, "tasks")
    let taskSpecs = listMarkdownFiles(in: tasksDir, fm: fm)
      .map { join(tasksDir, $0) }
      .sorted(by: taskSpecOrder)

    return Listing(docs: docEntries.map(\.path), taskSpecs: taskSpecs)
  }

  /// 任务规格排序：编号倒序（`T125` > `T99` > `Q3`，先比数字再比前缀）；非 `T`/`Q`+数字排在最后按名字正序。
  static func taskSpecOrder(_ lhs: String, _ rhs: String) -> Bool {
    let leftName = URL(fileURLWithPath: lhs).lastPathComponent
    let rightName = URL(fileURLWithPath: rhs).lastPathComponent
    let leftKey = parseTaskSpecKey(leftName)
    let rightKey = parseTaskSpecKey(rightName)

    switch (leftKey, rightKey) {
    case let (a?, b?):
      if a.number != b.number { return a.number > b.number }
      if a.prefix != b.prefix { return a.prefix > b.prefix }
      return compareNames(leftName, rightName)
    case (_?, nil):
      return true
    case (nil, _?):
      return false
    case (nil, nil):
      return compareNames(leftName, rightName)
    }
  }

  // MARK: - 内部辅助

  private struct TaskSpecKey {
    var prefix: Character
    var number: Int
  }

  private static func parseTaskSpecKey(_ filename: String) -> TaskSpecKey? {
    let stem = (filename as NSString).deletingPathExtension
    guard let first = stem.first, first == "T" || first == "Q" else { return nil }
    let rest = stem.dropFirst()
    let digits = rest.prefix { $0.isASCII && $0.isNumber }
    guard !digits.isEmpty, let num = Int(digits) else { return nil }
    return TaskSpecKey(prefix: first, number: num)
  }

  private static func pinnedRank(_ rel: String) -> Int {
    pinnedOrder.firstIndex(of: rel) ?? pinnedOrder.count
  }

  private static func compareNames(_ a: String, _ b: String) -> Bool {
    let ord = a.localizedStandardCompare(b)
    if ord != .orderedSame { return ord == .orderedAscending }
    return a < b
  }

  private static func normalizedRoot(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    var path = trimmed
    while path.count > 1 && path.hasSuffix("/") {
      path.removeLast()
    }
    return path
  }

  private static func join(_ dir: String, _ name: String) -> String {
    dir == "/" ? "/" + name : dir + "/" + name
  }

  /// 仅列出一层可见 `.md` 文件（不递归、跳过隐藏文件与子目录）。
  private static func listMarkdownFiles(in dir: String, fm: FileManager) -> [String] {
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { return [] }
    guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return [] }

    var result: [String] = []
    for name in names {
      if name.hasPrefix(".") { continue }
      guard name.lowercased().hasSuffix(".md") else { continue }
      let full = join(dir, name)
      var subIsDir: ObjCBool = false
      guard fm.fileExists(atPath: full, isDirectory: &subIsDir), !subIsDir.boolValue else { continue }
      result.append(name)
    }
    return result
  }
}

// MARK: - 共享列表组件（会话右栏「文件」页签与工作区「项目文档…」sheet 共用）

/// 单行项目文档（复用 `InspectorDocRow` 视觉规范，只读路径，显示相对仓库根路径）。
struct ProjectDocRow: View {
  var path: String
  var repoRoot: String
  var selected: Bool
  var onPreview: () -> Void
  var onReveal: () -> Void
  @State private var hover = false

  private var filename: String {
    URL(fileURLWithPath: path).lastPathComponent
  }

  private var displayRelPath: String {
    ProjectDocs.relativePath(path, to: repoRoot)
  }

  var body: some View {
    HStack(alignment: .center, spacing: 7) {
      Button(action: onPreview) {
        HStack(alignment: .center, spacing: 7) {
          Image(systemName: "doc.richtext")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(selected ? Color.accentColor : .secondary)
            .frame(width: 15)

          VStack(alignment: .leading, spacing: 1.5) {
            Text(filename)
              .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
              .foregroundStyle(.primary)
              .lineLimit(1)
              .truncationMode(.middle)
            Text(displayRelPath)
              .font(.system(size: 10))
              .foregroundStyle(.tertiary)
              .lineLimit(1)
              .truncationMode(.head)
          }
          Spacer(minLength: 2)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if hover || selected {
        Button(action: onReveal) {
          Image(systemName: "folder")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 20, height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("在访达中显示：\(Paths.pretty(path))")
      }
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 6)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(selected ? DS.selectedFill : (hover ? DS.hoverFill : DS.surface))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .strokeBorder(selected ? Color.accentColor.opacity(0.45) : DS.border, lineWidth: 0.75)
    )
    .onHover { hover = $0 }
    .help("点击预览：\(Paths.pretty(path))")
    .contextMenu {
      Button("预览文档") { onPreview() }
      Button(MarkRead.installed ? "在指月中打开" : "用默认应用打开") { MarkRead.open(path) }
      Button("在访达中显示") { onReveal() }
      Button("拷贝路径") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
      }
    }
  }
}

/// 「项目文档」与折叠的「任务规格 N 份」分组列表。
struct ProjectDocsGroupsView: View {
  var listing: ProjectDocs.Listing
  var repoRoot: String
  var activePath: String?
  @Binding var taskSpecsExpanded: Bool
  var onSelect: (String) -> Void
  var onReveal: (String) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if !listing.docs.isEmpty {
        VStack(alignment: .leading, spacing: 5) {
          InspectorSectionHeader(title: "项目文档", count: listing.docs.count)
          LazyVStack(spacing: 4) {
            ForEach(listing.docs, id: \.self) { path in
              ProjectDocRow(
                path: path,
                repoRoot: repoRoot,
                selected: activePath == path,
                onPreview: { onSelect(path) },
                onReveal: { onReveal(path) }
              )
            }
          }
        }
      }

      if !listing.taskSpecs.isEmpty {
        VStack(alignment: .leading, spacing: 5) {
          Button {
            withAnimation(.easeInOut(duration: 0.16)) {
              taskSpecsExpanded.toggle()
            }
          } label: {
            HStack(spacing: 5) {
              Image(systemName: taskSpecsExpanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 11)
              Text("任务规格 \(listing.taskSpecs.count) 份")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)
              Spacer(minLength: 4)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)

          if taskSpecsExpanded {
            LazyVStack(spacing: 4) {
              ForEach(listing.taskSpecs, id: \.self) { path in
                ProjectDocRow(
                  path: path,
                  repoRoot: repoRoot,
                  selected: activePath == path,
                  onPreview: { onSelect(path) },
                  onReveal: { onReveal(path) }
                )
              }
            }
          }
        }
      }
    }
  }
}

// MARK: - 工作区页「项目文档…」弹窗

struct ProjectDocsSheet: View {
  var repoRoot: String
  var title: String? = nil

  @Environment(\.dismiss) private var dismiss
  @State private var resolvedRoot: String = ""
  @State private var listing = ProjectDocs.Listing()
  @State private var loading = true
  @State private var taskSpecsExpanded = false
  @State private var selectedTarget: PreviewTarget?
  @State private var imageViewer: ImageViewerRequest?
  @State private var modelViewer: ModelViewerRequest?

  private var displayTitle: String {
    if let title, !title.isEmpty { return title }
    let base = resolvedRoot.isEmpty ? repoRoot : resolvedRoot
    return URL(fileURLWithPath: base).lastPathComponent
  }

  private var effectiveRoot: String {
    resolvedRoot.isEmpty ? repoRoot : resolvedRoot
  }

  var body: some View {
    VStack(spacing: 0) {
      headerBar
      Rectangle().fill(DS.divider).frame(height: 1)

      HStack(spacing: 0) {
        sidebar
          .frame(width: 268)
          .frame(maxHeight: .infinity)
          .background(DS.listBg)

        Rectangle().fill(DS.divider).frame(width: 1)

        previewArea
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(DS.readingPane)
      }
    }
    .frame(width: 1000, height: 680)
    .background(DS.canvas)
    .modifier(Themed())
    .sheet(item: $imageViewer) { req in
      ImageViewerSheet(paths: req.paths, index: req.index) {
        imageViewer = nil
      }
    }
    .sheet(item: $modelViewer) { req in
      ModelViewerSheet(paths: req.paths, index: req.index) {
        modelViewer = nil
      }
    }
    .task(id: repoRoot) {
      loading = true
      let input = repoRoot
      let result = await Task.detached(priority: .userInitiated) { () -> (String, ProjectDocs.Listing) in
        let root = ProjectDocs.resolveRepoRoot(for: input)
        return (root, ProjectDocs.scan(repoRoot: root))
      }.value
      guard !Task.isCancelled else { return }
      resolvedRoot = result.0
      listing = result.1
      loading = false
      if let first = result.1.docs.first ?? result.1.taskSpecs.first {
        selectedTarget = .markdown(first)
      } else {
        selectedTarget = nil
      }
    }
  }

  private var headerBar: some View {
    HStack(spacing: 10) {
      Image(systemName: "doc.text.magnifyingglass")
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(.secondary)

      VStack(alignment: .leading, spacing: 1) {
        Text("\(displayTitle) · 项目文档")
          .font(.system(size: 13.5, weight: .semibold))
          .foregroundStyle(.primary)
          .lineLimit(1)
        Text(Paths.pretty(effectiveRoot))
          .font(.system(size: 10.5, design: .monospaced))
          .foregroundStyle(.tertiary)
          .lineLimit(1)
          .truncationMode(.middle)
      }

      Spacer(minLength: 12)

      Button("关闭") {
        dismiss()
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .keyboardShortcut(.cancelAction)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .background(DS.listBg)
  }

  @ViewBuilder
  private var sidebar: some View {
    if loading {
      VStack {
        ProgressView().controlSize(.small)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if listing.isEmpty {
      VStack(spacing: 8) {
        Image(systemName: "doc.text")
          .font(.system(size: 24))
          .foregroundStyle(.tertiary)
        Text("暂无项目文档")
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(.secondary)
        Text("根目录和 docs/ 下未找到 .md 文件")
          .font(.system(size: 11))
          .foregroundStyle(.tertiary)
          .multilineTextAlignment(.center)
      }
      .padding(16)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      ScrollView {
        ProjectDocsGroupsView(
          listing: listing,
          repoRoot: effectiveRoot,
          activePath: selectedTarget?.path,
          taskSpecsExpanded: $taskSpecsExpanded,
          onSelect: { selectedTarget = .markdown($0) },
          onReveal: { Terminal.reveal($0) }
        )
        .padding(12)
      }
    }
  }

  @ViewBuilder
  private var previewArea: some View {
    if loading {
      ProgressView()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if let target = selectedTarget {
      FilePreviewPane(
        target: target,
        allDocs: listing.all,
        baseDirs: [effectiveRoot],
        showCloseButton: false,
        onSelect: { next in
          switch next {
          case .markdown:
            selectedTarget = next
          case .image(let path):
            imageViewer = ImageViewerRequest(paths: [path], index: 0)
          case .model(let path):
            modelViewer = ModelViewerRequest(paths: [path], index: 0)
          }
        },
        onClose: { dismiss() }
      )
    } else {
      ContentUnavailableView("没有可预览的文档", systemImage: "doc.text")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }
}

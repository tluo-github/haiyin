import AppKit
import HaiyinCore
import SwiftUI

/// 非 git 文件夹的最近文件条目
struct RecentWorkspaceFile: Hashable, Identifiable {
  var name: String
  var path: String
  var modifiedAt: Date
  var isDirectory: Bool
  var id: String { path }
}

/// 单个工作区在磁盘上的实时快照（git 信息或最近改动的 3 个文件）
struct WorkspaceSnapshot: Hashable {
  var exists: Bool
  var git: GitInfo?
  var recentFiles: [RecentWorkspaceFile]
  /// git 项目的副本（git worktree，不含主文件夹）
  var worktrees: [WorktreeInfo] = []

  static func load(_ dir: String) -> WorkspaceSnapshot {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
      return WorkspaceSnapshot(exists: false, git: nil, recentFiles: [])
    }
    if let g = GitInfo.load(dir) {
      // 只有工作区本身就是主文件夹时才列副本（工作区指向某个副本时不重复列）
      var linked: [WorktreeInfo] = []
      if let loc = WorktreeManager.resolveMainRepo(for: dir), !loc.isLinkedWorktree {
        linked = ((try? WorktreeManager.listWorktrees(repoPath: loc.mainRoot)) ?? []).filter { !$0.isMain }
      }
      return WorkspaceSnapshot(exists: true, git: g, recentFiles: [], worktrees: linked)
    }

    // 非 git 文件夹：读取顶层最近改动的 3 个可见文件/子文件夹
    let url = URL(fileURLWithPath: dir)
    let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey, .isHiddenKey]
    guard let items = try? fm.contentsOfDirectory(
      at: url,
      includingPropertiesForKeys: keys,
      options: [.skipsHiddenFiles, .skipsPackageDescendants]
    ) else {
      return WorkspaceSnapshot(exists: true, git: nil, recentFiles: [])
    }

    var files: [RecentWorkspaceFile] = []
    for item in items {
      let name = item.lastPathComponent
      if name.hasPrefix(".") || name == ".DS_Store" { continue }
      let vals = try? item.resourceValues(forKeys: Set(keys))
      if vals?.isHidden == true { continue }
      let mod = vals?.contentModificationDate ?? .distantPast
      let subDir = vals?.isDirectory ?? false
      files.append(RecentWorkspaceFile(name: name, path: item.path, modifiedAt: mod, isDirectory: subDir))
    }
    files.sort { $0.modifiedAt > $1.modifiedAt }
    return WorkspaceSnapshot(exists: true, git: nil, recentFiles: Array(files.prefix(3)))
  }
}

/// 工作区页（原「项目」页）：任意本地文件夹都能添加；git 仓库显分支改动，普通文件夹显最近改动的 3 个文件。
struct WorkspacesView: View {
  @Environment(Haiyin.self) private var desk
  @State private var snapshots: [String: WorkspaceSnapshot] = [:]
  @State private var loading = false

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        if desk.projects.isEmpty {
          emptyState
        } else {
          VStack(spacing: 0) {
            ForEach(Array(desk.projects.enumerated()), id: \.element.id) { idx, ws in
              WorkspaceRow(workspace: ws, snapshot: snapshots[ws.path]) {
                Task { await refresh() }
              }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
              if idx < desk.projects.count - 1 {
                Rectangle().fill(DS.divider).frame(height: 1).padding(.leading, 62)
              }
            }
          }
          .surfaceCard(radius: 12)

          HStack(spacing: 6) {
            Image(systemName: "info.circle")
              .font(.caption2)
              .foregroundStyle(.tertiary)
            Text("任意本地文件夹都可以加为工作区；代码仓库自动显示 git 分支、改动和副本（已合进主分支的副本可一键删除，分支保留），普通文件夹显示最近改动的 3 个文件。")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          .padding(.horizontal, 4)
        }
      }
      .padding(24)
      .frame(maxWidth: 980, alignment: .leading)
      .frame(maxWidth: .infinity)
    }
    .background(DS.canvas)
    .task(id: desk.projects) { await refresh() }
  }

  private var emptyState: some View {
    VStack(spacing: 14) {
      IconTile(symbol: "folder.badge.plus", color: .desk, size: 52)
      Text("还没有添加工作区")
        .font(.title3.weight(.semibold))
      Text("把你常用的文件夹加进来——不管是代码仓库、报表台账目录还是文档资料库，都可以一键打开 AI 对话。")
        .font(.callout)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 420)
      Button {
        addFolder()
      } label: {
        Label("添加常用文件夹…", systemImage: "plus")
      }
      .buttonStyle(DSButtonStyle(.primary, size: .regular))
      .padding(.top, 4)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 72)
  }

  private func addFolder() {
    guard let chosen = chooseFiles(directories: true, files: false, multiple: true) else { return }
    let palette = ["blue", "teal", "indigo", "orange", "purple", "green", "pink"]
    for dir in chosen {
      let pretty = HaiyinPaths.pretty(dir)
      let name = URL(fileURLWithPath: dir).lastPathComponent
      let color = palette[ConfigStore.shared.config.workspaces.count % palette.count]
      let item = HaiyinProject(
        name: name,
        path: pretty,
        note: nil,
        icon: FileManager.default.fileExists(atPath: dir + "/.git") ? "chevron.left.forwardslash.chevron.right" : "folder.fill",
        color: color,
        pinned: false
      )
      ConfigStore.shared.addWorkspace(item)
    }
    desk.reload()
  }

  private func refresh() async {
    loading = true
    let list = desk.projects
    let loaded = await Task.detached(priority: .userInitiated) {
      var out: [String: WorkspaceSnapshot] = [:]
      for ws in list {
        out[ws.path] = WorkspaceSnapshot.load(ws.fullPath)
      }
      return out
    }.value
    snapshots = loaded
    loading = false
  }
}

struct WorkspaceRow: View {
  @Environment(Haiyin.self) private var desk
  var workspace: HaiyinProject
  var snapshot: WorkspaceSnapshot?
  /// 删了副本之后通知外面刷新
  var onWorktreesChanged: () -> Void = {}
  @State private var hover = false
  @State private var removing: Set<String> = []
  @State private var showNameEditor = false
  @State private var editingName = ""
  @State private var showProjectDocs = false
  @State private var editingNote = false
  @State private var noteDraft = ""
  @AppStorage("workspacePreviewProjectDocs") private var previewProjectDocs = ""

  private var isHiddenInSidebar: Bool {
    ConfigStore.shared.config.hiddenProjects.contains(workspace.name)
  }

  var body: some View {
    HStack(alignment: .center, spacing: 14) {
      IconTile(symbol: workspace.icon ?? "folder.fill", color: .named(workspace.color ?? "gray"), size: 36)

      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 8) {
          Text(ConfigStore.shared.config.projectLabel(workspace.name))
            .font(.callout.weight(.semibold))
            .foregroundStyle(.primary)

          if isHiddenInSidebar {
            Text("已隐藏")
              .font(.caption2)
              .foregroundStyle(.secondary)
              .padding(.horizontal, 6.5)
              .padding(.vertical, 2)
              .background(Capsule().fill(DS.subtleFill))
              .help("未在会话页左栏显示，右键可恢复")
          }

          Text(Paths.pretty(workspace.fullPath))
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .truncationMode(.middle)

          if let snap = snapshot {
            if !snap.exists {
              Chip(text: "文件夹不存在", tint: .orange)
            } else if let g = snap.git {
              HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.branch").font(.system(size: 9.5))
                Text(g.branch).font(.system(size: 10.5, weight: .medium, design: .monospaced))
              }
              .foregroundStyle(.secondary)
              .padding(.horizontal, 6.5)
              .padding(.vertical, 2)
              .background(Capsule().fill(DS.subtleFill))

              if g.dirty > 0 {
                Chip(text: "\(g.dirty) 改动", tint: .orange)
              } else {
                Chip(text: "干净", tint: .green)
              }

              if let d = g.lastCommit {
                Text(relativeTime(d) + "提交")
                  .font(.caption2)
                  .foregroundStyle(.tertiary)
              }
            }
          }
        }

        // 描述：点击即编辑；没写时悬停出「添加描述」
        if let n = workspace.note, !n.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          Button { beginEditNote() } label: {
            Text(n)
              .font(.caption)
              .foregroundStyle(.secondary)
              .multilineTextAlignment(.leading)
              .lineLimit(3)
              .fixedSize(horizontal: false, vertical: true)
          }
          .buttonStyle(.plain)
          .help("点击编辑描述")
        } else if hover {
          Button { beginEditNote() } label: {
            Label("添加描述", systemImage: "text.quote")
              .font(.caption)
              .foregroundStyle(.tertiary)
          }
          .buttonStyle(.plain)
        }

        // 非 git 文件夹：展示最近改动的 3 个文件
        if let snap = snapshot, snap.exists, snap.git == nil {
          if snap.recentFiles.isEmpty {
            Text("最近文件：目录为空")
              .font(.caption2)
              .foregroundStyle(.tertiary)
          } else {
            HStack(spacing: 6) {
              Text("最近改动")
                .font(.caption2)
                .foregroundStyle(.tertiary)
              ForEach(snap.recentFiles) { f in
                Button {
                  NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: f.path)])
                } label: {
                  HStack(spacing: 4) {
                    Image(systemName: f.isDirectory ? "folder" : "doc.text")
                      .font(.system(size: 9.5))
                      .foregroundStyle(.secondary)
                    Text(f.name)
                      .font(.caption2)
                      .foregroundStyle(.primary)
                      .lineLimit(1)
                      .truncationMode(.middle)
                      .frame(maxWidth: 160, alignment: .leading)
                    Text(relativeTime(f.modifiedAt))
                      .font(.system(size: 10))
                      .foregroundStyle(.tertiary)
                  }
                  .padding(.horizontal, 7)
                  .padding(.vertical, 2.5)
                  .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(DS.subtleFill))
                  .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(DS.border, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .help("在访达中定位：\(f.name)")
              }
            }
            .padding(.top, 1)
          }
        }

        // git 项目：列出副本，已合并的标绿并可一键删除
        if let snap = snapshot, snap.exists, snap.git != nil, !snap.worktrees.isEmpty {
          worktreeList(snap.worktrees)
            .padding(.top, 2)
        }
      }

      Spacer(minLength: 12)
      WorkspaceButtons(workspace: workspace)
    }
    .contentShape(Rectangle())
    .onHover { hover = $0 }
    .alert("「\(workspace.name)」的中文名", isPresented: $showNameEditor) {
      TextField("例如：海印", text: $editingName)
      Button("保存") { saveDisplayName(editingName) }
      if workspace.displayName != nil {
        Button("清除中文名", role: .destructive) { saveDisplayName("") }
      }
      Button("取消", role: .cancel) {}
    } message: {
      Text("设了以后，会话（含项目群）与全景里都只显示中文名（程序内部照旧用「\(workspace.name)」）。")
    }
    .popover(isPresented: $editingNote, arrowEdge: .bottom) {
      WorkspaceNoteEditor(
        title: ConfigStore.shared.config.projectLabel(workspace.name),
        draft: $noteDraft,
        onSave: {
          ConfigStore.shared.setWorkspaceNote(path: workspace.path, noteDraft)
          desk.reload()
          editingNote = false
        },
        onCancel: { editingNote = false }
      )
    }
    .sheet(isPresented: $showProjectDocs) {
      ProjectDocsSheet(
        repoRoot: workspace.fullPath,
        title: ConfigStore.shared.config.projectLabel(workspace.name)
      )
    }
    .onAppear { syncPreviewProjectDocs() }
    .onChange(of: previewProjectDocs) { _, _ in syncPreviewProjectDocs() }
    .contextMenu {
      Button("新建 AI 会话…") { desk.openNewSession(for: workspace) }
      Button("项目文档…") { showProjectDocs = true }
      Button(workspace.displayName == nil ? "设置中文名…" : "修改中文名…") { editingName = workspace.displayName ?? ""; showNameEditor = true }
      Button(workspace.note == nil ? "添加描述…" : "编辑描述…") { beginEditNote() }
      Divider()
      Button("在访达里打开") { Terminal.open(workspace.fullPath) }
      Button("在 iTerm 里打开") { Terminal.run("", in: workspace.fullPath) }
      Button("拷贝路径") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(workspace.fullPath, forType: .string)
      }
      Divider()
      if isHiddenInSidebar {
        Button("在左栏显示") { ConfigStore.shared.unhideProject(workspace.name) }
      } else {
        Button("在左栏隐藏") { ConfigStore.shared.hideProject(workspace.name) }
      }
      Divider()
      Button("移出工作区列表", role: .destructive) {
        ConfigStore.shared.removeWorkspace(path: workspace.path)
        desk.reload()
      }
    }
  }
}

extension WorkspaceRow {
  func syncPreviewProjectDocs() {
    guard ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"] != nil else { return }
    let target = previewProjectDocs.trimmingCharacters(in: .whitespacesAndNewlines)
    if target.isEmpty {
      if showProjectDocs { showProjectDocs = false }
    } else if target == workspace.name || target == workspace.displayName {
      if !showProjectDocs { showProjectDocs = true }
    }
  }

  func beginEditNote() {
    noteDraft = workspace.note ?? ""
    editingNote = true
  }

  func saveDisplayName(_ raw: String) {
    let store = ConfigStore.shared
    guard let idx = store.config.workspaces.firstIndex(where: { $0.path == workspace.path }) else { return }
    var next = store.config.workspaces[idx]
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    next.displayName = t.isEmpty ? nil : t
    store.updateWorkspace(at: idx, next)
    desk.reload()
  }

  @ViewBuilder
  func worktreeList(_ items: [WorktreeInfo]) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      ForEach(items) { wt in
        HStack(spacing: 6) {
          Image(systemName: "arrow.triangle.branch")
            .font(.system(size: 9.5))
            .foregroundStyle(.secondary)
          Text(wt.label)
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .foregroundStyle(.primary)
            .lineLimit(1)
          if !wt.exists {
            Chip(text: "目录不见了", tint: .orange)
          } else {
            if wt.merged {
              Chip(text: "已合并", tint: .green)
            } else if wt.hasOwnCommits == false {
              Chip(text: "还没提交过")
            }
            if wt.dirtyCount > 0 {
              Chip(text: "\(wt.dirtyCount) 改动", tint: .orange)
            }
          }
          Text(Paths.pretty(wt.path))
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .truncationMode(.middle)
          if removing.contains(wt.path) {
            ProgressView().controlSize(.mini)
          } else if wt.merged && wt.exists {
            Button {
              deleteWorktree(wt)
            } label: {
              Label("删除副本", systemImage: "trash")
                .font(.caption2)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(wt.dirtyCount > 0
                  ? "这个副本还有没提交的改动，删除时会被拒绝"
                  : "分支已合进 \(wt.baseBranch)：只删副本文件夹，分支保留")
          }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.subtleFill))
        .contextMenu {
          if wt.exists {
            Button("在访达里打开") { Terminal.open(wt.path) }
            Button("在 iTerm 里打开") { Terminal.run("", in: wt.path) }
            Button("拷贝路径") {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(wt.path, forType: .string)
            }
            Divider()
          }
          Button(wt.merged ? "删除副本" : "删除副本（分支未合并）…", role: .destructive) { deleteWorktree(wt) }
        }
      }
    }
  }

  /// 删副本：只删副本文件夹、不删分支；有未提交改动时底座会拒绝。
  /// 未合并或还有 AI 开在里面时先确认一次。
  func deleteWorktree(_ wt: WorktreeInfo) {
    let wtNorm = WorktreeManager.normalize(wt.path)
    let busy = Collab.shared.rows.contains { row in
      row.state != .missing && !row.path.isEmpty && {
        let p = WorktreeManager.normalize(row.path)
        return p == wtNorm || p.hasPrefix(wtNorm + "/")
      }()
    }
    if !wt.merged || busy {
      let alert = NSAlert()
      alert.messageText = "删除副本 \(wt.label)？"
      var lines: [String] = []
      if busy { lines.append("还有 AI 会话开在这个副本里，删了它就没有工作目录了。") }
      if !wt.merged { lines.append("这个副本的分支还没合进 \(wt.baseBranch)。") }
      lines.append("只删副本文件夹，分支和已提交的内容都保留；有没提交的改动会拒绝删除。")
      alert.informativeText = lines.joined(separator: "\n")
      alert.addButton(withTitle: "删除副本")
      alert.addButton(withTitle: "取消")
      guard alert.runModal() == .alertFirstButtonReturn else { return }
    }
    let repoPath = workspace.fullPath
    let target = wt.path
    removing.insert(target)
    Task {
      let result = await Task.detached(priority: .userInitiated) {
        Result { try WorktreeManager.removeWorktree(repoPath: repoPath, worktreePath: target) }
      }.value
      removing.remove(target)
      if case .failure(let error) = result {
        let alert = NSAlert()
        alert.messageText = "没有删除副本"
        alert.informativeText = error.localizedDescription
        alert.runModal()
      }
      onWorktreesChanged()
    }
  }
}

/// 工作区快捷操作按钮：三步「新会话」+ 仅显示本机已安装的 AI 工具 + iTerm / 访达
struct WorkspaceButtons: View {
  @Environment(Haiyin.self) private var desk
  @Environment(\.openWindow) private var openWindow
  var workspace: HaiyinProject
  var compact = false

  private var installedTools: [(id: String, name: String, icon: String)] {
    LaunchPreset.installedTools
  }

  var body: some View {
    HStack(spacing: 6) {
      Button {
        openWindow(id: "main")
        desk.openNewSession(for: workspace)
      } label: {
        if compact {
          Image(systemName: "sparkles")
        } else {
          Label("新会话", systemImage: "sparkles")
        }
      }
      .buttonStyle(DSButtonStyle(.primary, size: .compact, iconOnly: compact))
      .help("打开三步新建会话，预填此工作区目录（可选自由对话或角色预设）")

      ForEach(installedTools, id: \.id) { tool in
        if !compact || tool.id != "codex" {
          Button(tool.id == "claude" ? "Claude" : tool.id == "agy" ? "agy" : "Codex") {
            launchQuick(tool: tool.id)
          }
          .buttonStyle(DSButtonStyle(.secondary, size: .compact))
          .help(quickHelp(tool: tool.id))
        }
      }

      if !compact {
        Button { Terminal.run("", in: workspace.fullPath) } label: { Image(systemName: "terminal") }
          .buttonStyle(DSButtonStyle(.secondary, size: .compact, iconOnly: true))
          .instantTooltip("在 iTerm 打开此文件夹", placement: .bottomTrailing)
        Button { Terminal.open(workspace.fullPath) } label: { Image(systemName: "folder") }
          .buttonStyle(DSButtonStyle(.secondary, size: .compact, iconOnly: true))
          .instantTooltip("在访达打开此文件夹", placement: .bottomTrailing)
      }
    }
  }

  private func launchQuick(tool: String) {
    Collab.shared.launchCLI(
      tool: tool,
      role: .none,
      path: workspace.fullPath,
      project: workspace.name,
      register: false,
      useDefaultPreset: false
    )
  }

  private func quickHelp(tool: String) -> String {
    let label = tool == "claude" ? "Claude" : tool == "agy" ? "agy" : "Codex"
    return "在海印里进入此目录并直接启动 \(label)（自由对话）"
  }
}

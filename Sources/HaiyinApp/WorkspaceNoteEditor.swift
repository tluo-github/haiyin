import SwiftUI

/// 工作区描述（如名字的《楞严经》出处）：工作区页与会话左栏共用的编辑弹窗
struct WorkspaceNoteEditor: View {
  var title: String
  @Binding var draft: String
  var onSave: () -> Void
  var onCancel: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("\(title) 的描述")
        .font(.headline)
      Text("如名字的《楞严经》出处；工作区页直接显示，会话左栏悬停显示")
        .font(.caption)
        .foregroundStyle(.secondary)
      TextEditor(text: $draft)
        .font(.system(size: 13))
        .scrollContentBackground(.hidden)
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(DS.divider))
        .frame(width: 360, height: 130)
      HStack {
        Spacer()
        Button("取消", action: onCancel)
          .keyboardShortcut(.cancelAction)
        Button("保存", action: onSave)
          .keyboardShortcut(.defaultAction)
          .buttonStyle(.borderedProminent)
      }
    }
    .padding(14)
  }
}

extension ConfigStore {
  /// 按工作区路径写描述（空串清除）
  func setWorkspaceNote(path: String, _ raw: String) {
    let norm = Paths.expand(path)
    guard let idx = config.workspaces.firstIndex(where: { Paths.expand($0.path) == norm }) else { return }
    var next = config.workspaces[idx]
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    next.note = t.isEmpty ? nil : t
    updateWorkspace(at: idx, next)
  }
}

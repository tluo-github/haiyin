import AppKit
import HaiyinCore
import SwiftUI

struct DataTransferSection: View {
  @State private var includeEvents = true
  @State private var statusMessage: String?
  @State private var statusIsError = false

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 3) {
        Text("数据迁移（导出 / 导入）").font(.callout.weight(.semibold))
        Text("在设备间备份或迁移角色配置，可选包含任务事件历史。")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Toggle("同时包含任务事件历史", isOn: $includeEvents)
        .toggleStyle(.checkbox)

      HStack(spacing: 8) {
        Button("导出数据…", action: exportData)
          .buttonStyle(.bordered)
          .controlSize(.small)
        Button("导入数据…", action: importData)
          .buttonStyle(.bordered)
          .controlSize(.small)
      }

      if let statusMessage {
        Text(statusMessage)
          .font(.caption)
          .foregroundStyle(statusIsError ? Color(nsColor: .systemRed) : .secondary)
          .textSelection(.enabled)
      }
    }
    .padding(16)
    .surfaceCard(radius: 12)
  }

  private func exportData() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "haiyin-backup-\(Self.dateStamp()).json"
    panel.canCreateDirectories = true
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let summary = try DataTransfer.export(to: url.path, rolesOnly: !includeEvents)
      showStatus("已导出 \(summary.roleCount) 个角色、\(summary.eventCount) 条事件。")
    } catch {
      showStatus("导出失败：\(error.localizedDescription)", isError: true)
    }
  }

  private func importData() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    guard panel.runModal() == .OK, let url = panel.url else { return }

    let alert = NSAlert()
    alert.messageText = "选择导入方式"
    alert.informativeText = "合并会保留本机其他角色；覆盖会删除导入包中没有的非内置角色。内置 brain 和 worker 始终保留。"
    alert.addButton(withTitle: "合并导入（推荐）")
    alert.addButton(withTitle: "覆盖非内置角色")
    alert.addButton(withTitle: "取消")
    let response = alert.runModal()
    guard response == .alertFirstButtonReturn || response == .alertSecondButtonReturn else { return }

    do {
      let summary = try DataTransfer.import(from: url.path, replaceRoles: response == .alertSecondButtonReturn)
      RoleStore.resetCache()
      PresetStore.shared.reload()
      showStatus("已导入 \(summary.importedRoleCount) 个角色、\(summary.insertedEventCount) 条新事件。")
    } catch {
      showStatus("导入失败：\(error.localizedDescription)", isError: true)
    }
  }

  private func showStatus(_ message: String, isError: Bool = false) {
    statusMessage = message
    statusIsError = isError
  }

  private static func dateStamp() -> String {
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .current
    formatter.dateFormat = "yyyyMMdd"
    return formatter.string(from: Date())
  }
}

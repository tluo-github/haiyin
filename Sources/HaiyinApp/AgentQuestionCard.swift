import AppKit
import HaiyinCore
import SwiftUI

/// 单道 AI 询问题目（来自 agy `ask_question` 或 Claude Code `AskUserQuestion`）
struct AgentQuestionItem: Hashable, Equatable {
  var question: String
  var options: [String]
  var isMultiSelect: Bool
  var recommendedIndex: Int?
  /// 可选：每个选项的辅助说明（Claude Code `AskUserQuestion` 对象选项的 `description`）
  var optionDescriptions: [String?] = []

  init(
    question: String,
    options: [String],
    isMultiSelect: Bool = false,
    recommendedIndex: Int? = nil,
    optionDescriptions: [String?] = []
  ) {
    self.question = question
    self.options = options
    self.isMultiSelect = isMultiSelect
    self.recommendedIndex = recommendedIndex
    self.optionDescriptions = optionDescriptions
  }
}

/// 一次 AI 询问调用的完整模型
struct AgentQuestionPrompt: Hashable, Equatable {
  var toolName: String
  var callId: String?
  var questions: [AgentQuestionItem]
  var isResolved: Bool
  var answerSummary: String?

  init(
    toolName: String,
    callId: String? = nil,
    questions: [AgentQuestionItem],
    isResolved: Bool = false,
    answerSummary: String? = nil
  ) {
    self.toolName = toolName
    self.callId = callId
    self.questions = questions
    self.isResolved = isResolved
    self.answerSummary = answerSummary
  }
}

/// 解析 agy `ask_question` 与 Claude Code `AskUserQuestion` 参数与结果（纯函数）
enum AgentQuestionParser {
  static func isQuestionToolName(_ name: String) -> Bool {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed == "ask_question" || trimmed == "AskUserQuestion"
  }

  /// 去掉选项开头的 `(Recommended)`（大小写不敏感），返回展示文本与是否为推荐项
  static func stripRecommendedPrefix(_ raw: String) -> (text: String, isRecommended: Bool) {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = trimmed.lowercased()
    let prefixes = ["(recommended)", "（recommended）"]
    for prefix in prefixes where lower.hasPrefix(prefix) {
      let rest = String(trimmed.dropFirst(prefix.count))
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return (rest.isEmpty ? trimmed : rest, true)
    }
    return (trimmed, false)
  }

  /// 解析工具调用参数；不是询问工具或没有有效题目时返回 nil
  static func parse(toolName: String, callId: String?, rawArgs: Any?) -> AgentQuestionPrompt? {
    let cleanName = toolName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard isQuestionToolName(cleanName) else { return nil }
    guard let dict = decodeDict(rawArgs) else { return nil }

    var rawQuestions = dict["questions"] as? [Any]
    if rawQuestions == nil, let str = dict["questions"] as? String,
       let data = str.data(using: .utf8),
       let decoded = try? JSONSerialization.jsonObject(with: data) as? [Any] {
      rawQuestions = decoded
    }
    guard let rawQuestions, !rawQuestions.isEmpty else { return nil }

    var items: [AgentQuestionItem] = []
    for entry in rawQuestions {
      guard let qDict = entry as? [String: Any] else { continue }
      let questionText = ((qDict["question"] as? String)
        ?? (qDict["title"] as? String)
        ?? (qDict["header"] as? String)
        ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !questionText.isEmpty else { continue }

      let isMulti = (qDict["is_multi_select"] as? Bool)
        ?? (qDict["multiSelect"] as? Bool)
        ?? (qDict["isMultiSelect"] as? Bool)
        ?? false

      var options: [String] = []
      var descriptions: [String?] = []
      var recommendedIdx: Int?

      var rawOptions = qDict["options"] as? [Any]
      if rawOptions == nil, let optStr = qDict["options"] as? String,
         let data = optStr.data(using: .utf8),
         let decoded = try? JSONSerialization.jsonObject(with: data) as? [Any] {
        rawOptions = decoded
      }

      for rawOpt in rawOptions ?? [] {
        let labelRaw: String?
        let descRaw: String?
        if let s = rawOpt as? String {
          labelRaw = s
          descRaw = nil
        } else if let obj = rawOpt as? [String: Any] {
          labelRaw = (obj["label"] as? String) ?? (obj["text"] as? String) ?? (obj["title"] as? String)
          let d = (obj["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
          descRaw = (d?.isEmpty == false) ? d : nil
        } else {
          labelRaw = nil
          descRaw = nil
        }
        guard let labelRaw else { continue }
        let stripped = stripRecommendedPrefix(labelRaw)
        guard !stripped.text.isEmpty else { continue }
        if stripped.isRecommended && recommendedIdx == nil {
          recommendedIdx = options.count
        }
        options.append(stripped.text)
        descriptions.append(descRaw)
      }

      let hasAnyDesc = descriptions.contains(where: { $0 != nil })
      items.append(AgentQuestionItem(
        question: questionText,
        options: options,
        isMultiSelect: isMulti,
        recommendedIndex: recommendedIdx,
        optionDescriptions: hasAnyDesc ? descriptions : []
      ))
    }

    guard !items.isEmpty else { return nil }
    return AgentQuestionPrompt(
      toolName: cleanName,
      callId: (callId?.isEmpty == false) ? callId : nil,
      questions: items,
      isResolved: false,
      answerSummary: nil
    )
  }

  /// 从 agy GENERIC 或 Claude tool_result 提取简洁结果摘要；取消/跳过返回固定中文说明
  static func summarizeResult(status: String? = nil, content: Any?, isError: Bool = false) -> String {
    let upperStatus = status?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
    let rawText = extractPlainText(content).trimmingCharacters(in: .whitespacesAndNewlines)

    if isCanceledOrSkipped(status: upperStatus, text: rawText, isError: isError) {
      return "已在终端取消或跳过"
    }

    if let structured = extractStructuredAnswers(rawText) {
      return truncateSingleLine(structured, limit: 220)
    }

    if !rawText.isEmpty {
      var cleaned = rawText
      let claudePrefix = "User has answered your questions:"
      if cleaned.hasPrefix(claudePrefix) {
        cleaned = String(cleaned.dropFirst(claudePrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
      }
      if !cleaned.isEmpty {
        return truncateSingleLine(cleaned, limit: 220)
      }
    }

    return isError ? "已在终端取消或跳过" : "已完成作答"
  }

  private static func decodeDict(_ raw: Any?) -> [String: Any]? {
    if let d = raw as? [String: Any] { return d }
    if let s = raw as? String, let data = s.data(using: .utf8),
       let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      return d
    }
    return nil
  }

  private static func extractPlainText(_ content: Any?) -> String {
    if let s = content as? String { return s }
    if let arr = content as? [[String: Any]] {
      return arr.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
    if let dict = content as? [String: Any] {
      if let data = try? JSONSerialization.data(withJSONObject: dict),
         let s = String(data: data, encoding: .utf8) {
        return s
      }
    }
    return ""
  }

  private static func isCanceledOrSkipped(status: String, text: String, isError: Bool) -> Bool {
    if ["CANCELED", "CANCELLED", "SKIPPED", "REJECTED", "ABORTED"].contains(status) {
      return true
    }
    let low = text.lowercased()
    let markers = [
      "cancel", "declined", "dismissed", "skipped", "user rejected",
      "interrupted", "aborted", "didn't answer", "did not answer", "no answer",
      "取消", "跳过"
    ]
    if markers.contains(where: { low.contains($0) }) {
      // 如果 JSON 里明显带了非空 answers，则不算取消
      if extractStructuredAnswers(text) != nil { return false }
      return true
    }
    return isError && text.isEmpty
  }

  private static func extractStructuredAnswers(_ rawText: String) -> String? {
    guard let data = rawText.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return nil
    }
    // 形态 1：{"answers": {"问题": "选项"}}
    if let map = obj["answers"] as? [String: Any], !map.isEmpty {
      let pairs = map.keys.sorted().compactMap { key -> String? in
        let val = formatAnswerValue(map[key])
        guard !val.isEmpty else { return nil }
        return "\(key)：\(val)"
      }
      if !pairs.isEmpty { return pairs.joined(separator: "；") }
    }
    // 形态 2：{"answers": [{"question": "...", "answer": "..."}]} 或 {"responses": [...]}
    for key in ["answers", "responses", "results"] {
      if let arr = obj[key] as? [Any], !arr.isEmpty {
        let parts: [String] = arr.compactMap { elem in
          if let s = elem as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
          }
          if let d = elem as? [String: Any] {
            let val = formatAnswerValue(d["answer"] ?? d["answers"] ?? d["selected"] ?? d["response"] ?? d["value"])
            guard !val.isEmpty else { return nil }
            if let q = (d["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
              return "\(q)：\(val)"
            }
            return val
          }
          return nil
        }
        if !parts.isEmpty { return parts.joined(separator: "；") }
      }
    }
    // 形态 3：{"answer": "..."} 或 {"selected": "..."}
    for key in ["answer", "selected", "response"] {
      let val = formatAnswerValue(obj[key])
      if !val.isEmpty { return val }
    }
    return nil
  }

  private static func formatAnswerValue(_ val: Any?) -> String {
    if let s = val as? String {
      return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let arr = val as? [String] {
      return arr
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
        .joined(separator: "、")
    }
    return ""
  }

  private static func truncateSingleLine(_ s: String, limit: Int) -> String {
    let flat = s
      .replacingOccurrences(of: "\r\n", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\r", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard flat.count > limit else { return flat }
    return String(flat.prefix(limit)) + "…"
  }
}

/// 将用户在询问卡片里的点选与补充说明格式化为清晰 Markdown 回复（纯函数）
enum AgentQuestionFormatter {
  static func format(
    prompt: AgentQuestionPrompt,
    selections: [Int: Set<Int>],
    customTexts: [Int: String]
  ) -> String {
    var sections: [String] = []
    for (idx, item) in prompt.questions.enumerated() {
      let pickedIndices = (selections[idx] ?? [])
        .filter { $0 >= 0 && $0 < item.options.count }
        .sorted()
      let pickedOptions = pickedIndices.map { item.options[$0] }
      let custom = (customTexts[idx] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !pickedOptions.isEmpty || !custom.isEmpty else { continue }

      var lines: [String] = []
      lines.append("\(idx + 1). **\(item.question)**")
      if !pickedOptions.isEmpty {
        lines.append("- 选择：\(pickedOptions.joined(separator: "；"))")
      }
      if !custom.isEmpty {
        lines.append("- 补充：\(custom)")
      }
      sections.append(lines.joined(separator: "\n"))
    }
    guard !sections.isEmpty else { return "" }
    return "回答上述询问：\n\n" + sections.joined(separator: "\n\n")
  }
}

/// 会话时间线内的「AI 询问」卡片：待答态支持海印内直接点选/补充并通过 `haiyin send --cancel-prompt` 回传；已答态柔和回显结果。
struct AgentQuestionCard: View {
  var prompt: AgentQuestionPrompt
  var date: Date? = nil
  var isOnline: Bool
  var onSubmit: (String) async -> DirectSendRunner.Outcome
  var onFocusTerminal: (() -> Void)? = nil

  @State private var selections: [Int: Set<Int>] = [:]
  @State private var customTexts: [Int: String] = [:]
  @State private var submitting = false
  @State private var submittedLocally = false
  @State private var failure: String? = nil

  private var formattedReply: String {
    AgentQuestionFormatter.format(prompt: prompt, selections: selections, customTexts: customTexts)
  }

  private var answeredQuestionCount: Int {
    prompt.questions.indices.filter { idx in
      let hasPick = !(selections[idx]?.isEmpty ?? true)
      let hasText = !(customTexts[idx]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
      return hasPick || hasText
    }.count
  }

  private var canSubmit: Bool {
    !prompt.isResolved && !submittedLocally && isOnline && !submitting && !formattedReply.isEmpty
  }

  var body: some View {
    if prompt.isResolved {
      resolvedCard
    } else {
      pendingCard
    }
  }

  // MARK: - 待答态

  private var pendingCard: some View {
    VStack(alignment: .leading, spacing: 0) {
      // 顶栏
      HStack(spacing: 8) {
        Image(systemName: "questionmark.circle.fill")
          .font(.system(size: 13.5, weight: .semibold))
          .foregroundStyle(AgentState.waiting.color)

        Text("等待回答（共 \(prompt.questions.count) 题）")
          .font(.system(size: 12.5, weight: .semibold))
          .foregroundStyle(.primary)

        if let date {
          Text(ChatTime.clock(date))
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.secondary)
        }

        Spacer(minLength: 8)

        if let onFocusTerminal {
          Button(action: onFocusTerminal) {
            HStack(spacing: 4) {
              Image(systemName: "terminal")
                .font(.system(size: 10.5))
              Text("去 iTerm")
                .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(DS.subtleFill, in: Capsule())
            .overlay(Capsule().strokeBorder(DS.border, lineWidth: 0.75))
            .contentShape(Capsule())
          }
          .buttonStyle(.plain)
          .help("切到 iTerm 分屏直接作答")
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
      .background(AgentState.waiting.color.opacity(0.08))

      Rectangle()
        .fill(AgentState.waiting.color.opacity(0.18))
        .frame(height: 0.75)

      // 题干列表
      VStack(alignment: .leading, spacing: 14) {
        ForEach(Array(prompt.questions.enumerated()), id: \.offset) { qIdx, qItem in
          questionBlock(index: qIdx, item: qItem)
          if qIdx < prompt.questions.count - 1 {
            Rectangle()
              .fill(DS.divider)
              .frame(height: 0.75)
          }
        }
      }
      .padding(14)
      .disabled(submitting || submittedLocally)
      .opacity(submittedLocally ? 0.65 : 1)

      Rectangle()
        .fill(DS.divider)
        .frame(height: 0.75)

      // 底栏操作与提示
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 10) {
          if submittedLocally {
            HStack(spacing: 6) {
              Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(DS.stepDone)
              Text("回答已发送，等待 AI 继续处理…")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }
          } else if !isOnline {
            Text("当前会话已离线，无法在海印内直接提交")
              .font(.system(size: 12))
              .foregroundStyle(.secondary)
          } else {
            Text(answeredQuestionCount > 0 ? "已填 \(answeredQuestionCount)/\(prompt.questions.count) 题" : "请至少选择或填写一题")
              .font(.system(size: 12).monospacedDigit())
              .foregroundStyle(.secondary)
          }

          Spacer(minLength: 8)

          if submitting {
            HStack(spacing: 6) {
              ProgressView()
                .controlSize(.small)
                .scaleEffect(0.8)
              Text("正在提交…")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }
          }

          Button(action: submit) {
            Text("提交回答")
              .font(.system(size: 12.5, weight: .semibold))
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.regular)
          .disabled(!canSubmit)
        }

        if let failure, !failure.isEmpty {
          HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
              .font(.system(size: 11.5))
              .foregroundStyle(DS.stateError)
              .padding(.top, 1)
            Text(failure)
              .font(.system(size: 12))
              .foregroundStyle(DS.stateError)
              .fixedSize(horizontal: false, vertical: true)
              .textSelection(.enabled)
          }
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .wallpaperGlass(.card, solid: DS.surface, in: RoundedRectangle(cornerRadius: ChatLayout.cardCornerRadius, style: .continuous))
    .clipShape(RoundedRectangle(cornerRadius: ChatLayout.cardCornerRadius, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: ChatLayout.cardCornerRadius, style: .continuous)
        .strokeBorder(AgentState.waiting.color.opacity(0.42), lineWidth: 1)
    )
    .shadow(color: DS.shadow, radius: 6, y: 1.5)
  }

  @ViewBuilder
  private func questionBlock(index qIdx: Int, item: AgentQuestionItem) -> some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        if prompt.questions.count > 1 {
          Text("\(qIdx + 1).")
            .font(.system(size: 13.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(AgentState.waiting.color)
        }
        Text(item.question)
          .font(.system(size: 14, weight: .semibold))
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)

        Text(item.isMultiSelect ? "多选" : "单选")
          .font(.system(size: 10.5, weight: .medium))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 6)
          .padding(.vertical, 1.5)
          .background(DS.subtleFill, in: Capsule())
          .fixedSize()
      }

      if !item.options.isEmpty {
        VStack(alignment: .leading, spacing: 6) {
          ForEach(Array(item.options.enumerated()), id: \.offset) { optIdx, optText in
            let isSelected = selections[qIdx]?.contains(optIdx) == true
            let isRecommended = item.recommendedIndex == optIdx
            let desc = optIdx < item.optionDescriptions.count ? item.optionDescriptions[optIdx] : nil

            Button {
              toggleOption(questionIndex: qIdx, optionIndex: optIdx, isMulti: item.isMultiSelect)
            } label: {
              HStack(alignment: .top, spacing: 8) {
                Image(systemName: item.isMultiSelect
                      ? (isSelected ? "checkmark.square.fill" : "square")
                      : (isSelected ? "largecircle.fill.circle" : "circle"))
                  .font(.system(size: 13.5))
                  .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                  .padding(.top, 1.5)

                VStack(alignment: .leading, spacing: 2) {
                  HStack(alignment: .center, spacing: 6) {
                    Text(optText)
                      .font(.system(size: 13))
                      .foregroundStyle(.primary)
                      .fixedSize(horizontal: false, vertical: true)
                    if isRecommended {
                      Text("推荐")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DS.stepBlue)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(DS.stepTrack, in: Capsule())
                        .fixedSize()
                    }
                  }
                  if let desc, !desc.isEmpty {
                    Text(desc)
                      .font(.system(size: 11.5))
                      .foregroundStyle(.secondary)
                      .fixedSize(horizontal: false, vertical: true)
                  }
                }
                Spacer(minLength: 0)
              }
              .padding(.horizontal, 10)
              .padding(.vertical, 8)
              .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .fill(isSelected ? Color.accentColor.opacity(0.12) : DS.subtleFill)
              )
              .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .strokeBorder(isSelected ? Color.accentColor.opacity(0.45) : DS.border, lineWidth: 0.75)
              )
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
          }
        }
      }

      TextField("自定义 / 补充说明…", text: customTextBinding(for: qIdx))
        .textFieldStyle(.plain)
        .font(.system(size: 12.5))
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(DS.canvas.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(DS.border, lineWidth: 0.75)
        )
    }
  }

  // MARK: - 已答态

  private var resolvedCard: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 7) {
        Image(systemName: "checkmark.circle.fill")
          .font(.system(size: 12.5, weight: .semibold))
          .foregroundStyle(DS.stepDone)

        Text("已回答")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(DS.stepDone)
          .padding(.horizontal, 7)
          .padding(.vertical, 1.5)
          .background(DS.stepDone.opacity(0.13), in: Capsule())

        Text("共 \(prompt.questions.count) 题")
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)

        if let date {
          Text(ChatTime.clock(date))
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.tertiary)
        }

        Spacer(minLength: 0)
      }

      VStack(alignment: .leading, spacing: 5) {
        ForEach(Array(prompt.questions.enumerated()), id: \.offset) { idx, item in
          HStack(alignment: .firstTextBaseline, spacing: 6) {
            if prompt.questions.count > 1 {
              Text("\(idx + 1).")
                .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
            }
            Text(item.question)
              .font(.system(size: 13, weight: .medium))
              .foregroundStyle(.primary)
              .fixedSize(horizontal: false, vertical: true)
              .textSelection(.enabled)
          }
        }
      }

      if let summary = prompt.answerSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
        Text(summary)
          .font(.system(size: 12.5))
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
          .padding(.horizontal, 10)
          .padding(.vertical, 7)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(DS.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 11)
    .frame(maxWidth: .infinity, alignment: .leading)
    .wallpaperGlass(.card, solid: DS.surface, in: RoundedRectangle(cornerRadius: ChatLayout.cardCornerRadius, style: .continuous))
    .clipShape(RoundedRectangle(cornerRadius: ChatLayout.cardCornerRadius, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: ChatLayout.cardCornerRadius, style: .continuous)
        .strokeBorder(DS.border, lineWidth: 0.85)
    )
  }

  // MARK: - 交互逻辑

  private func toggleOption(questionIndex: Int, optionIndex: Int, isMulti: Bool) {
    failure = nil
    var set = selections[questionIndex] ?? []
    if set.contains(optionIndex) {
      set.remove(optionIndex)
    } else if isMulti {
      set.insert(optionIndex)
    } else {
      set = [optionIndex]
    }
    selections[questionIndex] = set
  }

  private func customTextBinding(for qIdx: Int) -> Binding<String> {
    Binding(
      get: { customTexts[qIdx] ?? "" },
      set: {
        customTexts[qIdx] = $0
        if failure != nil { failure = nil }
      }
    )
  }

  private func submit() {
    let reply = formattedReply
    guard !reply.isEmpty, !submitting else { return }
    submitting = true
    failure = nil
    Task {
      let outcome = await onSubmit(reply)
      submitting = false
      switch outcome {
      case .delivered, .queued:
        submittedLocally = true
      case .failed(let msg):
        failure = msg
      }
    }
  }
}

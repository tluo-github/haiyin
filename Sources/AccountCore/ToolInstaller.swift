import Foundation

/// 支持在海印中检测并拉起终端一键安装的 AI CLI（App 本身不联网，仅拼装官方安装命令）。
public enum InstallableTool: String, CaseIterable, Identifiable, Sendable {
  case claude
  case codex
  case agy
  case opencode

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .claude: "Claude Code"
    case .codex: "Codex CLI"
    case .agy: "agy（Antigravity CLI）"
    case .opencode: "OpenCode"
    }
  }

  public init?(accountTool: AccountTool) {
    self.init(rawValue: accountTool.rawValue)
  }
}

public struct ToolInstallEnvironment: Equatable, Sendable {
  public var hasBrew: Bool
  public var hasNpm: Bool
  public var proxy: String

  public init(hasBrew: Bool, hasNpm: Bool, proxy: String = "") {
    self.hasBrew = hasBrew
    self.hasNpm = hasNpm
    self.proxy = proxy
  }

  public static func current() -> ToolInstallEnvironment {
    let fm = FileManager.default
    let brewFound = fm.isExecutableFile(atPath: "/opt/homebrew/bin/brew")
      || fm.isExecutableFile(atPath: "/usr/local/bin/brew")
      || AccountBinary.find("brew", override: "HAIYIN_BREW") != nil
    let npmFound = AccountBinary.find("npm", override: "HAIYIN_NPM") != nil
    return ToolInstallEnvironment(
      hasBrew: brewFound,
      hasNpm: npmFound,
      proxy: AccountConfig.effectiveProxy()
    )
  }
}

public struct ToolInstallPlan: Equatable, Sendable {
  public let tool: InstallableTool
  /// 展示与复制用的干净官方安装命令
  public let displayCommand: String
  /// 拉起终端执行的完整命令（若海印配置了代理则自动注入代理环境变量）
  public let terminalCommand: String
  /// 缺少前置依赖时的中文提示（nil 表示可直接一键安装）
  public let missingPrerequisite: String?
  /// 缺少 Homebrew 时可供一键执行的安装命令
  public let prerequisiteCommand: String?

  public var canInstallDirectly: Bool { missingPrerequisite == nil }
}

public enum ToolInstaller {
  public static let homebrewInstallCommand =
    #"/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)""#

  public static func isInstalled(_ tool: InstallableTool) -> Bool {
    switch tool {
    case .claude: return AccountBinary.find("claude", override: "HAIYIN_CLAUDE") != nil
    case .codex: return AccountBinary.find("codex", override: "HAIYIN_CODEX") != nil
    case .agy: return AccountBinary.find("agy", override: "HAIYIN_AGY") != nil
    case .opencode: return ModelRunner.openCode != nil
    }
  }

  public static func plan(
    for tool: InstallableTool,
    env: ToolInstallEnvironment = .current()
  ) -> ToolInstallPlan {
    let display: String
    var missing: String? = nil
    var prereq: String? = nil

    switch tool {
    case .claude:
      display = "curl -fsSL https://claude.ai/install.sh | bash"

    case .opencode:
      if env.hasBrew {
        display = "brew install anomalyco/tap/opencode-v2"
      } else {
        display = "curl -fsSL https://opencode.ai/install | bash"
      }

    case .codex:
      if env.hasNpm {
        display = "npm install -g @openai/codex"
      } else if env.hasBrew {
        display = "brew install --cask codex"
      } else {
        display = "npm install -g @openai/codex"
        missing = "需要先安装 Homebrew 或 Node.js（npm）"
        prereq = withProxyPrefix(homebrewInstallCommand, proxy: env.proxy)
      }

    case .agy:
      display = "brew install --cask antigravity"
      if !env.hasBrew {
        missing = "需要先安装 Homebrew"
        prereq = withProxyPrefix(homebrewInstallCommand, proxy: env.proxy)
      }
    }

    let execCmd = withProxyPrefix(display, proxy: env.proxy)
    return ToolInstallPlan(
      tool: tool,
      displayCommand: display,
      terminalCommand: execCmd,
      missingPrerequisite: missing,
      prerequisiteCommand: prereq
    )
  }

  public static func withProxyPrefix(_ command: String, proxy: String) -> String {
    let clean = proxy.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, AccountConfig.isValidProxy(clean) else { return command }
    let q = shellSingleQuote(clean)
    return "export HTTP_PROXY=\(q) HTTPS_PROXY=\(q) ALL_PROXY=\(q) http_proxy=\(q) https_proxy=\(q) all_proxy=\(q) && \(command)"
  }

  private static func shellSingleQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }
}

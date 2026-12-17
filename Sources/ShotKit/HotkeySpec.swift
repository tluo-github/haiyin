import AppKit
import Carbon.HIToolbox

/// 截图快捷键的描述：存进 config.json 的写法是 `ctrl+cmd+a`（修饰键 ctrl / opt / shift / cmd + 一个键名）。
public struct ShotHotkeySpec: Equatable, Sendable {
  public var keyCode: UInt32
  /// Carbon 修饰键位（controlKey / optionKey / shiftKey / cmdKey）
  public var modifiers: UInt32

  public static let `default` = ShotHotkeySpec(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(controlKey | cmdKey))
  /// config.json 里的字段名
  public static let configKey = "shotHotkey"

  public init(keyCode: UInt32, modifiers: UInt32) {
    self.keyCode = keyCode
    self.modifiers = modifiers
  }

  /// 从 `ctrl+cmd+a` 这样的文字解析；认不出返回 nil
  public init?(string: String) {
    var mods: UInt32 = 0
    var key: UInt32?
    for raw in string.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
      switch raw {
      case "ctrl", "control", "⌃": mods |= UInt32(controlKey)
      case "opt", "option", "alt", "⌥": mods |= UInt32(optionKey)
      case "shift", "⇧": mods |= UInt32(shiftKey)
      case "cmd", "command", "⌘": mods |= UInt32(cmdKey)
      default:
        guard key == nil, let code = Self.keyNames.first(where: { $0.value == raw })?.key else { return nil }
        key = code
      }
    }
    guard let key else { return nil }
    self.init(keyCode: key, modifiers: mods)
  }

  /// 录制框里按下的键（NSEvent 的键码 + 修饰键）；不认识的键返回 nil
  public init?(keyCode: UInt16, flags: NSEvent.ModifierFlags) {
    guard Self.keyNames[UInt32(keyCode)] != nil else { return nil }
    var mods: UInt32 = 0
    if flags.contains(.control) { mods |= UInt32(controlKey) }
    if flags.contains(.option) { mods |= UInt32(optionKey) }
    if flags.contains(.shift) { mods |= UInt32(shiftKey) }
    if flags.contains(.command) { mods |= UInt32(cmdKey) }
    self.init(keyCode: UInt32(keyCode), modifiers: mods)
  }

  /// 至少要带 Control / Option / Command 之一，免得抢走普通打字
  public var isUsable: Bool {
    modifiers & UInt32(controlKey | optionKey | cmdKey) != 0 && Self.keyNames[keyCode] != nil
  }

  /// 存进 config.json 的写法：`ctrl+cmd+a`
  public var string: String {
    var parts: [String] = []
    if modifiers & UInt32(controlKey) != 0 { parts.append("ctrl") }
    if modifiers & UInt32(optionKey) != 0 { parts.append("opt") }
    if modifiers & UInt32(shiftKey) != 0 { parts.append("shift") }
    if modifiers & UInt32(cmdKey) != 0 { parts.append("cmd") }
    parts.append(Self.keyNames[keyCode] ?? "?")
    return parts.joined(separator: "+")
  }

  /// 界面上显示的符号写法：`⌃⌘A`
  public var symbols: String {
    var s = ""
    if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
    if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
    if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
    if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
    return s + keyLabel
  }

  /// 日志、命令行里的文字写法：`Control+Command+A`
  public var display: String {
    var parts: [String] = []
    if modifiers & UInt32(controlKey) != 0 { parts.append("Control") }
    if modifiers & UInt32(optionKey) != 0 { parts.append("Option") }
    if modifiers & UInt32(shiftKey) != 0 { parts.append("Shift") }
    if modifiers & UInt32(cmdKey) != 0 { parts.append("Command") }
    parts.append(keyLabel)
    return parts.joined(separator: "+")
  }

  private var keyLabel: String {
    let name = Self.keyNames[keyCode] ?? "?"
    switch name {
    case "space": return "空格"
    case "tab": return "Tab"
    default: return name.uppercased()
    }
  }

  /// 读 ~/.haiyin/config.json 里的 shotHotkey；没写或写错用默认 Control+Command+A
  public static func configured() -> ShotHotkeySpec {
    guard let data = FileManager.default.contents(atPath: ShotDaemonPaths.configFile),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let raw = obj[configKey] as? String,
          let spec = ShotHotkeySpec(string: raw), spec.isUsable
    else { return .default }
    return spec
  }

  /// 能用作快捷键的键：字母、数字、F1–F12、空格、Tab 和常用符号
  static let keyNames: [UInt32: String] = {
    var m: [UInt32: String] = [:]
    let letters: [(Int, String)] = [
      (kVK_ANSI_A, "a"), (kVK_ANSI_B, "b"), (kVK_ANSI_C, "c"), (kVK_ANSI_D, "d"), (kVK_ANSI_E, "e"),
      (kVK_ANSI_F, "f"), (kVK_ANSI_G, "g"), (kVK_ANSI_H, "h"), (kVK_ANSI_I, "i"), (kVK_ANSI_J, "j"),
      (kVK_ANSI_K, "k"), (kVK_ANSI_L, "l"), (kVK_ANSI_M, "m"), (kVK_ANSI_N, "n"), (kVK_ANSI_O, "o"),
      (kVK_ANSI_P, "p"), (kVK_ANSI_Q, "q"), (kVK_ANSI_R, "r"), (kVK_ANSI_S, "s"), (kVK_ANSI_T, "t"),
      (kVK_ANSI_U, "u"), (kVK_ANSI_V, "v"), (kVK_ANSI_W, "w"), (kVK_ANSI_X, "x"), (kVK_ANSI_Y, "y"),
      (kVK_ANSI_Z, "z"),
      (kVK_ANSI_0, "0"), (kVK_ANSI_1, "1"), (kVK_ANSI_2, "2"), (kVK_ANSI_3, "3"), (kVK_ANSI_4, "4"),
      (kVK_ANSI_5, "5"), (kVK_ANSI_6, "6"), (kVK_ANSI_7, "7"), (kVK_ANSI_8, "8"), (kVK_ANSI_9, "9"),
      (kVK_F1, "f1"), (kVK_F2, "f2"), (kVK_F3, "f3"), (kVK_F4, "f4"), (kVK_F5, "f5"), (kVK_F6, "f6"),
      (kVK_F7, "f7"), (kVK_F8, "f8"), (kVK_F9, "f9"), (kVK_F10, "f10"), (kVK_F11, "f11"), (kVK_F12, "f12"),
      (kVK_Space, "space"), (kVK_Tab, "tab"),
      (kVK_ANSI_Minus, "-"), (kVK_ANSI_Equal, "="), (kVK_ANSI_LeftBracket, "["), (kVK_ANSI_RightBracket, "]"),
      (kVK_ANSI_Semicolon, ";"), (kVK_ANSI_Quote, "'"), (kVK_ANSI_Comma, ","), (kVK_ANSI_Period, "."),
      (kVK_ANSI_Slash, "/"), (kVK_ANSI_Backslash, "\\"), (kVK_ANSI_Grave, "`"),
    ]
    for (code, name) in letters { m[UInt32(code)] = name }
    return m
  }()
}

import Carbon.HIToolbox
import Foundation

/// 全局快捷键（Carbon RegisterEventHotKey）：不需要辅助功能权限，按下时在主线程回调。
/// 用独占方式注册：别的程序已用 Carbon 占了同一组合键时返回 -9878，而不是两边一起响。
/// 组合键默认 Control+Command+A，可在 config.json 的 shotHotkey 改（海印设置页「海印截图」）。
@MainActor
public final class ShotHotkey {
  /// 当前要注册的组合键；换键用 `register(_:)`
  public private(set) var spec: ShotHotkeySpec
  private let action: () -> Void
  private var hotKeyRef: EventHotKeyRef?
  private var handlerRef: EventHandlerRef?

  public init(spec: ShotHotkeySpec = .default, action: @escaping () -> Void) {
    self.spec = spec
    self.action = action
  }

  /// 换成新的组合键并注册（先注销旧的），返回 Carbon 状态码，0 = 成功
  @discardableResult
  public func register(_ newSpec: ShotHotkeySpec) -> OSStatus {
    spec = newSpec
    return register()
  }

  /// 试一下这个组合键现在能不能独占注册（马上注销），给设置页「被占用」提示用；0 = 能用
  public static func probe(_ spec: ShotHotkeySpec) -> OSStatus {
    var ref: EventHotKeyRef?
    let id = EventHotKeyID(signature: OSType(0x4859_5350), id: 9)  // 'HYSP'
    let status = RegisterEventHotKey(spec.keyCode, spec.modifiers, id, GetApplicationEventTarget(),
                                     OptionBits(kEventHotKeyExclusive), &ref)
    if let ref { UnregisterEventHotKey(ref) }
    return status
  }

  /// 返回 Carbon 状态码，0 = 成功
  @discardableResult
  public func register() -> OSStatus {
    unregister()
    var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    let me = Unmanaged.passUnretained(self).toOpaque()
    let installStatus = InstallEventHandler(GetApplicationEventTarget(), { _, _, userData -> OSStatus in
      guard let userData else { return noErr }
      let hotkey = Unmanaged<ShotHotkey>.fromOpaque(userData).takeUnretainedValue()
      // Carbon 事件在主线程派发
      MainActor.assumeIsolated { hotkey.action() }
      return noErr
    }, 1, &eventType, me, &handlerRef)
    guard installStatus == noErr else { return installStatus }

    let id = EventHotKeyID(signature: OSType(0x4859_5348), id: 1)  // 'HYSH'：海印截图
    let status = RegisterEventHotKey(self.spec.keyCode, self.spec.modifiers, id, GetApplicationEventTarget(),
                                     OptionBits(kEventHotKeyExclusive), &hotKeyRef)
    if status != noErr {
      hotKeyRef = nil
      if let h = handlerRef { RemoveEventHandler(h) }
      handlerRef = nil
    }
    return status
  }

  public func unregister() {
    if let ref = hotKeyRef { UnregisterEventHotKey(ref) }
    hotKeyRef = nil
    if let h = handlerRef { RemoveEventHandler(h) }
    handlerRef = nil
  }
}

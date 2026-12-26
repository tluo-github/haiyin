import AppKit
import CoreImage
import SwiftUI

/// 全局主题：浅色 / 暗夜，所有窗口（主窗口、终端窗口、拖拽区、菜单栏面板）一起换。
/// 两层都设：NSApp.appearance 管 AppKit 画的部分（标题栏、侧栏、菜单），preferredColorScheme 管 SwiftUI。
/// 都用明确的值、不用 nil：撤成 nil 时 SwiftUI 不跟着刷新，会出现浅色底上白字。
enum Theme: String, CaseIterable, Identifiable {
  case light, dark

  var id: String { rawValue }
  var title: String { self == .light ? "浅色" : "暗夜" }
  var icon: String { self == .light ? "sun.max" : "moon" }
  var scheme: ColorScheme { self == .light ? .light : .dark }

  static let key = "theme"
  static var current: Theme { Theme(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .light }

  static func apply(_ t: Theme) {
    NSApp.appearance = NSAppearance(named: t == .light ? .aqua : .darkAqua)
  }
}

/// 极简平面原生 Mac 色盘：不用透底毛玻璃、不用厚重面包片，干净克制的实底层级
enum DS {
  private static func adaptive(light: NSColor, dark: NSColor) -> Color {
    Color(nsColor: adaptiveNSColor(light: light, dark: dark))
  }

  private static func adaptiveNSColor(light: NSColor, dark: NSColor) -> NSColor {
    NSColor(name: nil) { appearance in
      appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
    }
  }

  private static func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
  }

  /// 主画布（工作台、看板、项目底色）
  static let canvas = adaptive(light: rgba(246, 246, 248), dark: rgba(22, 22, 25))
  /// 单左栏与整窗外圈底板（与右侧悬浮大圆角主画布 DS.readingPane 拉开层级）
  static let windowChrome = adaptive(light: rgba(243, 244, 246), dark: rgba(20, 21, 24))
  /// 左侧列表底色（平铺清爽，不套面包片）
  static let listBg = adaptive(light: rgba(247, 247, 249), dark: rgba(24, 24, 27))
  /// 主表面（工作台卡片等）
  static let surface = adaptive(light: rgba(255, 255, 255), dark: rgba(31, 31, 35))
  /// 右侧阅读面（纯净高对比）
  static let readingPane = adaptive(light: rgba(255, 255, 255), dark: rgba(30, 30, 34))
  /// 底部悬浮状态栏 / 弹窗底色
  static let elevated = adaptive(light: rgba(255, 255, 255), dark: rgba(38, 38, 43))
  /// 极淡填充（胶囊、次级底块）
  static let subtleFill = adaptive(light: rgba(0, 0, 0, 0.045), dark: rgba(255, 255, 255, 0.07))
  /// 悬浮态填充
  static let hoverFill = adaptive(light: rgba(0, 0, 0, 0.04), dark: rgba(255, 255, 255, 0.06))
  /// 列表选中态填充（柔和中性）
  static let selectedFill = adaptive(light: rgba(0, 0, 0, 0.075), dark: rgba(255, 255, 255, 0.11))
  /// 用户聊天气泡底色（在 DS.canvas 柔和画布上清晰区分「我说」与「AI 卡片」）
  static let userBubble = adaptive(light: rgba(232, 237, 245), dark: rgba(44, 51, 64))
  /// 代码块底色（比卡片深一层：浅色浅灰，暗色接近黑）
  static let codeBg = adaptive(light: rgba(244, 245, 248), dark: rgba(18, 19, 22))
  /// 代码块头部底色
  static let codeHeaderBg = adaptive(light: rgba(235, 237, 242), dark: rgba(25, 26, 30))
  /// 代码块正文基础色
  static let codeText = adaptiveNSColor(light: rgba(36, 41, 47), dark: rgba(220, 226, 235))

  // 轻量代码语法着色（浅色 / 暗夜各一套，柔和护眼）
  static let syntaxKeyword = adaptiveNSColor(light: rgba(155, 35, 147), dark: rgba(252, 108, 163))
  static let syntaxString = adaptiveNSColor(light: rgba(19, 122, 71), dark: rgba(126, 211, 135))
  static let syntaxComment = adaptiveNSColor(light: rgba(110, 120, 132), dark: rgba(125, 136, 150))
  static let syntaxNumber = adaptiveNSColor(light: rgba(28, 92, 200), dark: rgba(121, 184, 255))

  // 表格与引用底色（浅色 / 暗夜自适应）
  static let tableHeaderBg = adaptive(light: rgba(0, 0, 0, 0.042), dark: rgba(255, 255, 255, 0.068))
  static let tableStripeBg = adaptive(light: rgba(0, 0, 0, 0.022), dark: rgba(255, 255, 255, 0.032))
  static let quoteBg = adaptive(light: rgba(0, 0, 0, 0.026), dark: rgba(255, 255, 255, 0.036))

  // 聊天 Markdown 同时用 SwiftUI 和 NSTextView 绘制，两边共用随主题变化的颜色。
  static let markdownBody = adaptiveNSColor(light: rgba(53, 60, 71), dark: rgba(208, 215, 226))
  static let markdownStrong = adaptiveNSColor(light: rgba(26, 33, 45), dark: rgba(239, 243, 250))
  static let markdownSecondary = adaptiveNSColor(light: rgba(89, 101, 119), dark: rgba(157, 171, 190))
  /// 行内代码：恢复 T136 之前的蓝色文字与淡蓝底
  static let inlineCodeText = adaptiveNSColor(light: rgba(11, 97, 142), dark: rgba(132, 209, 242))
  static let inlineCodeBg = adaptiveNSColor(light: rgba(231, 244, 251), dark: rgba(32, 53, 67))
  /// 常规 1px 细边框
  static let border = adaptive(light: rgba(0, 0, 0, 0.075), dark: rgba(255, 255, 255, 0.09))
  /// 强调边框
  static let borderStrong = adaptive(light: rgba(0, 0, 0, 0.14), dark: rgba(255, 255, 255, 0.16))
  /// 极轻分割线
  static let divider = adaptive(light: rgba(0, 0, 0, 0.07), dark: rgba(255, 255, 255, 0.08))
  /// 轻阴影
  static let shadow = adaptive(light: rgba(0, 0, 0, 0.045), dark: rgba(0, 0, 0, 0.25))

  // 黑白极简主操作色与微强调色（T239：浅色深炭黑底白字，暗夜纯白底深炭黑字）
  static let primaryActionBgNS = adaptiveNSColor(light: rgba(24, 25, 28), dark: rgba(244, 245, 247))
  static let primaryActionHoverBgNS = adaptiveNSColor(light: rgba(42, 44, 49), dark: rgba(228, 230, 235))
  static let primaryActionFgNS = adaptiveNSColor(light: rgba(255, 255, 255), dark: rgba(24, 25, 28))
  static let selectedStrokeNS = adaptiveNSColor(light: rgba(0, 0, 0, 0.36), dark: rgba(255, 255, 255, 0.42))

  /// 黑白极简主按钮底色
  static let primaryActionBg = Color(nsColor: primaryActionBgNS)
  /// 黑白极简主按钮悬停底色
  static let primaryActionHoverBg = Color(nsColor: primaryActionHoverBgNS)
  /// 黑白极简主按钮前景文字/图标色
  static let primaryActionFg = Color(nsColor: primaryActionFgNS)
  /// 统一克制中性选中态强调描边（替代混杂的高饱和系统蓝粗框）
  static let selectedStroke = Color(nsColor: selectedStrokeNS)

  // 角色色（T20）：专给协作身份用，和状态色（橙 working、蓝 waiting、红 error、绿 done、灰 idle/off）错开色相
  /// 大脑＝玫红（rose）：浅色用深一点的玫红压得住白底，暗夜用亮一点的粉
  static let roleBrain = adaptive(light: rgba(214, 41, 118), dark: rgba(244, 114, 182))
  /// 工人＝青色（teal）：介于绿和蓝之间，偏青，不和 done 绿、waiting 蓝撞
  static let roleWorker = adaptive(light: rgba(13, 148, 136), dark: rgba(45, 212, 191))
  /// 验收员用琥珀色，海印助手用靛蓝色
  static let roleQA = adaptive(light: rgba(166, 92, 0), dark: rgba(251, 191, 36))
  static let roleAssistant = adaptive(light: rgba(79, 70, 205), dark: rgba(165, 180, 252))
  /// T148 扩展角色色（对齐 HaiyinCore.RoleColor 7 色语义盘，浅色压得住白底，暗夜柔和提亮）
  static let roleEmerald = adaptive(light: rgba(21, 128, 61), dark: rgba(74, 222, 128))
  static let rolePurple = adaptive(light: rgba(126, 34, 206), dark: rgba(192, 132, 252))
  static let roleSlate = adaptive(light: rgba(71, 85, 105), dark: rgba(148, 163, 184))
  /// 没有身份（none）的成员：认不出工具时用中性灰
  static let roleNone = adaptive(light: rgba(118, 118, 128), dark: rgba(152, 152, 162))
  /// 没有身份的成员按工具上色（12-14 站长定，推翻 T20「普通一律中性灰」）：Claude 暖橙棕、Codex 蓝灰、agy 蓝紫，都压低饱和度，不和状态色抢眼
  static let toolClaude = adaptive(light: rgba(178, 98, 66), dark: rgba(226, 150, 118))
  static let toolCodex = adaptive(light: rgba(84, 104, 128), dark: rgba(152, 174, 200))
  static let toolAgy = adaptive(light: rgba(96, 98, 214), dark: rgba(158, 162, 250))

  // 状态语义红（T25）：专给 error（限额/API 报错）用，浅色用醒目深红、暗夜用柔和亮红，和大脑玫红清晰区分
  static let stateError = adaptive(light: rgba(220, 38, 38), dark: rgba(248, 113, 113))
  /// error 态实心按钮底色（保证浅色/暗夜下白色按钮字都有足够对比度）
  static let stateErrorSolid = adaptive(light: rgba(220, 38, 38), dark: rgba(214, 58, 58))

  // 作战地图依赖箭头（T29）：靛蓝虚线，和状态色、角色色都错开；暗夜调亮，压得住深色画布
  static let mapDependency = adaptive(light: rgba(99, 102, 241, 0.75), dark: rgba(165, 168, 255, 0.85))

  // 额度进度条语义色（T35，对齐 Quotlet）
  /// 低用量（<75%）：柔和翡翠绿
  static let quotaNormal = adaptive(light: rgba(45, 157, 98), dark: rgba(69, 201, 130))
  /// 偏高用量（75%–89%）：琥珀橙
  static let quotaWarning = adaptive(light: rgba(184, 107, 0), dark: rgba(240, 180, 41))
  /// 接近上限（≥90%）：醒目绯红
  static let quotaCritical = adaptive(light: rgba(214, 54, 43), dark: rgba(255, 99, 89))
  /// 分段进度条底槽
  static let quotaTrack = adaptive(light: rgba(0, 0, 0, 0.08), dark: rgba(255, 255, 255, 0.13))
  /// 时间窗口已过进度竖线刻度
  static let quotaMarker = adaptive(light: rgba(0, 0, 0, 0.36), dark: rgba(255, 255, 255, 0.45))
  /// 剩余重置时间高亮蓝（高饱和苹果蓝，仅高亮时长部分）
  static let quotaTime = adaptive(light: rgba(0, 102, 245), dark: rgba(59, 158, 255))

  // AI 步骤进度条语义色（T72）
  /// 步骤进度条高亮蓝（浅色清晰苹果蓝、暗夜柔和亮蓝）
  static let stepBlue = adaptive(light: rgba(10, 118, 245), dark: rgba(68, 158, 255))
  /// 步骤进度条底槽
  static let stepTrack = adaptive(light: rgba(10, 118, 245, 0.14), dark: rgba(68, 158, 255, 0.2))
  /// 已完成步骤勾选绿
  static let stepDone = adaptive(light: rgba(29, 154, 91), dark: rgba(66, 201, 130))
}

/// 挂在每个窗口的根视图上：跟着设置换配色
struct Themed: ViewModifier {
  @AppStorage(Theme.key) private var theme: Theme = .light

  func body(content: Content) -> some View {
    content
      .preferredColorScheme(theme.scheme)
      .onChange(of: theme, initial: true) { _, t in Theme.apply(t) }
  }
}

/// 隔离预览专用内存开关：仅在内存中临时屏蔽背景图，绝不改写 UserDefaults 里的 wallpaperPath
@Observable final class PreviewWallpaperOverride {
  static let shared = PreviewWallpaperOverride()
  var disabled = false
}

/// 主窗口自定义背景图（只存本地路径，图片原地读取，不复制不上传）
/// T162：照片铺满整个主窗口（fill、偏下对齐），会话页 / 群聊页的栏位和卡片改成窗口内毛玻璃透出照片；
/// 会话页空闲时仍完整、清楚地显示原图（T159）。
enum Wallpaper {
  static let pathKey = "windowBackgroundImagePath"
  /// 照片浓度（0.2…1）：越高照片越清楚、面板越透；越低照片越淡、面板越实
  static let strengthKey = "windowBackgroundStrength"
  static let defaultStrength: Double = 0.85
  static let strengthRange: ClosedRange<Double> = 0.2...1

  /// 两侧补底的模糊半径占源图宽度的比例
  private static let blurFraction: CGFloat = 0.06
  /// 预模糊时把源图缩到这个宽度再算，缓存成小图，窗口缩放不重算
  private static let ambientWidth: CGFloat = 320

  private static var cachedPath = ""
  private static var cachedMtime: Date?
  private static var cachedImage: NSImage?
  private static var cachedAmbient: NSImage?

  /// 把用户填的路径展开成绝对路径（支持 `~`）
  static func resolvedPath(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    return (trimmed as NSString).expandingTildeInPath
  }

  /// 路径非空且文件真实存在（目录不算）；供设置页校验文件存在与否
  static func isActive(_ raw: String) -> Bool {
    let p = resolvedPath(raw)
    guard !p.isEmpty else { return false }
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: p, isDirectory: &isDir) && !isDir.boolValue
  }

  /// 画布渲染层是否展示背景图：预览模式临时屏蔽（`wallpaper=off`）时返回 false，不影响真实磁盘校验
  static func isRenderActive(_ raw: String) -> Bool {
    if PreviewWallpaperOverride.shared.disabled { return false }
    return isActive(raw)
  }

  /// 按路径缓存 NSImage，文件修改时间变了才重新读盘
  static func loadImage(_ raw: String) -> NSImage? {
    let p = resolvedPath(raw)
    guard !p.isEmpty else { return nil }
    let mtime = (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date
    if p == cachedPath, let cachedImage, cachedMtime == mtime { return cachedImage }
    guard let image = NSImage(contentsOfFile: p) else { return nil }
    cachedPath = p
    cachedMtime = mtime
    cachedImage = image
    cachedAmbient = nil
    return image
  }

  /// 两侧补底：缩小 → 稍提饱和 → 重度高斯模糊（边缘先 clamp 再裁回，四周不发黑），按图缓存
  static func ambientImage(_ raw: String) -> NSImage? {
    guard let image = loadImage(raw) else { return nil }
    if let cachedAmbient { return cachedAmbient }
    guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let source = CIImage(cgImage: cg)
    let scale = min(1, ambientWidth / source.extent.width)
    let small = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let extent = small.extent
    let blurred = small
      .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.2])
      .clampedToExtent()
      .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: extent.width * blurFraction])
      .cropped(to: extent)
    guard let out = CIContext().createCGImage(blurred, from: extent) else { return nil }
    let result = NSImage(cgImage: out, size: extent.size)
    cachedAmbient = result
    return result
  }

  /// 对话区照片裁切时的竖直取景：0 = 顶对齐，1 = 底对齐。这张图主体（师父和水池）在中下部
  static let verticalBias: CGFloat = 0.85

  /// 夹到合法范围的照片浓度
  static func clampedStrength(_ s: Double) -> Double {
    min(max(s, strengthRange.lowerBound), strengthRange.upperBound)
  }

  /// 对话区里卡片底色的不透明度（无模糊）：浓度 0.2 → 0.9，默认 0.85 → 浅色 0.55 / 暗夜 0.6，线性插值，浓度 1 时再透一点
  static func cardOpacity(strength: Double, dark: Bool) -> Double {
    let t = (clampedStrength(strength) - strengthRange.lowerBound) / (defaultStrength - strengthRange.lowerBound)
    let low = dark ? 0.6 : 0.55
    return 0.9 - t * (0.9 - low)
  }

  /// 照片上盖的画布色浓度：浓度 1 时为 0（原图），越低照片越淡
  static func wash(strength: Double) -> Double {
    (1 - clampedStrength(strength)) * 0.85
  }
}

/// 对话区里的卡片背景（消息卡片、输入框 / 底部状态条、思考块、导出提示）：没设背景图是原来的 DS.* 实色，设了图是同色半透明（不模糊，照片透出来）
struct WallpaperCardBackground<S: Shape>: ViewModifier {
  var solid: Color
  var shape: S
  @AppStorage(Wallpaper.pathKey) private var path = ""
  @AppStorage(Wallpaper.strengthKey) private var strength = Wallpaper.defaultStrength
  @Environment(\.colorScheme) private var scheme

  func body(content: Content) -> some View {
    if Wallpaper.isRenderActive(path) {
      content.background(solid.opacity(Wallpaper.cardOpacity(strength: strength, dark: scheme == .dark)), in: shape)
    } else {
      content.background(solid, in: shape)
    }
  }
}

extension View {
  /// 对话区卡片背景，和原来的 `.background(DS.xxx, in: shape)` 等价
  func wallpaperGlass<S: Shape>(_ level: WallpaperGlass, solid: Color, in shape: S) -> some View {
    modifier(WallpaperCardBackground(solid: solid, shape: shape))
  }
}

/// 只剩卡片一档，保留调用处的 `.card` 写法
enum WallpaperGlass { case card }

/// 直接落在照片上的小字（发言人名、时间戳、投递状态）：设了图时垫一块半透明胶囊底（不模糊），往外扩、不改布局；没设图原样
struct WallpaperPlate: ViewModifier {
  /// 随内容一起显隐（悬停才出现的小字），隐藏时底板也不画
  var visible = true
  @AppStorage(Wallpaper.pathKey) private var path = ""
  @AppStorage(Wallpaper.strengthKey) private var strength = Wallpaper.defaultStrength
  @Environment(\.colorScheme) private var scheme

  func body(content: Content) -> some View {
    content.background {
      if visible && Wallpaper.isRenderActive(path) {
        Capsule()
          .fill(DS.surface.opacity(Wallpaper.cardOpacity(strength: strength, dark: scheme == .dark)))
          .padding(.horizontal, -7)
          .padding(.vertical, -2.5)
      }
    }
  }
}

extension View {
  func wallpaperPlate(visible: Bool = true) -> some View { modifier(WallpaperPlate(visible: visible)) }
}

/// 照片上的橙色状态字（working、未投递）：设了图且浅色时压深一档，免得和暖金色玻璃糊在一起；其余情况用原色
struct WallpaperWarmText: ViewModifier {
  var base: Color
  var enabled = true
  @AppStorage(Wallpaper.pathKey) private var path = ""
  @Environment(\.colorScheme) private var scheme

  private static let deepOrange = Color(nsColor: NSColor(srgbRed: 158 / 255, green: 72 / 255, blue: 0, alpha: 1))

  func body(content: Content) -> some View {
    content.foregroundStyle(enabled && Wallpaper.isRenderActive(path) && scheme == .light ? Self.deepOrange : base)
  }
}

extension View {
  /// 橙色状态字的前景色，设了背景图的浅色下自动压深
  func wallpaperWarmText(_ base: Color = .orange, enabled: Bool = true) -> some View {
    modifier(WallpaperWarmText(base: base, enabled: enabled))
  }
}

/// 对话区照片层：按 fill 铺满、竖直方向按 `Wallpaper.verticalBias` 偏下取景；wash 是盖在上面的画布色浓度（0 = 原图）。
struct WallpaperPhotoLayer: View {
  var image: NSImage
  var wash: Double

  var body: some View {
    GeometryReader { geo in
      let size = image.size
      let scale = max(geo.size.width / max(size.width, 1), geo.size.height / max(size.height, 1))
      let w = size.width * scale
      let h = size.height * scale
      Image(nsImage: image)
        .resizable()
        .interpolation(.high)
        .frame(width: w, height: h)
        .offset(x: (geo.size.width - w) / 2, y: (geo.size.height - h) * Wallpaper.verticalBias)
        .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        .overlay {
          if wash > 0 {
            DS.canvas.opacity(min(wash, 1))
          }
        }
    }
    .clipped()
    .allowsHitTesting(false)
  }
}

/// 完整显示（fit）的照片层：两侧用同图模糊色补满、四边柔和渐隐。只给空闲页用。
struct WallpaperFitLayer: View {
  var image: NSImage
  var ambient: NSImage?

  private let feather: CGFloat = 22

  var body: some View {
    DS.canvas
      .overlay {
        if let ambient {
          Image(nsImage: ambient)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fill)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .clipped()
          DS.canvas.opacity(0.35)
        }
      }
      .overlay {
        Image(nsImage: image)
          .resizable()
          .interpolation(.high)
          .aspectRatio(contentMode: .fit)
          .mask {
            Rectangle()
              .padding(feather)
              .blur(radius: feather)
          }
      }
      .clipped()
      .allowsHitTesting(false)
  }
}

/// 会话 / 群聊中间对话区的底：设了背景图就在这块区域里铺照片（fill、偏下取景，按浓度盖画布色），没设就是原来的 DS.canvas。
struct WallpaperChatBackdrop: View {
  @AppStorage(Wallpaper.pathKey) private var path = ""
  @AppStorage(Wallpaper.strengthKey) private var strength = Wallpaper.defaultStrength

  var body: some View {
    if Wallpaper.isRenderActive(path), let image = Wallpaper.loadImage(path) {
      WallpaperPhotoLayer(image: image, wash: Wallpaper.wash(strength: strength))
    } else {
      DS.canvas
    }
  }
}

/// 会话页空闲（没选会话）时的详情区：只有照片，完整、清楚地显示原图，不加遮罩
struct WallpaperIdleView: View {
  var image: NSImage
  var ambient: NSImage?

  var body: some View {
    WallpaperFitLayer(image: image, ambient: ambient)
  }
}

/// 切换主题的控件（菜单里用）
struct ThemePicker: View {
  @AppStorage(Theme.key) private var theme: Theme = .light

  var body: some View {
    Picker("主题", selection: $theme) {
      ForEach(Theme.allCases) { t in Label(t.title, systemImage: t.icon).tag(t) }
    }
  }
}

/// 顶部工具栏里的极简主题切换图标按钮
struct ThemeIconButton: View {
  @AppStorage(Theme.key) private var theme: Theme = .light

  var body: some View {
    Button {
      withAnimation(.easeInOut(duration: 0.15)) {
        theme = (theme == .light) ? .dark : .light
      }
    } label: {
      Label(theme == .light ? "切到暗夜外观" : "切到浅色外观", systemImage: theme == .light ? "moon" : "sun.max")
    }
    .help("当前：\(theme.title)外观（点击切换，全局生效）")
  }
}

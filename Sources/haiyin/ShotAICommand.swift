import HaiyinCore
import Foundation
import ImageIO
import ShotKit
import UniformTypeIdentifiers

enum ShotAICommand {
  static let usage = """
    用法：haiyin shot (--app <应用名> [--window <标题片段>] | --screen [编号] | --sim)
                       [--crop x,y,w,h] [--project <项目>] [--task <任务>] [--name <名>]
    存到 ~/Documents/海印/projects/<项目>/shots/<任务>/<名>.png，同名覆盖，成功只打印路径。
    项目和任务缺省按你所在的分屏认成员：项目取成员的项目，任务取副本的任务编号（如 T46），
    没有任务编号就用成员 ID；认不出成员存 projects/misc/shots/。--name 缺省用时间戳。
    屏幕从 1 开始，默认主屏。裁剪从左上角按点计算。截图不包含 iTerm。
    """

  static func run(_ args: [String]) throws {
    if args.contains("-h") || args.contains("--help") {
      if let text = HaiyinHelp.detail(for: "shot") { print(text) }
      return
    }
    var options: [String: String] = [:]
    var rest = args[...]
    while let key = rest.popFirst() {
      guard options[key] == nil else { throw HaiyinError.invalidArgument("重复参数：\(key)") }
      switch key {
      case "--sim": options[key] = "Simulator"
      case "--screen" where rest.first?.hasPrefix("--") != false: options[key] = "1"
      case "--app", "--screen", "--window", "--crop", "--project", "--task", "--name":
        guard let value = rest.popFirst(), !value.hasPrefix("--"),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          throw HaiyinError.invalidArgument("\(key) 缺少参数。\n\(usage)")
        }
        options[key] = value
      default: throw HaiyinError.invalidArgument("未知参数：\(key)\n\(usage)")
      }
    }

    let target: Capture.Target
    switch (options["--app"], options["--sim"], options["--screen"]) {
    case (let app?, nil, nil), (nil, let app?, nil):
      target = .window(app: app, title: options["--window"])
    case (nil, nil, let raw?):
      guard let n = Int(raw), n > 0, options["--window"] == nil else {
        throw HaiyinError.invalidArgument(usage)
      }
      target = .screen(n)
    default: throw HaiyinError.invalidArgument(usage)
    }

    let crop = try options["--crop"].map(parseCrop)
    let (file, root) = try destination(project: options["--project"], task: options["--task"], name: options["--name"])
    // 只在截图子命令里跑异步任务，让系统截图回调能使用主队列。
    Task {
      do {
        let image = try await Capture.image(of: target, crop: crop)
        try save(image, to: file, root: root)
        print(file.path)
        exit(0)
      } catch {
        FileHandle.standardError.write(Data("截图失败：\(error.localizedDescription)\n".utf8))
        exit(1)
      }
    }
    dispatchMain()
  }

  private static func parseCrop(_ raw: String) throws -> CGRect {
    let fields = raw.split(separator: ",", omittingEmptySubsequences: false)
    let v = fields.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    guard fields.count == 4, v.count == 4, v.allSatisfy(\.isFinite),
          v[0] >= 0, v[1] >= 0, v[2] > 0, v[3] > 0 else {
      throw HaiyinError.invalidArgument("--crop 需要 x,y,w,h 四个数字，坐标不能为负，宽高必须大于零。")
    }
    return CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
  }

  /// 存图位置：`projects/<项目>/shots/<任务>/<名>.png`（T81 统一收进 `projects/`）。
  /// 缺省按调用者分屏（`ITERM_SESSION_ID` → `members.json`）认成员：项目取成员的 project，
  /// 任务取副本的任务编号（文件夹名 `<任务>-<工具>` 或分支 `<工具>/<任务>`），没有就用成员 ID；
  /// 认不出成员又没手动指定时存 `projects/misc/shots/`；只给了任务没项目的存 `projects/misc/shots/<任务>/`。
  private static func destination(project: String?, task: String?, name: String?) throws -> (file: URL, root: URL) {
    let member = ITermBridge.currentSessionIdFromEnv().flatMap { sid in
      MemberStore.load().first { $0.sessionId == sid }
    }
    let location = member.flatMap { WorktreeManager.resolveMainRepo(for: $0.path) }
    let memberProject = member.flatMap { m in
      [m.project, location?.project].compactMap { $0 }.first { !$0.isEmpty }
    }
    let memberTask = member.map { m in
      m.task.flatMap { $0.isEmpty ? nil : $0 }
        ?? location?.task.flatMap { $0.isEmpty ? nil : $0 }
        ?? m.id
    }

    let shotProject = project ?? memberProject ?? HaiyinPaths.miscProject
    let folders: [String]
    switch (project ?? memberProject, task ?? memberTask) {
    case (nil, nil): folders = []
    case let (_, t): folders = [t ?? HaiyinPaths.miscProject]
    }

    let stamp = DateFormatter()
    stamp.locale = Locale(identifier: "en_US_POSIX")
    stamp.dateFormat = "yyyyMMdd-HHmmss-SSS"
    let base = name ?? stamp.string(from: Date())
    for part in [shotProject] + folders + [base] {
      guard !part.isEmpty, part != ".", part != "..", !part.contains("/"),
            part.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
        throw HaiyinError.invalidArgument("项目、任务和文件名都须为单个名称，不能含路径（/、..）或控制字符：\(part)")
      }
    }
    guard shotProject == HaiyinPaths.miscProject || HaiyinPaths.isUsableProjectName(shotProject) else {
      throw HaiyinError.invalidArgument("项目名不能用文稿目录里的固定名字（\(HaiyinPaths.reservedDocumentNames.sorted().joined(separator: "、"))）或以点开头：\(shotProject)")
    }
    let root = shotsRoot(shotProject)
    let dir = folders.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
    let filename = base.lowercased().hasSuffix(".png") ? base : base + ".png"
    return (dir.appendingPathComponent(filename, isDirectory: false), root)
  }

  /// 某项目的截图根 `~/Documents/海印/projects/<项目>/shots`
  private static func shotsRoot(_ project: String) -> URL {
    URL(fileURLWithPath: HaiyinPaths.shotsDir(project), isDirectory: true)
  }

  private static func save(_ image: CGImage, to file: URL, root shotsRoot: URL) throws {
    let data = NSMutableData()
    guard let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
    else { throw HaiyinError.invalidArgument("无法创建 PNG。") }
    CGImageDestinationAddImage(writer, image, nil)
    guard CGImageDestinationFinalize(writer) else { throw HaiyinError.invalidArgument("PNG 编码失败。") }
    let dir = file.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    // 防软链接把截图带出这个项目的 shots 根（名字本身已挡掉 / 和 ..）
    let root = shotsRoot.resolvingSymlinksInPath().path
    let real = dir.resolvingSymlinksInPath().path
    guard real == root || real.hasPrefix(root + "/") else {
      throw HaiyinError.invalidArgument("截图目录不能指向 shots 外部。")
    }
    try data.write(to: file, options: .atomic)
  }
}

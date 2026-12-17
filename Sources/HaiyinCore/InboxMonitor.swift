import Foundation

/// 单线程调用 refresh 和 wait。回调只负责唤醒，不在回调里读文件或推进书签。
public final class InboxMonitor {
  private struct Watch {
    let device: Int32
    let inode: UInt64
    let source: DispatchSourceFileSystemObject
  }

  private var watches = [String: Watch]()
  private let wake = DispatchSemaphore(value: 0)
  private let queue = DispatchQueue(label: "desk.inbox")

  public init() {}

  deinit {
    for watch in watches.values { watch.source.cancel() }
  }

  /// 先挂目录，再枚举并挂文件，最后由调用者读日志，避免漏掉注册期间的追加。
  public func refresh() {
    var paths = Set<String>()
    func track(_ path: String) {
      paths.insert(path)
      var info = stat()
      if let old = watches[path], stat(path, &info) == 0,
         old.device == info.st_dev, old.inode == info.st_ino { return }
      watches.removeValue(forKey: path)?.source.cancel()
      let fd = open(path, O_EVTONLY | O_CLOEXEC)
      guard fd >= 0 else { return }
      guard fstat(fd, &info) == 0 else { close(fd); return }
      let source = DispatchSource.makeFileSystemObjectSource(
        fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .revoke], queue: queue)
      source.setEventHandler { [wake] in wake.signal() }
      source.setCancelHandler { close(fd) }
      // 注册是异步的。注册完成后再检查一次，补上挂监听前后的空档。
      source.setRegistrationHandler { [wake] in wake.signal() }
      watches[path] = Watch(device: info.st_dev, inode: info.st_ino, source: source)
      source.activate()
    }

    track(HaiyinPaths.base)
    track(StatusJournal.path)
    // T80：同步监听 hooks 目录与当日事件日志，watch 收到新事件立刻唤醒
    track(HaiyinPaths.hooksDir)
    track(HookStore.eventsFilePath())
    // T47：挂文稿根、各项目文件夹、groups/、dm/ 和每个群文件夹（新建群、新建消息记录都能醒），再挂每个消息记录文件
    for dir in HaiyinPaths.groupWatchDirs() + HaiyinPaths.groupFolders() { track(dir) }
    for file in ChatStore.roomLogFiles() { track(file.path) }
    for path in watches.keys where !paths.contains(path) {
      watches.removeValue(forKey: path)?.source.cancel()
    }
  }

  @discardableResult
  public func wait(seconds: TimeInterval = 60) -> Bool {
    guard wake.wait(timeout: .now() + seconds) == .success else { return false }
    // 一批写入只需扫一次，实际读到哪里由书签决定。
    while wake.wait(timeout: .now()) == .success {}
    return true
  }
}

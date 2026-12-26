import AppKit

/// SSH 接続中と Container 接続中が共有するリモートファイル閲覧コンポーネント。
final class RemoteFileBrowser {
  var remote: (any RemoteShell)?
  var dir = "/"
  var archive: RemoteArchive?
  var archiveDir = ""
  var names: Set<String> = []
  var commandHistory: [String: [String]] = [:]

  var inArchive: Bool { archive != nil }

  func closeArchive() {
    archive = nil
    archiveDir = ""
  }

  func reset() {
    remote = nil
    names.removeAll()
    closeArchive()
    dir = "/"
  }
}

protocol RemotePane: PathPane {
  var remoteFiles: RemoteFileBrowser { get }
  func disconnect(reload: Bool) async
}

extension RemotePane {
  var context: PathContext { .posix }
  var dirPath: String { dir }

  var ssh: (any RemoteShell)? {
    get { remoteFiles.remote }
    set { remoteFiles.remote = newValue }
  }

  var dir: String {
    get { remoteFiles.dir }
    set { remoteFiles.dir = newValue }
  }

  var inArchive: Bool { remoteFiles.inArchive }

  var names: Set<String> {
    get { remoteFiles.names }
    set { remoteFiles.names = newValue }
  }

  var commandHistory: [String: [String]] {
    get { remoteFiles.commandHistory }
    set { remoteFiles.commandHistory = newValue }
  }

  func disconnect() async { await disconnect(reload: true) }
  func goToDir(_ path: String, focus: String?) async { await performRemoteGoToDir(path, focus: focus) }
  func editFile(_ path: String) async { await editRemoteFile(path) }

  func refind(_ found: PathBrowserState.Found) async throws -> [FoundItem] {
    guard let current = remoteFiles.remote else { return [] }
    return try await findRemoteFiles(current, found.query)
  }

  func foundData(_ item: FoundItem) -> Any {
    RemoteEntry(name: PathContext.posix.basename(item.path), isDir: item.isDir, size: item.size, modified: item.modified, mode: item.mode.map { $0 & 0xfff })
  }

  func forgetRemoteConnection() {
    clearFound()
    remoteFiles.reset()
    marks.clear()
    usage = nil
  }

  var remoteLocation: String {
    if found != nil { return foundLocation }
    guard let current = remoteFiles.remote else { return "" }
    if let archive = remoteFiles.archive {
      return "\(current.host):\(PathContext.posix.join(archive.path, remoteFiles.archiveDir))"
    }
    return "\(current.host):\(remoteFiles.dir)"
  }

  var remoteFolderKey: String {
    guard remoteFiles.remote != nil else { return "" }
    if found != nil { return "find:" }
    if let archive = remoteFiles.archive { return "\(PathContext.posix.join(archive.path, remoteFiles.archiveDir))/" }
    return remoteFiles.dir
  }

  var remoteCanGoUp: Bool { remoteFiles.remote != nil && found == nil && (inArchive || dir != "/") }

  func remoteThumbnail(_ entry: Entry, _ kind: PreviewKind) async -> NSImage? {
    guard kind == .image, let current = remoteFiles.remote else { return nil }
    return (try? await current.run("cat -- \(shQuote(pathOf(entry)))")).flatMap(makeThumbnail)
  }

  func checkRemoteWritable() async -> Bool {
    if inArchive {
      app.showStatus(tr("ssh_pane.read_only_archive"))
      return false
    }
    return true
  }

  func reloadRemoteArchiveIfNeeded() async {
    if let archive = remoteFiles.archive {
      do { remoteFiles.archive = try await RemoteArchive.open(archive.ssh, archive.path) }
      catch { await app.showError(error) }
    }
  }

  func fetchRemoteEntries(_ current: any RemoteShell) async throws -> [Entry] {
    if found != nil { return try await fetchFound() }
    if let archive = remoteFiles.archive {
      return sortEntries(archiveChildren(archive.items, remoteFiles.archiveDir).map {
        Entry(name: $0.name, isDir: $0.isDir, size: $0.isDir ? nil : $0.size, modified: $0.modified, data: $0)
      })
    }
    let list = try await current.list(remoteFiles.dir)
    remoteFiles.names = Set(list.map(\.name))
    return sortEntries(list.filter { showHidden || !$0.name.hasPrefix(".") }.map { e in
      Entry(
        name: e.name, isDir: e.isDir, size: e.size, modified: e.modified,
        executable: !e.isDir && (e.mode ?? 0) & 0x49 != 0, mode: e.mode, isLink: e.isLink, data: e
      )
    })
  }

  func remoteOwnership(of entry: Entry) -> Ownership? {
    guard let e = entry.data as? RemoteEntry, let owner = e.owner, let group = e.group, let permissions = e.permissions else { return nil }
    let link = e.linkTarget.map { $0.hasPrefix("/") ? $0 : PathContext.posix.normalize(PathContext.posix.join(remoteFiles.dir, $0)) }
    return Ownership(owner, group, permissions, linkTarget: link)
  }

  func makeRemoteClip(_ targets: [Mark], move: Bool) -> Clip? {
    remoteFiles.remote.map { SshClip($0, targets.map(pathOfMark), move: move) }
  }

  func goToRemote(_ target: String, focus: String? = nil) async throws {
    guard let current = remoteFiles.remote else { return }
    remoteFiles.dir = try await current.directory(PathContext.posix.normalize(target))
    remoteFiles.closeArchive()
    resetCursor()
    await load(focus: focus)
  }

  func performRemoteGoToDir(_ path: String, focus: String? = nil) async {
    do { try await goToRemote(path, focus: focus) }
    catch { await app.showError(error) }
  }

  func editRemoteFile(_ path: String) async {
    guard let current = remoteFiles.remote else { return }
    do {
      _ = await runInTerminal(
        app, "\(current.host):\(path)", current.executionPath,
        try current.interactiveArgs(remoteFiles.dir, file: path), waitAfterExit: { _ in false }
      )
    } catch { await app.showError(error) }
    await load()
  }

  func openRemoteEntry(_ entry: Entry) async {
    do {
      if let folder = leaveFoundForFolder(entry) { try await goToRemote(folder); return }
      if found != nil {
        if previewKindOf(entry.name) != nil { try await openRemoteDownloaded(entry) } else { await editFile(pathOf(entry)) }
        return
      }
      switch entry.data {
      case let item as ArchiveItem where item.isDir:
        remoteFiles.archiveDir = item.path
        resetCursor()
        await load()
      case let item as ArchiveItem:
        try await viewRemoteArchiveFile(item)
      case let remote as RemoteEntry where remote.isDir:
        try await goToRemote(pathOf(entry))
      case is RemoteEntry where isBrowsableArchive(entry.name):
        let path = pathOf(entry)
        remoteFiles.archive = try await app.withProgress(tr("ssh_pane.opening_archive", ["name": entry.name])) {
          try await RemoteArchive.open(remoteFiles.remote!, path)
        }
        remoteFiles.archiveDir = ""
        resetCursor()
        await load()
      case is RemoteEntry where previewKindOf(entry.name) != nil:
        try await openRemoteDownloaded(entry)
      case is RemoteEntry:
        await editFile(pathOf(entry))
      default: break
      }
    } catch { await app.showError(error) }
  }

  private func openRemoteDownloaded(_ entry: Entry) async throws {
    guard let current = remoteFiles.remote else { return }
    let temp = try await createOpenTemp()
    let local = p.join(temp, entry.name)
    var stop: (() -> Void)?
    do {
      try await app.withUpdatingProgress(tr("ssh_pane.downloading", ["name": entry.name]), onEscape: { stop?() }) { _ in
        try await current.download(pathOf(entry), to: local) { stop = $0 }
      }
    } catch {
      try? FileManager.default.removeItem(atPath: temp)
      if error is CancellationError {
        app.showStatus(tr("ssh_pane.download_cancelled", ["name": entry.name]))
        return
      }
      throw error
    }
    try await openFile(local)
  }

  private func viewRemoteArchiveFile(_ item: ArchiveItem) async throws {
    guard let archive = remoteFiles.archive else { return }
    let current = archive.ssh
    let temp = String(decoding: try await current.run("mktemp -d /tmp/fm-ee2e-view.XXXXXX"), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    defer { Task { try? await current.remove([temp]) } }
    let path = try await app.withProgress(tr("ssh_pane.extracting", ["name": item.name])) { try await archive.extract(item, temp) }
    _ = await runInTerminal(
      app, "\(current.host):\(PathContext.posix.join(archive.path, item.path))",
      current.executionPath, try current.interactiveArgs(temp, file: path), waitAfterExit: { _ in false }
    )
  }

  func remoteUp() async {
    if let archive = remoteFiles.archive {
      if !remoteFiles.archiveDir.isEmpty {
        let previous = remoteFiles.archiveDir
        let parent = PathContext.posix.dirname(previous)
        remoteFiles.archiveDir = parent == "." ? "" : parent
        resetCursor()
        await load(focus: PathContext.posix.basename(previous))
      } else {
        remoteFiles.closeArchive()
        resetCursor()
        await load(focus: PathContext.posix.basename(archive.path))
      }
      return
    }
    if canGoUp {
      await goToDir(PathContext.posix.dirname(remoteFiles.dir), focus: PathContext.posix.basename(remoteFiles.dir))
    }
  }

  func bindRemoteFileKeys(_ map: inout KeyMap, in workspace: Workspace) {
    bindPathCommon(&map, in: workspace)
    map.bind(.enter, command: EnterCommand())
    map.bind(.char("l"), command: ReloadCommand(), label: "reLoad")
    map.bind(.char("a"), .function(1), command: SshChmod(), label: "Attr", highlight: "A")
    map.bind(.char("d"), .function(4), .delete, command: SshDelete(), label: "Delete", highlight: "D")
    map.bind(.char("t"), .function(5), command: SshTouch(), label: "Touch", highlight: "T")
    map.bind(.char("k"), .function(6), command: SshMkdir(), label: "Mkdir", highlight: "K")
    map.bind(.char("r"), .function(7), command: SshRename(), label: "Rename", highlight: "R")
    map.bind(.char("e"), .function(8), command: PathEdit(), label: "Edit", highlight: "E")
    map.bind(.char("f"), .function(9), command: RemoteFind(), label: "Find", highlight: "F")
    map.bind(.char("p"), command: SshPaste())
    map.bind(.char("z"), .function(1, shift: true), command: SshCompress(), label: "Zip", highlight: "Z")
    map.bind(.char("u"), .function(2, shift: true), command: SshExtract(), label: "Unzip", highlight: "U")
    map.bind(.char("~"), command: SshGoHome())
    map.bind(.ctrl("l"), .function(5, shift: true), command: SshGoToPath(), label: "Location")
    map.bind(.char("o"), command: SshDisconnect(), label: "clOse", available: { ($0 as? RemotePane)?.ssh != nil })
    map.bindShell(SshShell(), in: workspace)
  }
}

// MARK: - SSH ペイン（LeftSshPane / RightSshPane）

struct SshHost {
  init(_ host: String) { self.host = host }
  let host: String
}

final class SshBrowser {
  var via: Ssh?
  var waiting = false
  var socketDir: String?
  var message: [String]?
  var beforeDisconnect: ((any RemoteShell) async -> Void)?
}

protocol SshPane: RemotePane {
  var sshState: SshBrowser { get }
}

extension SshPane {
  var sshConnection: Ssh? { ssh as? Ssh }
  var via: Ssh? { sshState.via }

  var beforeDisconnect: ((any RemoteShell) async -> Void)? {
    get { sshState.beforeDisconnect }
    set { sshState.beforeDisconnect = newValue }
  }

  var sshTitle: String {
    switch (ssh, sshState.via) {
    case (nil, nil): "SSH"
    case (nil, let via?): "SSH \(via.host) →"
    case (let current?, nil): "SSH \(current.host)"
    case (let current?, let via?): "SSH \(via.host) → \(current.host)"
    }
  }

  var sshLocation: String {
    if ssh != nil { return remoteLocation }
    if !(sshState.message?.isEmpty ?? true) || sshState.waiting { return "" }
    return sshState.via.map { "\($0.host):~/.ssh/config" } ?? "~/.ssh/config"
  }

  func performSshFetch() async throws -> [Entry] {
    let current = ssh
    if current == nil && sshState.waiting {
      sshState.message = [tr("ssh_pane.placeholder.choose_host")]
      return []
    }
    if current == nil, let via = sshState.via {
      let hosts = try await readRemoteSshHosts(via)
      sshState.message = hosts == nil ? [tr("ssh_pane.placeholder.no_remote_config", ["host": via.host])] : (hosts!.isEmpty ? [] : nil)
      return (hosts ?? []).map { Entry(name: $0, isDir: false, data: SshHost($0)) }
    }
    guard let current else {
      let config = p.join(homeDir, ".ssh", "config")
      let hosts = try await readSshHosts(config)
      sshState.message = !FileManager.default.fileExists(atPath: config) ? [tr("ssh_pane.placeholder.no_config")] : (hosts.isEmpty ? [] : nil)
      return hosts.map { Entry(name: $0, isDir: false, data: SshHost($0)) }
    }
    if !((try? await current.alive()) ?? false) {
      forgetRemoteConnection()
      Task { await app.showError(tr("ssh_pane.disconnected", ["host": current.host])) }
      return try await performSshFetch()
    }
    sshState.message = nil
    return try await fetchRemoteEntries(current)
  }

  func performSshOpen(_ entry: Entry) async {
    if let host = entry.data as? SshHost {
      do { try await connect(host.host) } catch { await app.showError(error) }
      return
    }
    await openRemoteEntry(entry)
  }

  func connect(_ host: String) async throws {
    await disconnect(reload: false)
    let via = sshState.via
    let controlPath: String
    if let via {
      let remoteTemp = String(decoding: try await via.run("mktemp -d /tmp/fm-ee2e-ssh.XXXXXX"), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      controlPath = PathContext.posix.join(remoteTemp, "master")
    } else {
      if sshState.socketDir == nil {
        var template = Array("/tmp/fm-ee2e-ssh.XXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else {
          throw AppError(tr("ssh_pane.cannot_make_temp", ["reason": String(cString: strerror(errno))]))
        }
        sshState.socketDir = String(cString: template)
      }
      controlPath = p.join(sshState.socketDir!, "master")
    }
    let next = Ssh(host, controlPath, via: via)
    let quiet: Bool
    do {
      quiet = try await app.withProgress(tr("ssh_pane.connecting")) { try await next.connectWithoutPrompt() }
    } catch is CancellationError {
      await closeSshConnection(next)
      await load(focus: host)
      throw CancellationError()
    } catch {
      quiet = false
    }
    let code: Int
    if quiet {
      code = 0
    } else {
      let (executable, args) = try next.connectCommand()
      code = await runInTerminal(app, "$ ssh \(next.host)", executable, args, waitAfterExit: { $0 != 0 })
    }
    guard code == 0 else {
      await closeSshConnection(next)
      await load(focus: host)
      return
    }
    ssh = next
    do {
      try await goToRemote(try await app.withProgress(tr("ssh_pane.connecting")) { try await next.home() })
    } catch {
      await disconnect(reload: true)
      throw error
    }
  }

  private func closeSshConnection(_ connection: any RemoteShell) async {
    try? await connection.close()
    if let sshConn = connection as? Ssh, let via = sshConn.via {
      _ = try? await via.run("rm -rf -- \(shQuote(PathContext.posix.dirname(sshConn.controlPath)))")
    }
  }

  func disconnect(reload: Bool) async {
    let current = ssh
    if let current { await sshState.beforeDisconnect?(current) }
    forgetRemoteConnection()
    if let current { await closeSshConnection(current) }
    resetCursor()
    if reload { await load(focus: current?.host) }
  }

  func follow(_ via: Ssh?, waiting: Bool) async {
    guard via !== sshState.via || waiting != sshState.waiting else { return }
    sshState.via = via
    sshState.waiting = waiting
    await disconnect(reload: true)
  }

  func dispose() async {
    await disconnect(reload: false)
    if let socketDir = sshState.socketDir { try? FileManager.default.removeItem(atPath: socketDir) }
  }

  func drawSshRow(_ screen: Screen, _ entry: Entry, _ x: Int, _ y: Int, _ width: Int, _ style: Style, marked: Bool) {
    if entry.data is SshHost {
      screen.text(x + 1, y, entry.name, style.copyWith(fg: accent), maxWidth: width - 2)
    } else {
      drawFoundOrStandardRow(screen, entry, x, y, width, style, marked: marked)
    }
  }

  fileprivate func bindDisconnectedHostKeys(_ map: inout KeyMap, in workspace: Workspace) {
    map.clear()
    bindCursorMovement(&map)
    bindSideNavigation(&map, in: workspace)
    map.bind(.char("h"), .char("?"), command: BlockCommand("Help") { c in await c.workspace.showHelp() }, label: "Help")
    map.bind(.enter, command: EnterCommand())
    map.bind(.char("l"), command: ReloadCommand(), label: "reLoad")
  }
}

final class LeftSshPane: LeftPane, SshPane {
  let pathState = PathBrowserState()
  let remoteFiles = RemoteFileBrowser()
  let sshState = SshBrowser()

  override var followerSshJumpHost: Ssh? { sshConnection }
  override var followerRemoteDir: (remote: any RemoteShell, dir: String)? { ssh.map { ($0, dir) } }
  override var followerWaitingNoticeKey: String? { ssh == nil ? "main_view.choose_left_ssh" : nil }

  override func buildKeyMap(_ map: inout KeyMap, in workspace: Workspace) {
    if ssh != nil && found != nil { buildFoundKeyMap(&map); return }
    guard ssh != nil else { bindDisconnectedHostKeys(&map, in: workspace); return }
    super.buildKeyMap(&map, in: workspace)
    bindRemoteFileKeys(&map, in: workspace)
  }
}

final class RightSshPane: RightPane, SshPane {
  let pathState = PathBrowserState()
  let remoteFiles = RemoteFileBrowser()
  let sshState = SshBrowser()

  override func onLeftChanged(_ left: LeftPane) async {
    if left is LeftTransfersPane { return }
    if left is LeftSshPane {
      let jump = left.followerSshJumpHost
      await follow(jump, waiting: jump == nil)
    } else {
      await follow(nil, waiting: false)
    }
  }

  override func onLeftDisconnecting(_ shell: any RemoteShell) async {
    if let jump = shell as? Ssh, sshConnection?.via === jump {
      await follow(nil, waiting: true)
    }
  }

  override func commandFromLeft(_ left: LeftPane, in workspace: Workspace) -> Command? {
    switch left {
    case is LeftLocalPane: LocalScp()
    case is LeftSshPane: via == nil ? nil : LeftSshScp()
    default: nil
    }
  }

  override func commandOnRight(with left: LeftPane, in workspace: Workspace) -> Command? {
    guard ssh != nil else { return nil }
    return switch left {
    case is LeftLocalPane: SshScp()
    case is LeftSshPane: via == nil ? nil : RightSshScp()
    default: nil
    }
  }

  override func buildKeyMap(_ map: inout KeyMap, in workspace: Workspace) {
    if ssh != nil && found != nil { buildFoundKeyMap(&map); return }
    guard ssh != nil else { bindDisconnectedHostKeys(&map, in: workspace); return }
    super.buildKeyMap(&map, in: workspace)
    bindRemoteFileKeys(&map, in: workspace)
  }
}

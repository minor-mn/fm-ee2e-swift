import Foundation

/// FD風の2画面。左はローカル・SSH・Container（Shift+Tab で切り替える）、
/// 右はローカル・SSH・git status・Container・iCloud Drive・Google Drive・UML（Tab で切り替える）。
/// すべてのペインは 基底ペイン(Pane) → 左右ペイン(LeftPane / RightPane) → 個別ペイン の階層に属し、
/// キー割り当て・F1〜F12 バー・左ペイン追従はそれぞれの階層が担う。
final class MainView: View, Workspace {
  init(_ app: App, config: AppConfig = AppConfig(), containerClient: ContainerClient = ContainerClient()) {
    self.app = app
    self.config = config
    local = LeftLocalPane(app)
    localRight = RightLocalPane(app)
    icloud = ICloudPane(app)
    drive = DrivePane(app)
    ssh = RightSshPane(app)
    sshLeft = LeftSshPane(app)
    container = RightContainerPane(app, client: containerClient)
    containerLeft = LeftContainerPane(app, client: containerClient)
    noTab = NoTabPane(app, ["main_view.no_tab.title", "main_view.no_tab.hint"])
    gitChecking = NoTabPane(app, ["main_view.git_checking"])
    umlPane = UmlPane(app)
    leftMode = config.leftTabs[0]
    rightMode = Self.startMode(config, umlAvailable: leftMode == .local && hasUmlDirectory(local.dir))
    preview = PreviewOverlay(app)
    transfers.onChange = { [unowned self] in
      leftTransfersPane?.needsRefresh = true
      rightTransfersPane?.needsRefresh = true
      app.requestRender()
    }
    transfers.onJobFinished = { [unowned self] job in transferFinished(job) }
    container.localDirectory = { [unowned self] in local.dir }
    containerLeft.localDirectory = { [unowned self] in localRight.dir }
    container.reloadLocal = { [unowned self] in await local.reload() }
    containerLeft.reloadLocal = { [unowned self] in await localRight.reload() }
    sshLeft.beforeDisconnect = { [unowned self] connection in
      await ssh.onLeftDisconnecting(connection)
    }
    locateConverters()
    Task { await local.load() }
    if leftMode == .ssh { Task { await sshLeft.load() } }
    if leftMode == .container { Task { await containerLeft.load() } }
    let (driveChecked, gitFound) = startTabs(config.rightTabs)
    Task { await chooseStartRight(driveChecked, gitFound) }
  }

  @discardableResult
  private func startTabs(_ modes: [RightMode]) -> (Task<Void, Never>, Task<Void, Never>) {
    let driveChecked = Task { if modes.contains(.drive) { await drive.check() } }
    if modes.contains(.ssh) { Task { await ssh.load() } }
    if modes.contains(.icloud) { Task { await icloud.check() } }
    if modes.contains(.local) { Task { await localRight.load() } }
    if modes.contains(.container), rightMode == .container { Task { await container.load() } }
    let gitFound = Task {
      if modes.contains(.git) && gitPane == nil {
        let found = (try? await Git.locate()) ?? nil
        gitPane = GitPane(app, found)
        app.requestRender()
      }
    }
    return (driveChecked, gitFound)
  }

  func apply(_ next: AppConfig) {
    let added = next.rightTabs.filter { !config.rightTabs.contains($0) }
    config = next
    if !next.leftTabs.contains(leftMode) {
      leftMode = next.leftTabs[0]
      if leftMode == .ssh && sshLeft.entries.isEmpty && !sshLeft.loading { Task { await sshLeft.load() } }
      if leftMode == .container { Task { await containerLeft.load() } }
    }
    startTabs(added)
    notifyLeftChanged()
    app.requestRender()
  }

  private(set) var config: AppConfig

  private func uses(_ mode: RightMode) -> Bool { config.rightTabs.contains(mode) }

  /// UML ペインを出せる状態か（左ペインがローカルで、対象ディレクトリまたはリポジトリに .uml がある）。
  var umlAvailable: Bool {
    leftMode == .local && !leftTransfers && hasUmlDirectory(local.dir)
  }

  private var rightModes: [RightMode] {
    umlAvailable ? config.rightTabs : config.rightTabs.filter { $0 != .uml }
  }

  /// UML ペイン表示中に .uml が無くなったときの遷移先（設定上の次のペイン、無ければ番号が最も若いペイン）。
  private func nextModeAfterUml() -> RightMode? {
    let available = config.rightTabs.filter { $0 != .uml }
    guard !available.isEmpty else { return nil }
    if let idx = config.rightTabs.firstIndex(of: .uml),
      let next = config.rightTabs[(idx + 1)...].first(where: { $0 != .uml })
    {
      return next
    }
    return available.first
  }

  /// 現在選択中の右タブが出せない状態になっていたら適切なタブへ切り替える。
  func syncRightMode() {
    guard !rightTransfers else { return }
    let modes = rightModes
    guard !modes.contains(rightMode) else { return }
    if rightMode == .uml, let next = nextModeAfterUml() {
      rightMode = next
    } else if let fallback = modes.contains(.local) ? RightMode.local : modes.first {
      rightMode = fallback
    }
    if rightMode == .container {
      Task { await container.load() }
    }
  }

  private static func startMode(_ config: AppConfig, umlAvailable: Bool) -> RightMode {
    let modes = umlAvailable ? config.rightTabs : config.rightTabs.filter { $0 != .uml }
    return modes.contains(.local) ? .local : modes.first ?? .local
  }

  private func chooseStartRight(_ driveChecked: Task<Void, Never>, _ gitFound: Task<Void, Never>) async {
    await driveChecked.value
    await gitFound.value
    if rightChosen {
      return
    }
    let unusable = drive.state == .notInstalled || (drive.state == .ready && drive.error != nil)
    let localGitFound = gitPane?.localGit != nil
    if rightMode == .drive && unusable && localGitFound {
      rightMode = .git
    } else if rightMode == .git && !localGitFound {
      rightMode = rightModes.first { $0 != .git } ?? rightMode
    }
    await right.onLeftChanged(left)
    if uses(.ssh), right !== ssh {
      await ssh.onLeftChanged(left)
    }
    app.requestRender()
  }

  /// 左ペインの状態変化を、現在表示中の右ペイン（および裏で待機しうる右 SSH ペイン）へ通知する。
  func notifyLeftChanged() {
    syncRightMode()
    let currentLeft = left
    let currentRight = right
    Task { await currentRight.onLeftChanged(currentLeft) }
    if uses(.ssh), currentRight !== ssh {
      Task { await ssh.onLeftChanged(currentLeft) }
    }
  }

  private var rightChosen = false

  let app: App
  let local: LeftLocalPane
  let localRight: RightLocalPane
  let icloud: ICloudPane
  let drive: DrivePane
  let ssh: RightSshPane
  let sshLeft: LeftSshPane
  let container: RightContainerPane
  let containerLeft: LeftContainerPane
  var rightActive = false

  var gitPane: GitPane?
  var leftMode = LeftMode.local
  var rightMode: RightMode

  private let noTab: NoTabPane
  private let gitChecking: NoTabPane
  let umlPane: UmlPane

  // ---- 転送タブ ----

  let transfers = Transfers()
  private var transfersBrowser: TransfersBrowser?
  private(set) var leftTransfersPane: LeftTransfersPane?
  private(set) var rightTransfersPane: RightTransfersPane?
  private var leftTransfers = false
  private var rightTransfers = false

  private var transfersInCycle: Bool { transfersBrowser != nil && !transfers.jobs.isEmpty }
  private var transferToLeft: [ObjectIdentifier: Bool] = [:]
  private var blinkTimer: PeriodicTimer?
  private var blinkOn = false

  private func ensureTransfersPanes() {
    if transfersBrowser == nil {
      let browser = TransfersBrowser(transfers)
      transfersBrowser = browser
      leftTransfersPane = LeftTransfersPane(app, browser)
      rightTransfersPane = RightTransfersPane(app, browser)
    }
  }

  func startTransfer(_ job: TransferJob, to destination: Pane) {
    ensureTransfersPanes()
    let toLeft = left === destination
    transfers.add(job)
    let ids = Set(transfers.jobs.map(ObjectIdentifier.init))
    transferToLeft = transferToLeft.filter { ids.contains($0.key) }
    transferToLeft[ObjectIdentifier(job)] = toLeft
    startBlink()
    Task { [weak self] in
      await delay(milliseconds: 3000)
      guard let self, !job.finished else { return }
      if toLeft {
        leftTransfers = true
      } else {
        rightTransfers = true
      }
      app.requestRender()
    }
    app.requestRender()
  }

  private func startBlink() {
    if blinkTimer != nil {
      return
    }
    blinkOn = true
    blinkTimer = PeriodicTimer(milliseconds: 500) { [weak self] in
      guard let self else { return }
      if transfers.busy {
        blinkOn.toggle()
      } else {
        blinkTimer?.cancel()
        blinkTimer = nil
        blinkOn = false
      }
      app.requestRender()
    }
  }

  private var transferArrow: String? {
    guard blinkTimer != nil, let job = transfers.running?.job ?? transfers.jobs.last(where: { !$0.finished }) else { return nil }
    return transferToLeft[ObjectIdentifier(job)] == true ? "←" : "→"
  }

  func leaveTransfers() {
    if rightActive {
      rightTransfers = false
      notifyLeftChanged()
    } else {
      leftTransfers = false
    }
    app.requestRender()
  }

  private func transferFinished(_ job: TransferJob) {
    let failed = job.failedCount
    if failed > 0 {
      app.showStatus(tr("transfers.failed_status", ["count": failed]))
    } else if job.doneCount == job.items.count {
      app.showStatus(tr("transfers.done_status", ["title": job.title]))
    } else {
      app.showStatus(tr("transfers.cancelled_status", ["title": job.title]))
    }
  }

  private var transferLine: String? {
    guard let (job, item) = transfers.running else { return nil }
    let index = (job.items.firstIndex { $0 === item } ?? 0) + 1
    let waiting = transfers.jobs.filter { $0 !== job && !$0.finished }.count
    let line = tr("transfers.progress", ["title": job.title, "index": index, "total": job.items.count, "name": item.name])
    return waiting > 0 ? line + tr("transfers.progress_waiting", ["count": waiting]) : line
  }

  var clip: Clip?
  private var busy = false
  private let preview: PreviewOverlay

  var left: LeftPane {
    if leftTransfers, let leftTransfersPane {
      return leftTransfersPane
    }
    return switch leftMode {
    case .local: local
    case .ssh: sshLeft
    case .container: containerLeft
    }
  }

  var right: RightPane {
    if rightTransfers, let rightTransfersPane {
      return rightTransfersPane
    }
    if !rightModes.contains(rightMode) {
      return noTab
    }
    return switch rightMode {
    case .git: gitPane ?? gitChecking
    case .ssh: ssh
    case .container: container
    case .drive: drive
    case .icloud: icloud
    case .local: localRight
    case .uml: umlPane
    }
  }

  var active: Pane { rightActive ? right : left }

  private var panes: [Pane] {
    [local, sshLeft, containerLeft, drive]
      + (gitPane.map { [$0] } ?? [])
      + [ssh, container, icloud, localRight, umlPane]
      + (leftTransfersPane.map { [$0] } ?? [])
      + (rightTransfersPane.map { [$0] } ?? [])
  }

  // ---- 描画 ----

  func draw(_ screen: Screen) {
    let w = screen.width
    let h = screen.height
    if w < 40 || h < 15 {
      screen.text(0, 0, tr("main_view.terminal_too_small"), Style(fg: Palette.error))
      return
    }
    screen.layer(0, 0, w, 4, theme: .window, framed: true, fill: Theme.active.colors.header, dragsWindow: true) { s in
      drawHeader(s)
      drawUsage(s, 1, active)
      drawOwnership(s, 2, active)
    }
    let leftWidth = paneColumns(w, left: true).width
    let paneHeight = h - 8
    app.activeTheme = active.themeKey
    let target = previewTarget()
    let dim = Appearance.current.inactiveDim
    screen.layer(0, 4, leftWidth, paneHeight, theme: left.themeKey, framed: true, dim: rightActive && target == nil ? dim : 0) { s in
      left.draw(s, 0, 0, s.width, s.height, focused: !rightActive, accentBorder: !rightActive)
      setFileDrop(s, left)
      if rightActive, let (source, entry, kind) = target {
        preview.draw(s, source, entry, kind, 0, 0, s.width, s.height)
        s.clearFileTargets()
      }
    }
    screen.layer(leftWidth, 4, w - leftWidth, paneHeight, theme: right.themeKey, framed: true, dim: !rightActive && target == nil ? dim : 0) { s in
      right.draw(s, 0, 0, s.width, s.height, focused: rightActive, accentBorder: rightActive)
      setFileDrop(s, right)
      if !rightActive, let (source, entry, kind) = target {
        preview.draw(s, source, entry, kind, 0, 0, s.width, s.height)
        s.clearFileTargets()
      }
    }
    if let marked = panes.first(where: { !$0.marks.isEmpty }) {
      drawMarks(screen, h - 4, marked, marked is LeftPane ? tr("main_view.side.left") : tr("main_view.side.right"))
    }
    drawInfo(screen, h - 3)
    if let line = transferLine {
      screen.text(1, h - 2, truncate(line, max(0, w * 2 / 3)), Style(fg: Palette.lime))
    }
    if let arrow = transferArrow, blinkOn {
      screen.text(w - 1 - textWidth(arrow), h - 2, arrow, Style(fg: Palette.lime, bold: true))
    }
    drawFunctionKeyBar(screen, h - 1)
  }

  private func setFileDrop(_ s: Screen, _ pane: Pane) {
    guard !app.hasModal, pane.dragsFiles, let pane = pane as? LocalPane else {
      return
    }
    s.fileDrop = { [weak self] paths in await self?.dropFiles(paths, pane) }
  }

  private func dropFiles(_ paths: [String], _ pane: LocalPane) async {
    let c = CommandContext(self, pane, [])
    do {
      let focus = try await pasteLocalPaths(c, paths, move: false)
      await pane.load(focus: focus)
    } catch {
      await app.showError(error)
    }
  }

  private func previewTarget() -> (Pane, Entry, PreviewKind)? {
    if active is TransfersPane {
      return nil
    }
    let source: Pane?
    if rightActive {
      switch rightMode {
      case .local: source = localRight
      case .icloud: source = icloud
      case .ssh: source = ssh
      case .container: source = container
      case .drive: source = drive
      default: source = nil
      }
    } else {
      source = leftMode == .ssh ? sshLeft : leftMode == .container ? containerLeft : ([.ssh, .container].contains(rightMode) ? nil : local)
    }
    guard let source, let (entry, kind) = preview.target(source) else {
      return nil
    }
    return (source, entry, kind)
  }

  var previewOn: Bool {
    get { preview.on }
    set { preview.on = newValue }
  }

  var canSwitchLeftTab: Bool {
    config.leftTabs.count > 1 || transfersInCycle || leftTransfers
  }

  func focusSide(right: Bool) {
    rightActive = right
  }

  func showHelp() async {
    await app.showMessage(tr("main_view.help.title"), Self.helpText, maxWidth: 82)
  }

  private func drawInfo(_ screen: Screen, _ y: Int) {
    let pane = active
    let map = pane.keyMap(in: self)
    let hidden = (pane as? PathPane)?.showHidden ?? local.showHidden
    var candidates: [(Key, String, String)] = [
      (.char("h"), "H", "Help"),
      (.char("l"), "L", "reLoad"),
      (.char("s"), "S", "Shell"),
      (.char("."), ".", "Hidden [\(hidden ? "on" : "off")]"),
      (.char(" "), "Space", tr("main_view.keys.mark")),
      (.char("o"), "O", "clOse"),
    ]
    if let label = pane.escapeLabel {
      candidates.insert((.escape, "Esc", label), at: 0)
    }
    let hints = candidates.filter { map.canPress($0.0, in: pane) }.map { ($0.1, map.label(for: $0.0, in: pane, fallback: $0.2)) }
    drawKeyHints(screen, y, hints, note: clip.map {
      tr("main_view.clip.note", ["action": $0.move ? tr("main_view.clip.move") : tr("main_view.clip.copy"), "count": $0.length])
    })
  }

  private func drawFunctionKeyBar(_ screen: Screen, _ y: Int) {
    screen.fill(0, y, screen.width, 1, Style())
    let pane = active
    let map = pane.keyMap(in: self)
    let shifted = app.host.shiftHeld && !app.hasModal
    drawFunctionKeys(screen, y, map.functionKeySlots(in: pane, shifted: shifted))
  }

  // ---- キー ----

  func handleKey(_ key: Key) {
    if busy {
      return
    }
    let pane = active
    let map = pane.keyMap(in: self)
    if let binding = map.resolve(key, in: pane) {
      switch binding.kind {
      case let .command(command):
        run { await runCommand(command, self) }
      case let .immediate(action):
        action(pane, self)
      }
      return
    }
    if key.shift && key.name.hasPrefix("f") && Int(key.name.dropFirst()) != nil {
      return
    }
    if key.normalized == .escape {
      clip = nil
    }
  }

  func switchRightTab() {
    let cycle: [RightMode?] = rightModes.map { $0 } + (transfersInCycle ? [nil] : [])
    if cycle.isEmpty {
      if rightTransfers {
        rightTransfers = false
        app.requestRender()
      }
      return
    }
    rightChosen = true
    let index = rightTransfers ? cycle.count - 1 : (cycle.firstIndex { $0 == rightMode } ?? -1)
    if let next = cycle[cycled(index, by: 1, in: cycle.count)] {
      rightTransfers = false
      rightMode = next
    } else {
      ensureTransfersPanes()
      rightTransfers = true
    }
    notifyLeftChanged()
    if rightMode == .container && !rightTransfers {
      run { await self.container.load() }
    }
    app.requestRender()
  }

  func switchLeftTab() {
    let cycle: [LeftMode?] = config.leftTabs.map { $0 } + (transfersInCycle ? [nil] : [])
    guard cycle.count > 1 || leftTransfers else { return }
    let index = leftTransfers ? cycle.count - 1 : (cycle.firstIndex { $0 == leftMode } ?? 0)
    guard let next = cycle[cycled(index, by: 1, in: cycle.count)] else {
      ensureTransfersPanes()
      leftTransfers = true
      app.requestRender()
      return
    }
    leftTransfers = false
    leftMode = next
    if leftMode == .ssh && sshLeft.entries.isEmpty && !sshLeft.loading {
      Task { await sshLeft.load() }
    }
    if leftMode == .container {
      run { await self.containerLeft.load() }
    }
    notifyLeftChanged()
    app.requestRender()
  }

  private func run(_ action: @escaping () async -> Void) {
    busy = true
    Task {
      await action()
      if leftMode == .container {
        await containerLeft.refreshContext()
      }
      busy = false
      notifyLeftChanged()
      app.requestRender()
    }
  }

  // ---- 操作 ----

  func clearOtherMarks(_ pane: Pane) {
    if pane.marks.isEmpty {
      return
    }
    for other in panes where other !== pane {
      other.marks.clear()
    }
  }

  func setClip(move: Bool) {
    let pane = active
    if pane.readOnly {
      run { _ = await pane.checkWritable() }
      return
    }
    let targets = pane.targetsFor()
    if !pane.ready || targets.isEmpty {
      return
    }
    guard let next = pane.makeClip(targets, move: move) else {
      return
    }
    clip = next
    pane.marks.clear()
  }

  func openFromUml(_ path: String) -> String? {
    guard config.leftTabs.contains(.local) else {
      return tr("uml_window.no_local_tab")
    }
    if let editor = app.topModal as? TerminalModal, editor.isEditor, app.modalCount == 1 {
      Task {
        await editor.hangUp()
        for _ in 0..<50 where busy || app.hasModal {
          await delay(milliseconds: 50)
        }
        if busy || app.hasModal {
          app.showStatus(tr("uml_window.main_busy"))
          return
        }
        openNow(path)
      }
      return nil
    }
    if busy || app.hasModal {
      return tr("uml_window.main_busy")
    }
    openNow(path)
    return nil
  }

  private func openNow(_ path: String) {
    app.host.activateWindow()
    leftTransfers = false
    leftMode = .local
    rightActive = false
    var isDir: ObjCBool = false
    FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
    run {
      if isDir.boolValue {
        await self.local.goToDir(path)
      } else {
        await self.local.goToDir(p.dirname(path), focus: p.basename(path))
        await self.local.editFile(path)
      }
    }
  }

  func reloadAll() async {
    async let leftLoaded: Void = left.load()
    async let driveLoaded: Void = drive.load()
    _ = await (leftLoaded, driveLoaded)
  }

  func previewsMarkdown(_ pane: Pane, _ entry: Entry) -> Bool {
    guard let (source, shown, kind) = previewTarget() else {
      return false
    }
    return source === pane && kind == .markdown && shown.name == entry.name
  }

  private static var helpText: String { tr("main_view.help.text") }

  private var quitting = false

  func quit() async {
    if quitting {
      return
    }
    quitting = true
    await drive.stopDriveApp()
    await ssh.dispose()
    await sshLeft.dispose()
    app.quit()
  }
}

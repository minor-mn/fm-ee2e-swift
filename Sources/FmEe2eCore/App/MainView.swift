import Foundation

/// FD風の2画面。左はローカル・SSH・Container（Shift+Tab で切り替える）、
/// 右はローカル・SSH・git status・Container・iCloud Drive・Google Drive（Tab で切り替える）。
/// 左右の窓に出すタブと順番は設定ファイル（[AppConfig] の left_tabs・right_tabs）で選び、0 のタブは使わない（確かめもしない）。
final class MainView: View, Workspace {
  init(_ app: App, config: AppConfig = AppConfig(), containerClient: ContainerClient = ContainerClient()) {
    self.app = app
    self.config = config
    local = LocalPane(app)
    localRight = RightLocalPane(app)
    icloud = ICloudPane(app)
    drive = DrivePane(app)
    ssh = SshPane(app)
    sshLeft = SshPane(app)
    container = ContainerPane(app, client: containerClient)
    containerLeft = ContainerPane(app, client: containerClient)
    noTab = NoTabPane(app, ["main_view.no_tab.title", "main_view.no_tab.hint"])
    gitChecking = NoTabPane(app, ["main_view.git_checking"])
    umlPane = UmlPane(app)
    rightMode = Self.startMode(config)
    leftMode = config.leftTabs[0]
    preview = PreviewOverlay(app)
    transfers.onChange = { [unowned self] in
      transfersPane?.needsRefresh = true
      app.requestRender()
    }
    transfers.onJobFinished = { [unowned self] job in transferFinished(job) }
    container.localDirectory = { [unowned self] in local.dir }
    containerLeft.localDirectory = { [unowned self] in localRight.dir }
    container.reloadLocal = { [unowned self] in await local.reload() }
    containerLeft.reloadLocal = { [unowned self] in await localRight.reload() }
    // 左の SSH を切る（別の接続先につなぎ直すときを含む）前に、それを経由する右の SSH を切る。
    sshLeft.beforeDisconnect = { [unowned self] connection in
      if ssh.ssh?.via === connection {
        await ssh.follow(nil, waiting: leftMode == .ssh)
      }
    }
    // フォーマットの変換（F・F9）に使えるコマンドは、起動時に一度だけ探す。
    locateConverters()
    Task { await local.load() }
    if leftMode == .ssh { Task { await sshLeft.load() } }
    if leftMode == .container { Task { await containerLeft.load() } }
    let (driveChecked, gitFound) = startTabs(config.rightTabs)
    Task { await chooseStartRight(driveChecked, gitFound) }
  }

  /// 右の窓のタブ [modes] を使い始める（確かめ・読み込み）。Google Drive と git の確かめの Task を返す。
  @discardableResult
  private func startTabs(_ modes: [RightMode]) -> (Task<Void, Never>, Task<Void, Never>) {
    let driveChecked = Task { if modes.contains(.drive) { await drive.check() } }
    if modes.contains(.ssh) { Task { await ssh.load() } }
    if modes.contains(.icloud) { Task { await icloud.check() } }
    if modes.contains(.local) { Task { await localRight.load() } }
    if modes.contains(.container), rightMode == .container { Task { await container.load() } }
    let gitFound = Task {
      if modes.contains(.git) && gitPane == nil {
        // この Mac に git がなくても作る（接続先・コンテナの git は使えることがあり、あとで入れることもある）。
        let found = (try? await Git.locate()) ?? nil
        gitPane = GitPane(app, found)
        app.requestRender()
      }
    }
    return (driveChecked, gitFound)
  }

  /// 読み直した設定ファイル [next] を反映する。新しく使うタブは使い始め、右の窓のタブが使えなくなっていれば切り替える。
  func apply(_ next: AppConfig) {
    let added = next.rightTabs.filter { !config.rightTabs.contains($0) }
    config = next
    if !next.leftTabs.contains(leftMode) {
      leftMode = next.leftTabs[0]
      if leftMode == .ssh && sshLeft.entries.isEmpty && !sshLeft.loading { Task { await sshLeft.load() } }
      if leftMode == .container { Task { await containerLeft.load() } }
    }
    startTabs(added)
    let modes = rightModes
    if !modes.contains(rightMode), let first = modes.first {
      rightMode = modes.contains(.local) ? .local : first
      followLeft()
    }
    app.requestRender()
  }

  /// 設定ファイルの内容。
  private(set) var config: AppConfig

  /// 右の窓に [mode] のタブを出すか（設定ファイルで true か）。
  private func uses(_ mode: RightMode) -> Bool { config.rightTabs.contains(mode) }

  /// Tab で切り替える右の窓のタブ（設定ファイルの right_tabs のとおり）。git は見つからなくても出し、その旨を出す。
  /// 左のタブにはよらない（G・F12 の転送は組み合わせごとに [transferCommand] が決め、できない組み合わせでは出さない）。
  private var rightModes: [RightMode] { config.rightTabs }

  /// 起動したときの右のタブ。ローカルが on ならローカル、off なら on のうち最初のタブ。
  private static func startMode(_ config: AppConfig) -> RightMode {
    config.rightTabs.contains(.local) ? .local : config.rightTabs.first ?? .local
  }

  /// 起動時の右の窓。ローカルが off で、最初のタブが Google Drive で、Google ドライブ for デスクトップのフォルダーがないか、
  /// 使えなかった（読み込みで失敗した）ときは Git にする。最初のタブが git で、git が見つからなければ次のタブにする。
  /// それまでに Tab で切り替えていれば、そのままにする。
  private func chooseStartRight(_ driveChecked: Task<Void, Never>, _ gitFound: Task<Void, Never>) async {
    // 使えるなら、check は最初の一覧の読み込みまで待つ。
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
    if showGit {
      await showGitPane()
    }
    if showUml {
      await showUmlPane()
    }
    app.requestRender()
  }

  /// 右の窓に Git・UML を出していれば、左の窓のフォルダーに合わせて読み直す（待たない）。
  private func followLeft() {
    if showGit {
      Task { await showGitPane() }
    }
    if showUml {
      Task { await showUmlPane() }
    }
  }

  /// UML の窓に、左の窓のフォルダーのリポジトリの図を出す。左がローカルのときだけ。
  private func showUmlPane() async {
    if leftMode == .local {
      await umlPane.show(local.dir)
    } else {
      await umlPane.showNotice([tr("uml_pane.local_only")])
    }
  }

  /// git の窓に、左の窓のフォルダーのリポジトリを出す。左が SSH・Container なら接続先（コンテナの中）のリポジトリ。
  private func showGitPane() async {
    switch (leftMode, sshLeft.ssh) {
    case (.local, _): await gitPane!.show(local.dir)
    case (.ssh, let remote?): await gitPane!.showRemote(remote, sshLeft.dir)
    case (.ssh, nil): await gitPane!.showNotice([tr("main_view.choose_left_ssh")])
    case (.container, _):
      // バインドマウントの中は Mac のフォルダーそのものなので、Mac の git で見る（コンテナの git は古いことがある）。
      if let remote = containerLeft.ssh as? ContainerConnection, let host = remote.hostPath(containerLeft.dir) { await gitPane!.show(host) }
      else if let remote = containerLeft.ssh { await gitPane!.showRemote(remote, containerLeft.dir) }
      else { await gitPane!.showNotice([tr("main_view.choose_left_container")]) }
    }
  }

  /// Tab で右の窓を選んだ（起動時の右の窓を変えない）。
  private var rightChosen = false

  let app: App
  let local: LocalPane
  let localRight: LocalPane
  let icloud: ICloudPane
  let drive: DrivePane

  /// SSH の窓。つなぐ前は ~/.ssh/config の Host を並べる。
  let ssh: SshPane
  let sshLeft: SshPane
  let container: ContainerPane
  let containerLeft: ContainerPane
  var rightActive = false

  var gitPane: GitPane?

  var leftMode = LeftMode.local

  var rightMode: RightMode

  /// 右の窓に出すタブがないときの右の窓。
  private let noTab: NoTabPane

  /// git を探している間の右の窓。
  private let gitChecking: NoTabPane

  /// 右の窓に git を出している。
  var showGit: Bool { rightMode == .git && gitPane != nil && !rightTransfers }

  /// UML の窓（right_tabs に uml を書いたときだけ出す）。
  let umlPane: UmlPane

  /// 右の窓に UML を出している。
  var showUml: Bool { rightMode == .uml && uses(.uml) && !rightTransfers }

  // ---- 転送タブ ----

  /// G・F12 の転送の順番待ちと履歴（左右で1つ）。
  let transfers = Transfers()

  /// 転送タブ。最初の転送を始めたときに作り、そのあとは左右どちらの Tab の切り替えにも入る。
  private(set) var transfersPane: TransfersPane?

  /// 左・右の窓に、転送タブを出している（[leftMode]・[rightMode] は、転送タブから戻ったときのタブ）。
  private var leftTransfers = false
  private var rightTransfers = false

  /// Tab・Shift+Tab の切り替えに転送タブを入れるか（履歴があるときだけ）。
  private var transfersInCycle: Bool { transfersPane != nil && !transfers.jobs.isEmpty }

  /// 転送ごとの向き（送り先が左の窓なら true）。下の帯の右に点滅させる矢印に使う。
  private var transferToLeft: [ObjectIdentifier: Bool] = [:]

  /// 転送している間、矢印を点滅させるタイマーと、今出しているか。
  private var blinkTimer: PeriodicTimer?
  private var blinkOn = false

  /// 転送を始めても、すぐには転送タブに切り替えない。下の帯の右に矢印を点滅させ、
  /// 1.5秒たっても終わっていなければ、送り先の側を転送タブにする。
  func startTransfer(_ job: TransferJob, to destination: Pane) {
    if transfersPane == nil {
      transfersPane = TransfersPane(app, transfers)
    }
    let toLeft = left === destination
    transfers.add(job)
    // Clear で消えた転送の向きは捨てる。
    let ids = Set(transfers.jobs.map(ObjectIdentifier.init))
    transferToLeft = transferToLeft.filter { ids.contains($0.key) }
    transferToLeft[ObjectIdentifier(job)] = toLeft
    startBlink()
    Task { [weak self] in
      await delay(milliseconds: 1500)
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

  /// 点滅させる矢印（送っている転送の向き）。送っていなければ nil。
  private var transferArrow: String? {
    guard blinkTimer != nil, let job = transfers.running?.job ?? transfers.jobs.last(where: { !$0.finished }) else { return nil }
    return transferToLeft[ObjectIdentifier(job)] == true ? "←" : "→"
  }

  func leaveTransfers() {
    if rightActive {
      rightTransfers = false
      followLeft()
    } else {
      leftTransfers = false
    }
    app.requestRender()
  }

  /// 転送が1つ終わった。失敗があれば件数を、なければ終わったことを下の帯に出す（小窓は出さない）。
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

  /// 送っている間に、下の帯に出す1行。送っていなければ nil。
  private var transferLine: String? {
    guard let (job, item) = transfers.running else { return nil }
    let index = (job.items.firstIndex { $0 === item } ?? 0) + 1
    let waiting = transfers.jobs.filter { $0 !== job && !$0.finished }.count
    let line = tr("transfers.progress", ["title": job.title, "index": index, "total": job.items.count, "name": item.name])
    return waiting > 0 ? line + tr("transfers.progress_waiting", ["count": waiting]) : line
  }

  var clip: Clip?

  /// 操作中（ダイアログを含む非同期の処理）。その間のキーは無視する。
  private var busy = false

  /// 左のローカルの窓の画像・動画を、右の窓に重ねて出す（V）。
  private let preview: PreviewOverlay

  var left: Pane {
    if leftTransfers, let transfersPane {
      return transfersPane
    }
    return switch leftMode {
    case .local: local
    case .ssh: sshLeft
    case .container: containerLeft
    }
  }

  var right: Pane {
    if rightTransfers, let transfersPane {
      return transfersPane
    }
    if !rightModes.contains(rightMode) {
      return noTab
    }
    switch rightMode {
    // git を探している間は「確認中」。見つからなかったときは、git の窓が「有効な Git が未導入」を出す。
    case .git: return gitPane ?? gitChecking
    case .ssh: return ssh
    case .container: return container
    case .drive: return drive
    case .icloud: return icloud
    case .local: return localRight
    case .uml: return umlPane
    }
  }

  var active: Pane { rightActive ? right : left }

  /// すべての窓。
  private var panes: [Pane] {
    [local, sshLeft, containerLeft, drive] + (gitPane.map { [$0] } ?? []) + [ssh, container, icloud, localRight, umlPane]
      + (transfersPane.map { [$0] } ?? [])
  }

  // ---- 描画 ----

  func draw(_ screen: Screen) {
    let w = screen.width
    let h = screen.height
    if w < 40 || h < 15 {
      screen.text(0, 0, tr("main_view.terminal_too_small"), Style(fg: Palette.error))
      return
    }
    // 上は枠で囲んだ4行（タイトル入りの線、容量、所有者、下の線）。
    // 上の帯は、枠の中だけに背景（appearance.window.header）を塗れるよう、重ねた画面に描く。
    screen.layer(0, 0, w, 4, theme: .window, framed: true, fill: Theme.active.colors.header) { s in
      drawHeader(s)
      drawUsage(s, 1, active)
      drawOwnership(s, 2, active)
    }
    let leftWidth = paneColumns(w, left: true).width
    // 下から、ファンクションキー、空白、案内、マークの4行。
    let paneHeight = h - 8
    app.activeTheme = active.themeKey
    // プレビューは、選んでいる窓と反対側の窓に重ねる。
    let target = previewTarget()
    // 選んでいない側の窓は暗くする（プレビューを重ねているときは、プレビューを暗くしない）。
    let dim = Appearance.current.inactiveDim
    screen.layer(0, 4, leftWidth, paneHeight, theme: left.themeKey, framed: true, dim: rightActive && target == nil ? dim : 0) { s in
      left.draw(s, 0, 0, s.width, s.height, focused: !rightActive, accentBorder: !rightActive)
      setFileDrop(s, left)
      if rightActive, let (source, entry, kind) = target {
        preview.draw(s, source, entry, kind, 0, 0, s.width, s.height)
        s.clearFileTargets()
      }
    }
    // 右の窓も左と同じく、選んでいないときは灰色の枠にする。
    screen.layer(leftWidth, 4, w - leftWidth, paneHeight, theme: right.themeKey, framed: true, dim: !rightActive && target == nil ? dim : 0) { s in
      right.draw(s, 0, 0, s.width, s.height, focused: rightActive, accentBorder: rightActive)
      setFileDrop(s, right)
      if !rightActive, let (source, entry, kind) = target {
        preview.draw(s, source, entry, kind, 0, 0, s.width, s.height)
        s.clearFileTargets()
      }
    }
    if let marked = panes.first(where: { !$0.marks.isEmpty }) {
      drawMarks(screen, h - 4, marked, marked === local || marked === sshLeft || marked === containerLeft ? tr("main_view.side.left") : tr("main_view.side.right"))
    }
    drawInfo(screen, h - 3)
    // 裏で送っている転送は、案内とファンクションキーの間の行の左に出す（右は [App.showStatus] の文言）。
    if let line = transferLine {
      screen.text(1, h - 2, truncate(line, max(0, w * 2 / 3)), Style(fg: Palette.lime))
    }
    // 転送している間は、同じ行の右端（[App.showStatus] の欄）に向きの矢印を点滅させる。
    if let arrow = transferArrow, blinkOn {
      screen.text(w - 1 - textWidth(arrow), h - 2, arrow, Style(fg: Palette.lime, bold: true))
    }
    drawFunctionKeyBar(screen, h - 1)
  }

  /// [pane] を描いた画面 [s] に、ほかのアプリからドロップされたファイルの受け取り先を付ける。
  /// ダイアログなどを出している間は受け取らない。
  private func setFileDrop(_ s: Screen, _ pane: Pane) {
    guard !app.hasModal, pane.dragsFiles, let pane = pane as? LocalPane else {
      return
    }
    s.fileDrop = { [weak self] paths in await self?.dropFiles(paths, pane) }
  }

  /// ほかのアプリからドロップされた [paths] を、[pane] で開いているフォルダーにコピーする（C・P と同じ流れ）。
  private func dropFiles(_ paths: [String], _ pane: LocalPane) async {
    let c = CommandContext(self, pane, [])
    do {
      let focus = try await LocalPaste().paste(c, LocalClip(paths, move: false))
      await pane.load(focus: focus)
    } catch {
      await app.showError(error)
    }
  }

  /// 選んでいる窓（ローカル・iCloud Drive・SSH・Google Drive）でカーソルが画像か動画（SSH は画像だけ、Google Drive の動画は小さいものだけ）に乗っていて、
  /// プレビューを反対側の窓に重ねられるとき、その窓と項目と種類。左のローカルで選んでいて右が SSH のときは重ねない。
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

  private func drawInfo(_ screen: Screen, _ y: Int) {
    let c = clip
    let hidden = (active as? PathPane)?.showHidden ?? local.showHidden
    // キーの名前（[keyId]）・表示・説明。選んでいる窓で押しても何もしないキーは出さない。
    var keys: [(String, String, String)] = [
      ("char:h", "H", "Help"),
      ("char:l", "L", "reLoad"),
      ("char:s", "S", "Shell"),
      ("char:.", ".", "Hidden [\(hidden ? "on" : "off")]"),
      ("char: ", "Space", tr("main_view.keys.mark")),
      ("tab", "Tab", tr("main_view.keys.tab")),
    ]
    if config.leftTabs.count > 1 || transfersInCycle || leftTransfers {
      keys.append(("backTab", "Shift+Tab", tr("main_view.keys.left_tab")))
    }
    if !active.tiled {
      keys.append(("left", "←→", tr("main_view.keys.switch_pane")))
    }
    keys.append(("char:o", "O", "clOse"))
    if let label = active.escapeLabel {
      keys.insert(("escape", "Esc", label), at: 0)
    }
    drawKeyHints(screen, y, keys.filter { canPress($0.0) }.map { ($0.1, operationLabel($0.0, fallback: $0.2)) }, note: c.map {
      tr("main_view.clip.note", ["action": $0.move ? tr("main_view.clip.move") : tr("main_view.clip.copy"), "count": $0.length])
    })
  }

  private func drawFunctionKeyBar(_ screen: Screen, _ y: Int) {
    screen.fill(0, y, screen.width, 1, Style())
    // Shift を押している間は、Shift+F1〜F12 の機能を出す（ダイアログを開いている間は切り替えない）。
    if app.host.shiftHeld && !app.hasModal {
      let keys = shiftFunctionKeys.enumerated().map { index, key -> (String, String)? in
        let id = "shift:f\(index + 1)"
        // タイル表示の切り替えは操作（[Operation]）ではないので、別に決める。
        if id == "shift:f3" {
          return canTileByShift(active) ? ("Tile [\(active.tiled ? "On" : "Off")]", "") : nil
        }
        if id == "shift:f4" {
          return canPreviewByShift(active) ? ("View [\(preview.on ? "On" : "Off")]", "V") : nil
        }
        guard let (label, letter) = key, operationForKey(id) != nil, canPress(id) else { return nil }
        return (operationLabel(id, fallback: label), letter.hasPrefix("char:") ? String(letter.dropFirst(5)).uppercased() : "")
      }
      drawFunctionKeys(screen, y, keys)
      return
    }
    if let keys = active.functionKeyLayout {
      drawFunctionKeys(screen, y, keys)
      return
    }
    // F12（G）は、選んでいる窓で G を押したときの転送。Google Drive は暗号化して転送、Git は Git コマンド、SSH は scp、
    // iCloud Drive・右のローカルはコピー。向き（左→右・右→左）は名前の矢印で見せる。
    // 選んでいる窓で使えないキーは、名前を出さずに空ける（キーの位置は変えない）。
    let keys = functionKeys.map { key -> (String, String)? in
      guard let (label, id) = key else { return nil }
      guard canPress(id) else { return nil }
      // 同じ動きの文字キーなら、その文字を強める（Ctrl+T などは強めない）。
      return (operationLabel(id, fallback: label), id.hasPrefix("char:") ? String(id.dropFirst(5)).uppercased() : "")
    }
    // タブが F12 に別の操作を割り当てていれば（転送タブの Clear）、その操作を出す。
    let f12: (String, String)? =
      active.keyOperations["f12"] != nil
      ? (canPress("f12") ? (operationLabel("f12", fallback: ""), "") : nil)
      : (canPress("char:g") ? (transferCommand?.label ?? "", "G") : nil)
    drawFunctionKeys(screen, y, keys + [f12])
  }

  private func operationLabel(_ id: String, fallback: String) -> String {
    guard let operation = operationForKey(id), let command = active.commands[operation], !command.label.isEmpty else { return fallback }
    return command.label
  }

  /// 選んでいる窓で、キー [id]（[keyId] の名前）を押して何かできるか。読むだけの場所での書き込む操作は、できないとする。
  private func canPress(_ id: String) -> Bool {
    let pane = active
    if !pane.allowsKey(id) {
      return false
    }
    if let operation = operationForKey(id) {
      guard let command = operation == .transfer ? transferCommand : operation == .bookmarks ? bookmarksCommand : pane.commands[operation] else {
        return false
      }
      // 切断（O）は、SSH でつないでいるときだけ。
      if operation == .signOut && (pane as? SshPane)?.ssh == nil {
        return false
      }
      return !(command.writes && pane.readOnly) && command.available(pane)
    }
    switch id {
    case "char:c", "char:m", "f2", "f3":
      return pane.canClip
    case "ctrl:t":
      return pane.canTile
    case "char: ":
      return pane.canMark
    default:
      return true
    }
  }

  /// 選んでいる窓で B を押したときのブックマークの一覧。選んでいるタブに S（Shell）があるときだけ。
  private var bookmarksCommand: BookmarksCommand? { (active.commands[.shell] as? ShellCommand).map(BookmarksCommand.init) }

  /// 選んでいる窓で G・F12 を押したときに実行するコマンド。左の窓の G は右のタブが決め、右の窓の G は右のタブ自身が持つ。
  /// 左が SSH のときは、右がローカル（左の接続先との scp）・Git（Git コマンド）・SSH（左の接続先からつないだ接続先との scp）。
  private var transferCommand: Command? {
    // 転送タブを選んでいれば、転送タブのメニュー（retry など）。反対側の窓の G は効かない。
    if active is TransfersPane {
      return active.commands[.transfer]
    }
    if left is TransfersPane || right is TransfersPane {
      return nil
    }
    // 右が Git なら、左が Container でも G は Git のコマンド。
    if (left is ContainerPane || right is ContainerPane) && !showGit {
      guard (left is ContainerPane && right is LocalPane) || (left is LocalPane && right is ContainerPane) else { return nil }
      // Container がまだコンテナにつないでいない（一覧を出している）ときは、ローカルの窓の G でも Container のメニューを開く。
      if active is LocalPane, let container = (left as? ContainerPane) ?? (right as? ContainerPane), container.ssh == nil {
        return ContainerMenuFromLocal()
      }
      return ContainerTransfer(upload: active is LocalPane)
    }
    if leftMode == .ssh && rightMode == .local {
      return rightActive ? RightLocalUpload() : LeftSshDownload()
    }
    if leftMode == .ssh && !showGit && rightMode != .ssh {
      return nil
    }
    if !rightActive {
      return right.transferCommand
    }
    let command = right.commands[.transfer]
    return command is RightTransfer ? right.transferCommand : command
  }

  // ---- キー ----

  func handleKey(_ key: Key) {
    if busy {
      return
    }
    let pane = active
    let id = Self.keyId(key)
    // 操作のキーは、選んでいるタブがその操作のコマンドを持っていれば実行する。
    if let operation = operationForKey(id) {
      // タブ固有のキー（Container の F1〜F5・F12 など）は、そのとき出しているものだけ効かせる。
      // 共通のキー（Enter など）は、これまでどおりタブのコマンドがあるかで決める（SSH の接続前の Enter を止めない）。
      if pane.keyOperations[id] != nil && !pane.allowsKey(id) { return }
      // 左が SSH のときは、左の SSH の窓が持つ転送（左のローカルへのダウンロード）ではなく、右のタブで決まる転送にする。
      if operation == .transfer {
        if let command = transferCommand {
          run { await runCommand(command, self) }
        }
        return
      }
      if operation == .bookmarks {
        if let command = bookmarksCommand, command.shell.available(CommandContext(self, pane, [])) {
          run { await runCommand(command, self) }
        }
        return
      }
      if let command = pane.commands[operation] {
        run { await runCommand(command, self) }
      }
      return
    }
    if id == "shift:f3" {
      if canTileByShift(pane) {
        pane.toggleTiles()
      }
      return
    }
    if id == "shift:f4" {
      if canPreviewByShift(pane) {
        preview.on.toggle()
      }
      return
    }
    // 割り当てのない Shift+F キーは、何もしない（Shift なしの F キーとしては扱わない）。
    if id.hasPrefix("shift:") {
      return
    }
    // Esc は、検索の結果などを出していればそれを閉じ、なければ C・M で選んだものを取り消す（どのタブでも）。
    if key.name == "escape", pane.escapeLabel != nil {
      run { await pane.closeByEscape() }
      return
    }
    if key.name == "escape" {
      clip = nil
      return
    }
    if !pane.allowsKey(id) {
      return
    }
    let page = max(1, pane.visibleRows)
    // タイル表示では、↑↓ はタイルの1行分、←→ は1つずつ動かす（左右の窓は切り替えない）。
    let line = pane.tiled ? pane.tileColumns : 1
    switch key.name {
    case "up":
      pane.move(-line)
    case "down":
      pane.move(line)
    case "pageUp":
      pane.move(-page)
    case "pageDown":
      pane.move(page)
    case "home":
      pane.move(-pane.entries.count)
    case "end":
      pane.move(pane.entries.count)
    case "tab":
      // 右の窓を、設定ファイルの right_tabs の数の小さい順に切り替える（git は見つかったときだけ）。
      // 0 のタブと、左の窓のタブで使えないタブは飛ばす。転送タブは、履歴があれば最後に入れる（nil）。
      // 履歴を消した転送タブからは抜けられるが、もう戻らない。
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
        rightTransfers = true
      }
      followLeft()
      if rightMode == .container && !rightTransfers { run { await self.container.load() } }
      app.requestRender()
    case "backTab":
      switchLeft()
    case "left":
      if pane.tiled {
        pane.move(-1)
      } else {
        rightActive = false
      }
    case "right":
      if pane.tiled {
        pane.move(1)
      } else {
        rightActive = true
      }
    case "backspace":
      run { await pane.up() }
    case "f2":
      setClip(move: false)
    case "f3":
      setClip(move: true)
    case "char":
      handleChar(key)
    case "ctrl" where key.ctrl == "t":
      toggleTiles(pane)
    default:
      break
    }
  }

  /// Shift+F3 で [pane] のタイル表示と一覧を切り替えられるか。パスで扱うタブ（ローカル・iCloud Drive・SSH・コンテナ・
  /// Google Drive）だけで、そのときタイル表示できるとき。
  private func canTileByShift(_ pane: Pane) -> Bool { pane is PathPane && pane.allowsKey("shift:f3") && pane.canTile }

  /// Shift+F4 でプレビュー（V）を切り替えられるか。[canTileByShift] と同じタブだけ。
  private func canPreviewByShift(_ pane: Pane) -> Bool { pane is PathPane && pane.allowsKey("shift:f4") }

  /// [pane] のタイル表示と一覧を切り替える（Ctrl+T）。
  private func toggleTiles(_ pane: Pane) {
    if pane.canTile {
      pane.toggleTiles()
    }
  }

  private func handleChar(_ key: Key) {
    let pane = active
    switch key.char!.lowercased() {
    // 日本語入力がオンのままだと、Space は全角スペースで届く。
    case " ", "　":
      pane.toggleMark()
      clearOtherMarks(pane)
    case "*":
      pane.invertMarks()
      clearOtherMarks(pane)
    case "c":
      setClip(move: false)
    case "m":
      setClip(move: true)
    case "v":
      preview.on.toggle()
    case "?", "h":
      run { await self.help() }
    default:
      break
    }
  }

  /// キーの名前。文字は「char:小文字」、Ctrl は「ctrl:文字」、Shift+F キーは「shift:f1」など。[Pane.allowsKey] と [operations] で使う。
  private static func keyId(_ key: Key) -> String {
    switch key.name {
    case "char": "char:\(key.char!.lowercased())"
    case "ctrl": "ctrl:\(key.ctrl!)"
    case let name where key.shift && name.hasPrefix("f") && Int(name.dropFirst()) != nil: "shift:\(name)"
    default: key.name
    }
  }

  /// 操作のキー。どのタブでも同じキーは同じ操作で、操作の中身はタブ（[Pane.commands]）が決める。
  private static let operations: [String: Operation] = [
    "enter": .enter,
    "delete": .delete,
    "f1": .chmod,
    "f4": .delete,
    "f5": .touch,
    "f6": .mkdir,
    "f7": .rename,
    "f8": .edit,
    "f12": .transfer,
    "ctrl:l": .goToPath,
    "char:p": .paste,
    "char:a": .chmod,
    "char:s": .shell,
    "char:e": .edit,
    "char:d": .delete,
    "char:r": .rename,
    "char:k": .mkdir,
    "char:t": .touch,
    "char:z": .compress,
    "char:u": .extract,
    "char:o": .signOut,
    "char:l": .reload,
    "char:~": .goHome,
    "char:.": .toggleHidden,
    "char:g": .transfer,
    "char:b": .bookmarks,
  ]

  private func operationForKey(_ id: String) -> Operation? {
    if let operation = active.keyOperations[id] {
      return operation
    }
    // F・F9 は Find。対象（マークがあればマークした全部、なければカーソル）が、変換できる同じ種類のファイルなら Format。
    if id == "char:f" || id == "f9" {
      return active.commands[.format]?.available(active) == true ? .format : .find
    }
    return Self.operations[id]
  }

  /// 非同期の操作を1つずつ実行する。終わったら、git の窓を出していれば読み直す（フォルダーの移動やファイルの操作に合わせる）。
  /// 読み直しは待たずに、次のキーを受け付ける。
  private func run(_ action: @escaping () async -> Void) {
    busy = true
    Task {
      await action()
      if rightMode == .container { await container.refreshContext() }
      if leftMode == .container { await containerLeft.refreshContext() }
      busy = false
      followLeft()
      syncRightSsh()
      app.requestRender()
    }
  }

  /// 右の SSH のつなぐ元を、左に合わせる。左が SSH ならその接続先から（つないでいなければ待つ）、ローカルならこの Mac から。
  /// 変わったときは、右の SSH の接続を切る。
  private func syncRightSsh() {
    if !uses(.ssh) {
      return
    }
    let via = leftMode == .ssh ? sshLeft.ssh : nil
    Task { await ssh.follow(via, waiting: leftMode == .ssh && via == nil) }
  }

  /// 左の窓を、設定ファイルの left_tabs の順に切り替える（Shift+Tab）。0 のタブは飛ばす。
  /// 右のタブはそのまま（右に出せないタブを出していれば、ローカル（off なら使えるうち最初のタブ）にする）。
  private func switchLeft() {
    // 転送タブは、履歴があれば最後に入れる（nil）。履歴を消した転送タブからは抜けられるが、もう戻らない。
    let cycle: [LeftMode?] = config.leftTabs.map { $0 } + (transfersInCycle ? [nil] : [])
    guard cycle.count > 1 || leftTransfers else { return }
    let index = leftTransfers ? cycle.count - 1 : (cycle.firstIndex { $0 == leftMode } ?? 0)
    guard let next = cycle[cycled(index, by: 1, in: cycle.count)] else {
      leftTransfers = true
      app.requestRender()
      return
    }
    leftTransfers = false
    leftMode = next
    if leftMode == .ssh && sshLeft.entries.isEmpty && !sshLeft.loading {
      Task { await sshLeft.load() }
    }
    if leftMode == .container { run { await self.containerLeft.load() } }
    let modes = rightModes
    if !modes.contains(rightMode) && !modes.isEmpty {
      rightMode = modes.contains(.local) ? .local : modes[0]
    }
    followLeft()
    syncRightSsh()
    app.requestRender()
  }

  // ---- 操作 ----

  /// マークできるのは片方の窓だけ。[pane] にマークがあれば、ほかの窓のマークを外す。
  private func clearOtherMarks(_ pane: Pane) {
    if pane.marks.isEmpty {
      return
    }
    for other in panes where other !== pane {
      other.marks.clear()
    }
  }

  /// 対象（マークした項目、なければカーソルの項目）を、P で貼り付ける対象にする（C・M）。
  /// 次のキーを待たせないよう、ほかのコマンドと違ってその場で済ませる。
  private func setClip(move: Bool) {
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

  /// UML の窓から [path] を開く。メインの窓を前に出し、左の窓をローカルにしてそのフォルダーへ移る。
  /// ファイルならカーソルを合わせてエディタで開き、フォルダーならそのフォルダーを開く。
  /// エディタを開いていれば、それを閉じてから開く（保存していない変更は残らない）。
  /// 開けないとき（左にローカルのタブがない・エディタ以外の操作の途中）は、理由を返す。開いたら nil。
  func openFromUml(_ path: String) -> String? {
    guard config.leftTabs.contains(.local) else {
      return tr("uml_window.no_local_tab")
    }
    if let editor = app.topModal as? TerminalModal, editor.isEditor, app.modalCount == 1 {
      Task {
        await editor.hangUp()
        // エディタを開いていた操作が終わる（busy が戻る）のを待つ。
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

  /// [openFromUml] の、開ける状態になってからの分。
  private func openNow(_ path: String) {
    (app.host as? GuiHost)?.view?.window?.makeKeyAndOrderFront(nil)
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

  private func help() async {
    await app.showMessage(tr("main_view.help.title"), Self.helpText, maxWidth: 82)
  }

  private static var helpText: String { tr("main_view.help.text") }

  /// 終了している途中。
  private var quitting = false

  /// 確認せずに終了する（⌘Q・窓を閉じる・メニューや Dock の終了）。操作の途中や、ダイアログを開いていても終了する。
  func quit() async {
    if quitting {
      return
    }
    quitting = true
    // 終了の前に、起動時に起動した Google ドライブ for デスクトップを止め、SSH の接続を片付ける。
    await drive.stopDriveApp()
    // 右の SSH は左の SSH を経由していることがあるので、右から片付ける。
    await ssh.dispose()
    await sshLeft.dispose()
    app.quit()
  }
}

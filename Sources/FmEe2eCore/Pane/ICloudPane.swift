import AppKit

enum ICloudState { case checking, notAvailable, unreadable, ready }

final class ICloudPane: RightPane, LocalPane {
  let pathState = PathBrowserState()
  let localFiles = LocalFileBrowser()
  var state = ICloudState.checking
  private var problem: String?

  static var root: String { p.join(homeDir, "Library", "Mobile Documents", "com~apple~CloudDocs") }

  override var title: String { "iCloud Drive" }

  override var location: String {
    guard state == .ready else { return "" }
    let relative = p.relative(localLocation, from: Self.root)
    return relative == "." ? title : "\(title) / \(p.split(relative).joined(separator: " / "))"
  }

  override var accent: Rgb { colors.accent ?? colors.lime }
  override var selection: Rgb { colors.selection ?? colors.limeDark }
  override var themeKey: ThemeKey { .icloud }
  override var dragsFiles: Bool { false }
  override var memory: MemoryUsage? { nil }
  override var canTile: Bool { state == .ready && found == nil }
  override var canMark: Bool { state == .ready && !inArchive }
  override var canClip: Bool { state == .ready && !readOnly }
  override var canGoUp: Bool { found == nil && (inArchive || (state == .ready && dir != Self.root)) }

  override var placeholder: [String]? {
    switch state {
    case .checking: [tr("icloud_pane.placeholder.checking")]
    case .notAvailable: [tr("icloud_pane.placeholder.not_available"), tr("icloud_pane.placeholder.not_available_hint")]
    case .unreadable: [tr("icloud_pane.placeholder.unreadable"), ""] + (problem.map { [$0] } ?? []) + ["", tr("icloud_pane.placeholder.retry_hint")]
    case .ready: nil
    }
  }

  func check() async {
    state = .checking
    problem = nil
    app.requestRender()
    let rootDir = Self.root
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: rootDir, isDirectory: &isDir), isDir.boolValue else {
      setState(.notAvailable)
      return
    }
    guard let handle = opendir(rootDir) else {
      setState(.unreadable, problem: String(cString: strerror(errno)))
      return
    }
    closedir(handle)
    state = .ready
    await goTo(rootDir)
  }

  private func setState(_ next: ICloudState, problem: String? = nil) {
    state = next
    self.problem = problem
    entries = []
    marks.clear()
    usage = nil
    app.requestRender()
  }

  override func reload() async {
    if state == .ready { forgetArchiveList(); await load() } else { await check() }
  }

  override func fetch() async throws -> [Entry] { state == .ready ? try await localFetch() : [] }
  private var showsUsed: Bool { Appearance.current.theme(themeKey).showUsed }
  override var usageLabels: [String] { showsUsed ? ["Used"] : [] }

  override func fetchUsage() async throws -> DiskUsage? {
    state == .ready && !inArchive && showsUsed ? DiskUsage(used: await apparentSize(dir)) : nil
  }

  func goTo(_ target: String, focus: String? = nil) async {
    if target == Self.root || p.isWithin(Self.root, target) { await performLocalGoTo(target, focus: focus) }
  }

  override func up() async {
    if inArchive || dir != Self.root { await performLocalUp() }
  }

  override func commandFromLeft(_ left: LeftPane, in workspace: Workspace) -> Command? {
    left is LeftLocalPane ? ICloudUpload() : nil
  }

  override func commandOnRight(with left: LeftPane, in workspace: Workspace) -> Command? {
    left is LeftLocalPane && state == .ready ? ICloudDownload() : nil
  }

  override func buildKeyMap(_ map: inout KeyMap, in workspace: Workspace) {
    if state != .ready {
      map.clear()
      bindCursorMovement(&map)
      bindSideNavigation(&map, in: workspace)
      map.bind(.char("h"), .char("?"), command: BlockCommand("Help") { c in await c.workspace.showHelp() }, label: "Help")
      map.bindDynamic(.char("v"), label: { [weak workspace] _ in "View [\((workspace?.previewOn ?? false) ? "On" : "Off")]" }, highlight: "V") { _, w in
        w.previewOn.toggle()
      }
      map.bind(.enter, command: ReloadCommand())
      map.bind(.char("l"), command: ReloadCommand(), label: "reLoad")
      return
    }
    if found != nil { buildFoundKeyMap(&map); return }
    super.buildKeyMap(&map, in: workspace)
    bindLocalFileKeys(&map, in: workspace)
    map.unbind(.char("~"), .ctrl("l"), .function(5, shift: true), .char("s"), .char("b"), .function(6, shift: true), .char("f"), .function(9))
  }
}

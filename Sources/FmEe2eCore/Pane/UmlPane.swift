import FmEe2eUml
import Foundation

/// 右の窓の UML タブ。左ペインがローカルのときにリポジトリ最上位の .uml にある図（.puml）を並べる。
final class UmlPane: RightPane {
  private var dir: String?
  private(set) var root: String?
  var umlDir: String? { root.map { p.join($0, ".uml") } }
  private var message: [String]?
  private var notice: [String]?

  override var title: String { "UML" }
  override var keepsEntriesWhileLoading: Bool { true }
  override var location: String { umlDir ?? dir ?? "" }
  override var accent: Rgb { colors.accent ?? colors.cyan }
  override var themeKey: ThemeKey { .uml }
  override var placeholder: [String]? { notice ?? message }
  override var headerText: String? { root.map { p.basename($0) } ?? "" }
  override var canGoUp: Bool { false }
  override var folderKey: String { umlDir ?? "" }
  override var canMark: Bool { false }

  override func fetch() async throws -> [Entry] {
    guard notice == nil, let current = dir else {
      return []
    }
    let found = await Task.detached { umlFiles(current) }.value
    if dir != current {
      return []
    }
    root = found.root
    switch found.files {
    case nil:
      message = [tr(found.root == nil ? "uml_pane.not_repository" : "uml_pane.no_uml")]
      return []
    case let files?:
      message = files.isEmpty ? [tr("uml_pane.empty")] : nil
      return files.map { Entry(name: $0.path, isDir: false, size: nil, modified: $0.modified, data: $0) }
    }
  }

  func show(_ folder: String) async {
    if notice != nil || folder != dir {
      notice = nil
      dir = folder
      entries = []
      marks.clear()
      resetCursor()
    }
    await load()
  }

  func showNotice(_ notice: [String]) async {
    if self.notice == nil {
      marks.clear()
      resetCursor()
    }
    self.notice = notice
    root = nil
    await load()
  }

  override func onLeftChanged(_ left: LeftPane) async {
    if left is LeftTransfersPane { return }
    if let local = left as? LeftLocalPane {
      await show(local.dir)
    } else {
      await showNotice([tr("uml_pane.local_only")])
    }
  }

  override func buildKeyMap(_ map: inout KeyMap, in workspace: Workspace) {
    super.buildKeyMap(&map, in: workspace)
    guard notice == nil, root != nil else { return }
    map.bind(.enter, command: UmlOpen())
    map.bind(.char("l"), command: UmlReload(), label: "reLoad")
  }

  override func drawRow(_ screen: Screen, _ entry: Entry, _ x: Int, _ y: Int, _ width: Int, _ style: Style, marked: Bool) {
    guard let file = entry.data as? UmlFile else {
      super.drawRow(screen, entry, x, y, width, style, marked: marked)
      return
    }
    let showDate = width >= 50
    let nameWidth = width - 2 - 1 - 9 - (showDate ? 15 : 0) - 1
    screen.text(x + 2, y, truncate(file.path, nameWidth), style.copyWith(fg: fileColor))
    let kind = file.kind.map { tr($0 == .sequence ? "uml_pane.kind.sequence" : "uml_pane.kind.class") } ?? ""
    var col = x + 2 + nameWidth + 1
    screen.text(col, y, padLeft(kind, 9), style.copyWith(fg: accent))
    col += 10
    if showDate, let modified = file.modified {
      screen.text(col, y, formatDate(modified), style.copyWith(fg: Palette.muted))
    }
  }
}

/// .uml の中の図のファイル。
nonisolated struct UmlFile: Sendable {
  let path: String
  let modified: Date?
  let kind: UmlKind?
}

private nonisolated func gitRootOf(_ folder: String) -> String? {
  let manager = FileManager.default
  var current = URL(fileURLWithPath: folder).standardizedFileURL
  while true {
    if manager.fileExists(atPath: current.appendingPathComponent(".git").path) {
      return current.path
    }
    let parent = current.deletingLastPathComponent()
    if parent.path == current.path { return nil }
    current = parent
  }
}

nonisolated func umlDirectoryOf(_ folder: String) -> (root: String?, uml: String?) {
  let manager = FileManager.default
  let directRoot = URL(fileURLWithPath: folder).standardizedFileURL.path
  let directUml = p.join(directRoot, ".uml")
  var isDir: ObjCBool = false
  if manager.fileExists(atPath: directUml, isDirectory: &isDir), isDir.boolValue {
    return (gitRootOf(folder) ?? directRoot, directUml)
  }
  if let root = gitRootOf(folder) {
    let repoUml = p.join(root, ".uml")
    var repoIsDir: ObjCBool = false
    return (root, manager.fileExists(atPath: repoUml, isDirectory: &repoIsDir) && repoIsDir.boolValue ? repoUml : nil)
  }
  return (nil, nil)
}

nonisolated func hasUmlDirectory(_ folder: String) -> Bool {
  umlDirectoryOf(folder).uml != nil
}

nonisolated func umlFiles(_ folder: String) -> (root: String?, files: [UmlFile]?) {
  let found = umlDirectoryOf(folder)
  return (found.root, found.uml.map(listUmlFiles))
}

nonisolated func listUmlFiles(_ directory: String) -> [UmlFile] {
  let manager = FileManager.default
  let uml = URL(fileURLWithPath: directory).standardizedFileURL
  var files: [UmlFile] = []
  let enumerator = manager.enumerator(at: uml, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])
  let base = uml.path.hasSuffix("/") ? uml.path : uml.path + "/"
  while let url = enumerator?.nextObject() as? URL {
    guard url.pathExtension.lowercased() == "puml" || url.pathExtension.lowercased() == "plantuml" else { continue }
    let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
    guard values?.isRegularFile == true else { continue }
    let path = url.standardizedFileURL.path
    let kind = (try? String(contentsOf: url, encoding: .utf8)).map { umlKind($0) }
    files.append(UmlFile(path: path.hasPrefix(base) ? String(path.dropFirst(base.count)) : url.lastPathComponent, modified: values?.contentModificationDate, kind: kind))
  }
  files.sort { compareCodeUnits($0.path.lowercased(), $1.path.lowercased()) < 0 }
  return files
}

/// UML のタブで Enter。カーソルの図を、別の窓に出す。
final class UmlOpen: EnterCommand {
  override func run(_ c: CommandContext) async {
    guard let pane = c.pane as? UmlPane, let directory = pane.umlDir else {
      return
    }
    let file = (c.targets.first?.entry.data as? UmlFile)?.path
    let main = c.workspace as? MainView
    UmlWindows.shared.open(directory, file: file) { [weak main] path in main?.openFromUml(path) }
  }
}

/// UML のタブで L。一覧を読み直す（開いている図の窓も読み直す）。
final class UmlReload: Command {
  override var needsReady: Bool { false }

  override func run(_ c: CommandContext) async {
    guard let pane = c.pane as? UmlPane else {
      return
    }
    await pane.reload()
    if let directory = pane.umlDir {
      UmlWindows.shared.reload(directory)
    }
  }
}

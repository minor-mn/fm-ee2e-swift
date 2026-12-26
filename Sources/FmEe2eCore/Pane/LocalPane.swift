import AppKit

final class LocalFileBrowser {
  var dir: String = p.absolute(FileManager.default.currentDirectoryPath)
  var archive: String?
  var archiveDir = ""
  var archiveItems: [ArchiveItem]?
  var ownership: [String: Ownership] = [:]

  var inArchive: Bool { archive != nil }
  func forgetArchiveList() { archiveItems = nil }

  func closeArchive() {
    archive = nil
    archiveDir = ""
    archiveItems = nil
  }

  static func readOwnership(_ paths: [(name: String, path: String)]) async -> [String: Ownership] {
    var result: [String: Ownership] = [:]
    var start = 0
    while start < paths.count {
      let chunk = Array(paths[start..<min(start + 200, paths.count)])
      start += 200
      guard let run = try? await runProcess("/usr/bin/stat", ["-f", "%Su\t%Sg\t%Sp", "--"] + chunk.map(\.path)) else { continue }
      let lines = run.stdout.components(separatedBy: "\n").filter { !$0.isEmpty }
      guard lines.count == chunk.count else { continue }
      for (i, item) in chunk.enumerated() {
        let parts = lines[i].components(separatedBy: "\t")
        if parts.count == 3 {
          result[item.name] = Ownership(parts[0], parts[1], parts[2], linkTarget: parts[2].hasPrefix("l") ? symlinkTarget(item.path) : nil)
        }
      }
    }
    return result
  }
}

protocol LocalPane: PathPane {
  var localFiles: LocalFileBrowser { get }
  func goTo(_ target: String, focus: String?) async
  func editFile(_ path: String, frame: ModalFrame) async
  func open(_ entry: Entry, editFrame: ModalFrame) async
}

extension LocalPane {
  var context: PathContext { p }
  var dirPath: String { dir }

  var dir: String {
    get { localFiles.dir }
    set { localFiles.dir = newValue }
  }

  var archive: String? {
    get { localFiles.archive }
    set { localFiles.archive = newValue }
  }

  var archiveDir: String {
    get { localFiles.archiveDir }
    set { localFiles.archiveDir = newValue }
  }

  var inArchive: Bool { localFiles.inArchive }
  func forgetArchiveList() { localFiles.forgetArchiveList() }
  func goTo(_ target: String) async { await goTo(target, focus: nil) }
  func goTo(_ target: String, focus: String?) async { await performLocalGoTo(target, focus: focus) }
  func goToDir(_ path: String, focus: String?) async { await goTo(path, focus: focus) }
  func editFile(_ path: String) async { await performLocalEdit(path, frame: .panel) }
  func editFile(_ path: String, frame: ModalFrame) async { await performLocalEdit(path, frame: frame) }
  func open(_ entry: Entry, editFrame: ModalFrame) async { await performLocalOpen(entry, editFrame: editFrame) }
  func refind(_ found: PathBrowserState.Found) async throws -> [FoundItem] { try await localRefind(found) }
  func foundData(_ item: FoundItem) -> Any { LocalSource.file(item.path, item.size ?? 0) }

  var localLocation: String {
    found != nil ? foundLocation : (inArchive ? p.join(archive!, archiveDir) : dir)
  }

  var localFolderKey: String {
    found != nil ? "find:" : inArchive ? "\(p.join(archive!, archiveDir))/" : dir
  }

  func localMakeClip(_ targets: [Mark], move: Bool) -> Clip? { LocalClip(targets.map(pathOfMark), move: move) }

  func localDragPaths(_ entry: Entry) -> [String]? {
    entry.isParent ? nil : (isMarked(entry) ? marks.values.map(pathOfMark) : [pathOf(entry)])
  }

  func localRefind(_ found: PathBrowserState.Found) async throws -> [FoundItem] {
    let (paths, query) = (found.paths, found.query)
    return await Task.detached { refindFiles(paths, query) }.value
  }

  func localFetch() async throws -> [Entry] {
    if found != nil {
      let list = try await fetchFound()
      let paths = list.filter { ($0.data as? LocalSource)?.isDir == false }.map(pathOf)
      localFiles.ownership = await LocalFileBrowser.readOwnership(paths.map { ($0, $0) })
      return list
    }
    if let archive {
      localFiles.ownership = [:]
      let items: [ArchiveItem]
      if let cached = localFiles.archiveItems {
        items = cached
      } else {
        items = try await listArchive(archive)
        localFiles.archiveItems = items
      }
      return sortEntries(archiveChildren(items, archiveDir).map {
        Entry(name: $0.name, isDir: $0.isDir, size: $0.isDir ? nil : $0.size, modified: $0.modified, data: $0)
      })
    }
    let listed = try listLocalEntries(dir)
    var paths: [(String, String)] = canGoUp ? [("..", p.dirname(dir))] : []
    paths += listed.map { ($0.name, pathOf($0)) }
    localFiles.ownership = await LocalFileBrowser.readOwnership(paths)
    return listed
  }

  private func listLocalEntries(_ target: String) throws -> [Entry] {
    var result: [Entry] = []
    for path in try listDirectory(target) {
      let name = p.basename(path)
      if !showHidden && name.hasPrefix(".") { continue }
      let stat = statPath(path)
      guard let source = localSourceOf(path, stat) else { continue }
      result.append(Entry(
        name: name, isDir: source.isDir, size: source.fileSize, modified: stat.modified,
        executable: !source.isDir && stat.mode & 0x49 != 0, mode: stat.mode & 0xfff,
        isLink: lstatPath(path).type == .link, data: source
      ))
    }
    return sortEntries(result)
  }

  func localOwnership(of entry: Entry) -> Ownership? {
    localFiles.ownership[found == nil ? entry.name : pathOf(entry)]
  }

  func localFetchUsage() async throws -> DiskUsage? {
    let run = try await runProcess("/bin/df", ["-Pk", dir])
    return run.exitCode == 0 ? parseDf(run.stdout) : nil
  }

  func performLocalGoTo(_ target: String, focus: String? = nil) async {
    localFiles.closeArchive()
    let previous = dir
    dir = target
    resetCursor()
    await load(focus: focus)
    if let failure = error {
      dir = previous
      await load()
      await app.showError(failure)
    }
  }

  func previewId(_ entry: Entry) -> String {
    "\(p.join(location, entry.name))|\(entry.size.map(String.init) ?? "null")|\(entry.modified.map { "\($0.timeIntervalSince1970)" } ?? "null")"
  }

  func preview<T>(_ entry: Entry, _ make: (_ path: String) async throws -> T?) async throws -> T? {
    let work = try FileManager.default.url(
      for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: URL(fileURLWithPath: NSTemporaryDirectory()), create: true
    ).path
    defer { try? FileManager.default.removeItem(atPath: work) }
    var path = pathOf(entry)
    if let archive {
      let extracted = p.join(work, "item")
      try FileManager.default.createDirectory(atPath: extracted, withIntermediateDirectories: false)
      path = try await extractArchiveItem(archive, entry.data as! ArchiveItem, extracted)
    }
    return try await make(path)
  }

  func performLocalOpen(_ entry: Entry, editFrame: ModalFrame) async {
    do {
      if let folder = leaveFoundForFolder(entry) {
        await goTo(folder, focus: nil)
      } else if found != nil {
        let path = pathOf(entry)
        if await shouldEditInTerminal(path) { await editFile(path, frame: editFrame) } else { try await openFile(path) }
      } else if inArchive {
        let item = entry.data as! ArchiveItem
        if entry.isDir { await goToArchiveDir(item.path) } else { try await openArchiveFile(item) }
      } else if entry.isDir {
        await goTo(pathOf(entry), focus: nil)
      } else if isBrowsableArchive(entry.name) {
        await openArchive(entry)
      } else if entry.executable {
        await runLocalShell(self, initial: "./\(escapeShellWord(entry.name, extra: "!".unicodeScalars)) ")
      } else if await shouldEditInTerminal(pathOf(entry)) {
        await editFile(pathOf(entry), frame: editFrame)
      } else {
        try await openFile(pathOf(entry))
      }
    } catch {
      await app.showError(error)
    }
  }

  private func openArchive(_ entry: Entry) async {
    archive = pathOf(entry)
    archiveDir = ""
    resetCursor()
    await load()
    if let failure = error {
      localFiles.closeArchive()
      await load(focus: entry.name)
      await app.showError(failure)
    }
  }

  func goToArchiveDir(_ target: String, focus: String? = nil) async {
    archiveDir = target
    resetCursor()
    await load(focus: focus)
  }

  private func openArchiveFile(_ item: ArchiveItem) async throws {
    let temp = try await createOpenTemp()
    let path: String
    do {
      path = try await app.withProgress(tr("local_pane.extracting", ["name": item.name])) { try await extractArchiveItem(archive!, item, temp) }
    } catch {
      try? FileManager.default.removeItem(atPath: temp)
      throw error
    }
    if await shouldEditInTerminal(path) { await editInTerminal(app, path, workingDirectory: dir) } else { try await openFile(path) }
  }

  func performLocalEdit(_ path: String, frame: ModalFrame) async {
    await editInTerminal(app, path, workingDirectory: dir, frame: frame)
    await load()
  }

  func checkLocalWritable() async -> Bool {
    if inArchive {
      app.showStatus(tr("local_pane.read_only_archive"))
      return false
    }
    return true
  }

  func performLocalUp() async {
    if let archive {
      if !archiveDir.isEmpty {
        let parent = PathContext.posix.dirname(archiveDir)
        await goToArchiveDir(parent == "." ? "" : parent, focus: PathContext.posix.basename(archiveDir))
      } else {
        localFiles.closeArchive()
        resetCursor()
        await load(focus: p.basename(archive))
      }
      return
    }
    let parent = p.dirname(dir)
    if parent != dir { await goTo(parent, focus: p.basename(dir)) }
  }

  func bindLocalFileKeys(_ map: inout KeyMap, in workspace: Workspace) {
    bindPathCommon(&map, in: workspace)
    map.bind(.enter, command: EnterCommand())
    map.bind(.char("l"), command: ReloadCommand(), label: "reLoad")
    map.bind(.char("a"), .function(1), command: LocalChmod(), label: "Attr", highlight: "A")
    map.bind(.char("d"), .function(4), .delete, command: LocalDelete(), label: "Delete", highlight: "D")
    map.bind(.char("t"), .function(5), command: LocalTouch(), label: "Touch", highlight: "T")
    map.bind(.char("k"), .function(6), command: LocalMkdir(), label: "Mkdir", highlight: "K")
    map.bind(.char("r"), .function(7), command: LocalRename(), label: "Rename", highlight: "R")
    map.bind(.char("e"), .function(8), command: PathEdit(), label: "Edit", highlight: "E")
    map.bind(.char("f"), .function(9), command: ConditionalCommand(LocalFormat(), otherwise: LocalFind()), highlight: "F")
    map.bind(.char("p"), command: LocalPaste())
    map.bind(.char("z"), .function(1, shift: true), command: LocalCompress(), label: "Zip", highlight: "Z")
    map.bind(.char("u"), .function(2, shift: true), command: LocalExtract(), label: "Unzip", highlight: "U")
    map.bind(.char("~"), command: LocalGoHome())
    map.bind(.ctrl("l"), .function(5, shift: true), command: LocalGoToPath(), label: "Location")
    map.bindShell(LocalShell(), in: workspace)
  }
}

func editInTerminal(_ app: App, _ path: String, workingDirectory: String, frame: ModalFrame = .panel) async {
  let editor = ProcessInfo.processInfo.environment["EDITOR"]
  _ = await runInTerminal(
    app, path, "/bin/sh",
    ["-c", "\(editor == nil || editor!.isEmpty ? "vim" : editor!) \"$0\"", path],
    workingDirectory: workingDirectory, frame: frame, editor: true, waitAfterExit: { _ in false }
  )
}

/// 左ペインのローカルファイラー。
final class LeftLocalPane: LeftPane, LocalPane {
  let pathState = PathBrowserState()
  let localFiles = LocalFileBrowser()

  override var followerLocalDir: String? { dir }

  override func buildKeyMap(_ map: inout KeyMap, in workspace: Workspace) {
    if found != nil { buildFoundKeyMap(&map); return }
    super.buildKeyMap(&map, in: workspace)
    bindLocalFileKeys(&map, in: workspace)
  }
}

/// 右ペインのローカルファイラー。
final class RightLocalPane: RightPane, LocalPane {
  let pathState = PathBrowserState()
  let localFiles = LocalFileBrowser()

  override func commandFromLeft(_ left: LeftPane, in workspace: Workspace) -> Command? {
    switch left {
    case is LeftLocalPane: LocalCopyToRight()
    case is LeftSshPane: LeftSshDownload()
    case let container as LeftContainerPane: container.ssh == nil ? nil : ContainerTransfer(upload: false)
    default: nil
    }
  }

  override func commandOnRight(with left: LeftPane, in workspace: Workspace) -> Command? {
    switch left {
    case is LeftLocalPane: LocalCopyToLeft()
    case is LeftSshPane: RightLocalUpload()
    case let container as LeftContainerPane: container.ssh == nil ? ContainerMenuFromLocal() : ContainerTransfer(upload: true)
    default: nil
    }
  }

  override func buildKeyMap(_ map: inout KeyMap, in workspace: Workspace) {
    if found != nil { buildFoundKeyMap(&map); return }
    super.buildKeyMap(&map, in: workspace)
    bindLocalFileKeys(&map, in: workspace)
  }
}

/// 右の窓に出せるタブがないときの案内ペイン。
final class NoTabPane: RightPane {
  init(_ app: App, _ placeholder: [String]) {
    placeholderKeys = placeholder
    super.init(app)
  }

  private let placeholderKeys: [String]
  override var placeholder: [String]? { placeholderKeys.map { tr($0) } }
  override var canMark: Bool { false }
}

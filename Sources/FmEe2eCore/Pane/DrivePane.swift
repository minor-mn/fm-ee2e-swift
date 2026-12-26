import AppKit

/// Google Drive の状態。フォルダーと鍵がそろって [ready] になるまで、タブの中に案内を出す。
enum DriveState { case checking, notInstalled, noKey, badKey, unavailable, ready }

/// 右ペインの Google Drive タブ。RightPane を直接継承し、PathPane に適合する。
final class DrivePane: RightPane, PathPane {
  let pathState = PathBrowserState()
  let keyFile = keyFileLocation()
  var state = DriveState.checking
  private var problem: String?
  static let rootFolderName = "fm-ee2e"

  var root: String?
  private var dir = ""
  var names: DriveNames?
  var format: EncryptedFormat?
  var key: Data?
  private var recovered = false
  private var launched = false
  var launchedDriveApp = false
  private var crumbs: [String] = []

  override func commandFromLeft(_ left: LeftPane, in workspace: Workspace) -> Command? {
    left is LeftLocalPane ? DriveUpload() : nil
  }

  override func commandOnRight(with left: LeftPane, in workspace: Workspace) -> Command? {
    left is LeftLocalPane && state == .ready ? DriveDownload() : nil
  }

  override func buildKeyMap(_ map: inout KeyMap, in workspace: Workspace) {
    super.buildKeyMap(&map, in: workspace)
    if state != .ready {
      map.bind(.enter, command: DriveSetup())
      map.bind(.char("l"), command: ReloadCommand(), label: "reLoad")
      map.bindShell(LocalShell(), in: workspace)
      return
    }
    bindPathCommon(&map, in: workspace)
    map.bind(.enter, command: EnterCommand())
    map.bind(.char("l"), command: ReloadCommand(), label: "reLoad")
    map.bind(.char("d"), .function(4), .delete, command: DriveDelete(), label: "Delete", highlight: "D")
    map.bind(.char("t"), .function(5), command: DriveTouch(), label: "Touch", highlight: "T")
    map.bind(.char("k"), .function(6), command: DriveMkdir(), label: "Mkdir", highlight: "K")
    map.bind(.char("r"), .function(7), command: DriveRename(), label: "Rename", highlight: "R")
    map.bind(.char("e"), .function(8), command: DriveEdit(), label: "Edit", highlight: "E")
    map.bind(.char("p"), command: DrivePaste())
    map.bindShell(LocalShell(), in: workspace)
  }

  override var canClip: Bool { state == .ready }
  override var canTile: Bool { state == .ready }

  override func makeClip(_ targets: [Mark], move: Bool) -> Clip? {
    DriveClip(targets.map { (path: pathOfMark($0), name: $0.entry.name, isDir: $0.entry.isDir) }, move: move)
  }

  override var placeholder: [String]? {
    let problemLines = problem.map { [$0] } ?? []
    switch state {
    case .checking: return [tr("drive_pane.placeholder.checking")]
    case .notInstalled: return [tr("drive_pane.placeholder.not_installed"), "https://ipv4.google.com/intl/ja/drive/download/"]
    case .noKey: return [tr("drive_pane.placeholder.no_key", ["key_file": keyFile]), "", tr("drive_pane.placeholder.no_key_hint")]
    case .badKey: return [tr("drive_pane.placeholder.bad_key"), keyFile, ""] + problemLines + ["", tr("drive_pane.placeholder.retry_hint")]
    case .unavailable: return [tr("drive_pane.placeholder.unavailable"), ""] + problemLines + ["", tr("drive_pane.placeholder.retry_hint")]
    case .ready: return nil
    }
  }

  static func findMyDrive() async -> String? {
    let storage = p.join(homeDir, "Library", "CloudStorage")
    guard let children = try? listDirectory(storage) else { return nil }
    let accounts = children.filter { lstatPath($0).type == .directory && p.basename($0).hasPrefix("GoogleDrive-") }
      .sorted { compareCodeUnits($0, $1) < 0 }
    for account in accounts {
      for name in ["マイドライブ", "My Drive"] {
        let dir = p.join(account, name)
        if statPath(dir).type == .directory { return dir }
      }
    }
    return nil
  }

  func check() async {
    state = .checking
    problem = nil
    app.requestRender()
    if !launched {
      launched = true
      launchedDriveApp = await Self.launchDriveApp()
    }
    guard let myDrive = await Self.findMyDrive() else { return setState(.notInstalled) }
    let loaded: Data?
    do {
      loaded = try await KeyFile.load(keyFile)
    } catch {
      return setState(.badKey, problem: errorMessage(error))
    }
    guard let loaded else { return setState(.noKey) }
    format = EncryptedFormat(CryptoKitAead.load())
    let found = p.join(myDrive, Self.rootFolderName)
    do {
      if statPath(found).type != .directory {
        try FileManager.default.createDirectory(atPath: found, withIntermediateDirectories: false)
      }
    } catch {
      return setState(.unavailable, problem: errorMessage(error))
    }
    key = loaded
    names = DriveNames(NameCipher(loaded))
    root = found
    dir = found
    crumbs = [Self.rootFolderName]
    state = .ready
    resetCursor()
    await load()
    if !recovered {
      recovered = true
      Task { await recoverEdits(self) }
    }
  }

  private static func launchDriveApp() async -> Bool {
    guard let running = try? await runProcess("/usr/bin/pgrep", ["-x", "Google Drive"]), running.exitCode != 0 else { return false }
    return (try? await runProcess("/usr/bin/open", ["-g", "-j", "-a", "Google Drive"]))?.exitCode == 0
  }

  func stopDriveApp() async {
    guard launchedDriveApp else { return }
    var cancelled = false
    if !toEvict.isEmpty {
      try? await app.withUpdatingProgress(tr("drive_pane.uploading"), onEscape: { cancelled = true }) { update in
        while !cancelled {
          await evictPending()
          if toEvict.isEmpty { break }
          update(tr("drive_pane.uploading_remaining", ["count": toEvict.count]))
          await delay(milliseconds: 2000)
        }
      }
    }
    if !cancelled {
      _ = try? await runProcess("/usr/bin/osascript", ["-e", "quit app \"Google Drive\""])
    }
  }

  private func setState(_ next: DriveState, problem: String? = nil) {
    state = next
    self.problem = problem
    entries = []
    marks.clear()
    usage = nil
    app.requestRender()
  }

  override func reload() async { state == .ready ? await load() : await check() }
  override var title: String { "Google Drive" }
  override var location: String { state == .ready ? crumbs.joined(separator: " / ") : "" }

  private func crumbsOf(_ path: String) async -> [String] {
    let root = root!
    var result = [Self.rootFolderName]
    if path != root {
      var parent = root
      for segment in p.split(p.relative(path, from: root)) {
        result.append(names!.shown(parent, segment, isFolder: true))
        parent = p.join(parent, segment)
      }
    }
    return result
  }

  private func listItems(_ dir: String, showHidden: Bool) throws -> [(name: String, path: String, stat: FileStat, source: LocalSource)] {
    let paths = try listDirectory(dir)
    let siblings = Set(paths.map { p.basename($0) })
    return paths.compactMap { path in
      let raw = p.basename(path)
      guard !DriveNames.isNameFile(raw), showHidden || !raw.hasPrefix(".") else { return nil }
      let stat = statPath(path)
      guard let source = localSourceOf(path, stat) else { return nil }
      return (names!.shown(dir, raw, isFolder: source.isDir, siblings: siblings), path, stat, source)
    }
  }

  override var accent: Rgb { colors.accent ?? colors.green }
  override var selection: Rgb { colors.selection ?? colors.greenDark }
  override var themeKey: ThemeKey { .drive }
  override var fileColor: Rgb { Palette.green }

  var context: PathContext { p }
  var dirPath: String { dir }

  func pathOf(_ entry: Entry) -> String { (entry.data as? LocalSource)?.path ?? defaultPathOf(entry) }

  func pathOfMark(_ mark: Mark) -> String { pathOf(mark.entry) }
  func editFile(_ path: String) async {}

  override func fetch() async throws -> [Entry] {
    guard state == .ready else { return [] }
    Task { await evictPending() }
    return sortEntries(try listItems(dir, showHidden: showHidden).map { item in
      Entry(name: item.name, isDir: item.source.isDir, size: item.source.fileSize, modified: item.stat.modified, data: item.source)
    })
  }

  override var usageLabels: [String] { showsUsed ? ["Used"] : [] }
  private var showsUsed: Bool { Appearance.current.theme(themeKey).showUsed }

  override func fetchUsage() async throws -> DiskUsage? {
    state == .ready && showsUsed ? DiskUsage(used: await apparentSize(dir)) : nil
  }

  override var canGoUp: Bool { state == .ready && dir != root }
  override var folderKey: String { dir }
  override func keyOf(_ entry: Entry) -> String { entry.isParent ? ".." : pathOf(entry) }

  func goToDir(_ path: String, focus: String? = nil) async {
    guard let root, path == root || p.isWithin(root, path) else { return }
    crumbs = await crumbsOf(path)
    dir = path
    resetCursor()
    await load(focus: focus)
  }

  func itemsIn(_ dir: String) async throws -> [String: LocalSource] {
    Dictionary(uniqueKeysWithValues: try listItems(dir, showHidden: false).map { ($0.name, $0.source) })
  }

  @discardableResult
  func place(_ dir: String, _ name: String, isFolder: Bool, _ put: (String) async throws -> Void) async throws -> String {
    try await names!.place(dir, name, isFolder: isFolder, put)
  }

  func trash(_ path: String) async throws {
    let nameFile = DriveNames.existingNameFile(of: path)
    try await moveToTrash(path)
    if let nameFile { try await moveToTrash(nameFile) }
  }

  func removeNameFile(of path: String) {
    if let nameFile = DriveNames.existingNameFile(of: path) {
      try? FileManager.default.removeItem(atPath: nameFile)
    }
  }

  private var toEvict: Set<String> = []
  private static let evictInterval = 10_000
  private var evicting = false
  private var evictTimer: OneShotTimer?
  private var evictScheduled = false

  func evictLater(_ paths: [String]) {
    toEvict.formUnion(paths)
    scheduleEvict()
  }

  private func scheduleEvict() {
    guard !evictScheduled, !toEvict.isEmpty else { return }
    evictScheduled = true
    evictTimer = OneShotTimer(milliseconds: Self.evictInterval) { [weak self] in
      self?.evictScheduled = false
      Task { await self?.evictPending() }
    }
  }

  private func evictPending() async {
    guard !evicting, !toEvict.isEmpty else { return }
    evicting = true
    let paths = Array(toEvict)
    let failed = Set(await evictLocalCopies(paths))
    for path in paths where !failed.contains(path) || !FileManager.default.fileExists(atPath: path) {
      toEvict.remove(path)
    }
    evicting = false
    scheduleEvict()
  }

  func displayOf(_ dir: String) async -> String { (await crumbsOf(dir)).joined(separator: " / ") }

  func encryptFile(_ from: String, _ to: String) async throws {
    let temp = try makeTempDir("fm-ee2e-encrypt-")
    defer { try? FileManager.default.removeItem(atPath: temp) }
    let staged = p.join(temp, "payload")
    try await format!.encrypt(from: from, to: staged, key: key!)
    try FileManager.default.moveItem(atPath: staged, toPath: to)
  }

  func decryptFile(_ from: String, _ to: String) async throws {
    let staged = p.join(p.dirname(to), ".\(p.basename(to)).fm-ee2e-partial")
    do {
      try await format!.decrypt(from: from, to: staged, key: key!)
      if lstatPath(to).type != .notFound { try await moveToTrash(to) }
      if rename(staged, to) != 0 {
        throw AppError(tr("drive_pane.cannot_move", ["path": to, "reason": String(cString: strerror(errno))]))
      }
    } catch {
      if lstatPath(staged).type != .notFound { try? FileManager.default.removeItem(atPath: staged) }
      throw error
    }
  }

  override func open(_ entry: Entry) async {
    let path = pathOf(entry)
    do {
      if entry.isDir {
        await goToDir(path)
      } else if Self.isEncrypted(path) {
        if await Self.editsInTerminal(entry.name) {
          try await editOnDrive(self, path, entry.name)
        } else {
          try await openDecrypted(path, entry.name)
        }
      } else if await shouldEditInTerminal(path) {
        await editInTerminal(app, path, workingDirectory: dir)
        await load()
      } else {
        try await openFile(path)
      }
    } catch {
      await app.showError(error)
    }
  }

  private static func editsInTerminal(_ name: String) async -> Bool {
    guard let dir = try? makeTempDir("fm-ee2e-type-") else { return false }
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let probe = p.join(dir, name)
    FileManager.default.createFile(atPath: probe, contents: nil)
    return await shouldEditInTerminal(probe)
  }

  static let videoPreviewLimit = 10 * 1024 * 1024
  func tooLargeToPreview(_ entry: Entry, _ kind: PreviewKind) -> Bool {
    kind == .video && (entry.size ?? Int.max) > Self.videoPreviewLimit
  }
  override func thumbnailNote(_ entry: Entry, _ kind: PreviewKind) -> String? {
    tooLargeToPreview(entry, kind) ? tr("tiles.too_large") : nil
  }
  override func thumbnail(_ entry: Entry, _ kind: PreviewKind) async -> NSImage? {
    (try? await preview(entry) { path in await makeThumbnail(path) }) ?? nil
  }

  func preview<T>(_ entry: Entry, _ make: (_ path: String) async throws -> T?) async throws -> T? {
    let path = pathOf(entry)
    guard Self.isEncrypted(path) else { return try await make(path) }
    let dir = try makeTempDir("fm-ee2e-preview-")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let plain = p.join(dir, "preview\(p.extension(entry.name))")
    try await format!.decrypt(from: path, to: plain, key: key!)
    return try await make(plain)
  }

  private static func isEncrypted(_ path: String) -> Bool {
    guard let handle = FileHandle(forReadingAtPath: path) else { return false }
    defer { try? handle.close() }
    return EncryptedFormat.hasMagic((try? handle.read(upToCount: EncryptedFormat.magic.count)) ?? Data())
  }

  private func openDecrypted(_ path: String, _ name: String) async throws {
    let dir = try await createOpenTemp()
    let target = p.join(dir, name)
    do {
      try await app.withProgress(tr("drive_pane.decrypting", ["name": name])) {
        try await format!.decrypt(from: path, to: target, key: key!)
      }
    } catch {
      try? FileManager.default.removeItem(atPath: dir)
      throw error
    }
    try await openFile(target)
  }

  override func up() async {
    if canGoUp { await goToDir(p.dirname(dir), focus: crumbs.last) }
  }
}

/// Google Drive のタブが使えないときの Enter。鍵ファイルがなければ用意する。
final class DriveSetup: Command {
  override var needsReady: Bool { false }

  override func run(_ c: CommandContext) async {
    guard let pane = c.pane as? DrivePane, pane.state == .noKey else { return }
    let choice = await c.app.askChoice(tr("drive_setup.title"), [tr("drive_setup.generate_title"), tr("drive_setup.paste_title")])
    let key: Data?
    switch choice {
    case 0:
      let ok = await c.app.confirm(
        tr("drive_setup.generate_title"),
        tr("drive_setup.generate_confirm", ["key_file": pane.keyFile]),
        yes: tr("drive_setup.generate_yes")
      )
      key = ok ? KeyFile.generate() : nil
    case 1:
      let text = await c.app.input(
        tr("drive_setup.paste_title"),
        message: tr("drive_setup.paste_message", ["header": KeyFile.header]),
        masked: true,
        allowNewlines: true,
        validate: { value in
          do { _ = try KeyFile.decode(value); return nil } catch { return errorMessage(error) }
        }
      )
      key = text.flatMap { try? KeyFile.decode($0) }
    default:
      key = nil
    }
    guard let key else { return }
    do {
      try await KeyFile.save(pane.keyFile, key)
    } catch {
      await c.app.showError(tr("drive_setup.save_failed", ["error": errorMessage(error)]))
      return
    }
    await pane.check()
  }
}

func makeTempDir(_ prefix: String, in parent: String = NSTemporaryDirectory()) throws -> String {
  var template = Array(p.join(parent, "\(prefix)XXXXXX").utf8CString)
  guard mkdtemp(&template) != nil else {
    throw AppError(tr("drive_pane.cannot_make_temp", ["reason": String(cString: strerror(errno))]))
  }
  return String(cString: template)
}

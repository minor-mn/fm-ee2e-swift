import Darwin
import Foundation

/// Drive の送り先フォルダー。まだないものは最初に中へ置くときに名前を暗号化して作る。
private final class DriveFolder {
  private var path: String?
  private let parent: DriveFolder?
  private let name: String

  init(path: String) { self.path = path; parent = nil; name = "" }
  init(parent: DriveFolder, name: String) { path = nil; self.parent = parent; self.name = name }

  func resolve(_ drive: DrivePane) async throws -> String {
    if let path { return path }
    let made = try await drive.place(try await parent!.resolve(drive), name, isFolder: true) { try createDirectory($0) }
    path = made
    return made
  }
}

/// Google Drive との暗号化・復号転送（G・F12）。
final class DriveTransferCommand: Command {
  init(upload: Bool) { self.upload = upload }
  let upload: Bool

  override var label: String { upload ? "Drive G →" : "Drive G ←" }
  override var writes: Bool { true }

  override func run(_ c: CommandContext) async {
    let pane = c.pane, app = c.app, drive = c.workspace.drive, local = c.workspace.local
    if drive.state != .ready { app.showStatus(tr("transfer.drive_unavailable")); return }
    if !drive.ready { app.showStatus(tr("transfer.drive_loading")); return }
    let targets = c.targets
    guard !targets.isEmpty, await local.checkWritable() else { return }
    let title = tr(upload ? "transfer.upload" : "transfer.download")
    let msg = upload
      ? tr("transfer.drive_upload_confirm", ["label": quotedLabel(targets), "location": drive.location])
      : tr("transfer.drive_download_confirm", ["label": quotedLabel(targets), "dir": local.dir])
    guard await app.confirm(title, msg, yes: title) else { return }
    let conflicts = Conflicts { path in await askConflict(app, path) }
    var items: [TransferItem] = []
    do {
      try await app.withProgress(tr("transfers.preparing")) {
        for (index, mark) in targets.enumerated() {
          do {
            if self.upload {
              let dest = drive.dirPath
              try await Self.planUpload(
                drive, local.pathOfMark(mark), mark.entry.isDir, DriveFolder(path: dest),
                try await drive.itemsIn(dest), await drive.displayOf(dest), mark.entry.name, index, conflicts, &items)
            } else {
              let dest = local.dir
              try await Self.planDownload(
                drive, drive.pathOfMark(mark), mark.entry.name, mark.entry.isDir, mark.entry.size,
                dest, try await dirNames(dest), mark.entry.name, index, conflicts, &items)
            }
          } catch is PlanCancelled {
            throw PlanCancelled()
          } catch {
            items.append(TransferItem(mark.entry.name, isDir: mark.entry.isDir, group: index) { throw error })
          }
        }
      }
    } catch { return }
    guard !items.isEmpty else { return }
    let destDisplay = upload ? "Google Drive / \(drive.location)" : local.dir
    let job = TransferJob(tr("transfers.job", ["title": title, "dest": destDisplay]), items) { job in
      for (index, mark) in targets.enumerated() where job.groupDone(index) {
        pane.marks.removeAll { _, m in m.parent == mark.parent && m.entry.name == mark.entry.name }
      }
      async let a: Void = local.load()
      async let b: Void = drive.load()
      _ = await (a, b)
    }
    c.workspace.startTransfer(job, to: upload ? drive : local)
  }

  private static func planUpload(
    _ drive: DrivePane, _ from: String, _ isDir: Bool, _ folder: DriveFolder, _ existing: [String: LocalSource],
    _ display: String, _ relative: String, _ group: Int, _ conflicts: Conflicts, _ items: inout [TransferItem]
  ) async throws {
    let name = p.basename(from)
    if isDir {
      let child: DriveFolder
      var childExisting: [String: LocalSource] = [:]
      if case let .dir(foundDir) = existing[name] {
        child = DriveFolder(path: foundDir)
        childExisting = try await drive.itemsIn(foundDir)
      } else {
        child = DriveFolder(parent: folder, name: name)
        items.append(TransferItem(relative, isDir: true, group: group) { _ = try await child.resolve(drive) })
      }
      for path in try listDirectory(from).sorted(by: { compareCodeUnits($0, $1) < 0 }) {
        if let source = localSourceOf(path, statPath(path)) {
          try await planUpload(drive, path, source.isDir, child, childExisting, "\(display) / \(name)", "\(relative)/\(p.basename(path))", group, conflicts, &items)
        }
      }
      return
    }
    var target = name
    var replaced: String?
    if case let .file(foundFile, _) = existing[name] {
      switch try await conflicts.ask("Google Drive / \(display) / \(name)") {
      case .skip: return
      case .overwrite: replaced = foundFile
      case .rename: target = uniqueName(name, Set(existing.keys))
      }
    }
    var placed: String?
    items.append(TransferItem(relative, size: statPath(from).size, group: group) {
      if placed == nil {
        let dir = try await folder.resolve(drive)
        placed = try await drive.place(dir, target, isFolder: false) { try await drive.encryptFile(from, $0) }
      }
      if let replaced, lstatPath(replaced).type != .notFound { try await drive.trash(replaced) }
      drive.evictLater([placed!])
    })
  }

  private static func planDownload(
    _ drive: DrivePane, _ from: String, _ name: String, _ isDir: Bool, _ size: Int?, _ dest: String,
    _ existing: Set<String>, _ relative: String, _ group: Int, _ conflicts: Conflicts, _ items: inout [TransferItem]
  ) async throws {
    let to = p.join(dest, name)
    if isDir {
      let exists = directoryExists(to)
      if !exists {
        items.append(TransferItem(relative, isDir: true, group: group) { if !directoryExists(to) { try createDirectory(to) } })
      }
      let childExisting = exists ? try await dirNames(to) : []
      let children = try await drive.itemsIn(from)
      for child in children.keys.sorted(by: { compareCodeUnits($0, $1) < 0 }) {
        let source = children[child]!
        try await planDownload(drive, source.path, child, source.isDir, source.fileSize, to, childExisting, "\(relative)/\(child)", group, conflicts, &items)
      }
      return
    }
    var target = to
    if existing.contains(name) {
      switch try await conflicts.ask(to) {
      case .skip: return
      case .overwrite: break
      case .rename: target = p.join(dest, uniqueName(name, existing))
      }
    }
    items.append(TransferItem(relative, size: size, group: group) { try await drive.decryptFile(from, target) })
  }
}

func DriveUpload() -> Command { DriveTransferCommand(upload: true) }
func DriveDownload() -> Command { DriveTransferCommand(upload: false) }

/// ローカルフォルダーどうし・iCloud Drive とのコピー（G・F12）。旧7クラスを1つに統合。
final class FolderCopyCommand: Command {
  init(
    label: String,
    titleKey: String,
    prepare: @escaping (CommandContext) -> Bool = { _ in true },
    endpoints: @escaping (CommandContext) -> (from: LocalPane, to: LocalPane, message: (String) -> String)
  ) {
    text = label
    self.titleKey = titleKey
    self.prepare = prepare
    self.endpoints = endpoints
  }

  private let text: String
  private let titleKey: String
  private let prepare: (CommandContext) -> Bool
  private let endpoints: (CommandContext) -> (from: LocalPane, to: LocalPane, message: (String) -> String)

  override var label: String { text }
  override var writes: Bool { true }

  override func run(_ c: CommandContext) async {
    guard prepare(c) else { return }
    let (from, to, message) = endpoints(c)
    let targets = c.targets, app = c.app, pane = c.pane
    guard !targets.isEmpty else { return }
    if URL(fileURLWithPath: from.dir).resolvingSymlinksInPath().path == URL(fileURLWithPath: to.dir).resolvingSymlinksInPath().path {
      app.showStatus(tr("transfer.same_folder"))
      return
    }
    let title = tr(titleKey)
    guard await from.checkWritable(), await to.checkWritable(), await app.confirm(title, message(quotedLabel(targets)), yes: title) else { return }
    var existing: Set<String>
    do { existing = try await dirNames(to.dir) } catch { await app.showError(error); return }
    let conflicts = Conflicts { path in await askConflict(app, path) }
    var jobs: [(mark: Mark, to: String, overwrite: Bool)] = []
    do {
      for mark in targets {
        var target = mark.entry.name, overwrite = false
        if existing.contains(target) {
          switch try await conflicts.ask(to.pathOf(mark.entry)) {
          case .skip: continue
          case .overwrite: overwrite = true
          case .rename: target = uniqueName(target, existing)
          }
        }
        existing.insert(target)
        jobs.append((mark, p.join(to.dir, target), overwrite))
      }
    } catch { return }
    guard !jobs.isEmpty else { return }
    let items = jobs.enumerated().map { index, job in
      let name = job.mark.entry.name, source = from.pathOfMark(job.mark)
      return TransferItem(name, isDir: job.mark.entry.isDir, size: job.mark.entry.size, group: index) {
        if job.overwrite && lstatPath(job.to).type != .notFound { try await moveToTrash(job.to) }
        do { try await copyPath(source, job.to) } catch {
          if lstatPath(job.to).type != .notFound { try? FileManager.default.removeItem(atPath: job.to) }
          throw error
        }
        pane.marks.removeAll { _, m in m.parent == job.mark.parent && m.entry.name == name }
      }
    }
    c.workspace.startTransfer(TransferJob(tr("transfers.job", ["title": title, "dest": to.dir]), items) { _ in await to.load() }, to: to)
  }
}

private func checkICloudReady(_ c: CommandContext) -> Bool {
  let icloud = c.workspace.icloud
  if icloud.state != .ready { c.app.showStatus(tr("transfer.icloud_unavailable")); return false }
  if !icloud.ready { c.app.showStatus(tr("transfer.icloud_loading")); return false }
  return true
}

func ICloudUpload() -> Command {
  FolderCopyCommand(label: "iCloud G →", titleKey: "transfer.upload", prepare: checkICloudReady) { c in
    (c.workspace.local, c.workspace.icloud, { tr("transfer.icloud_upload_confirm", ["label": $0, "location": c.workspace.icloud.location]) })
  }
}

func ICloudDownload() -> Command {
  FolderCopyCommand(label: "iCloud G ←", titleKey: "transfer.download", prepare: checkICloudReady) { c in
    (c.workspace.icloud, c.workspace.local, { tr("transfer.icloud_download_confirm", ["label": $0, "dir": c.workspace.local.dir]) })
  }
}

func LocalCopyToRight() -> Command {
  FolderCopyCommand(label: "Copy G →", titleKey: "transfer.copy") { c in
    (c.workspace.local, c.workspace.localRight, { tr("transfer.copy_confirm", ["label": $0, "dir": c.workspace.localRight.dir]) })
  }
}

func LocalCopyToLeft() -> Command {
  FolderCopyCommand(label: "Copy G ←", titleKey: "transfer.copy") { c in
    (c.workspace.localRight, c.workspace.local, { tr("transfer.copy_confirm", ["label": $0, "dir": c.workspace.local.dir]) })
  }
}

/// 一時ステージング経由で送受信する端（ローカルフォルダーか、RemoteShell の接続先フォルダー）。
struct StagedEndpoint {
  enum Location { case local, remote(any RemoteShell) }
  let pane: PathPane
  let dir: String
  let location: Location

  static func local(_ pane: LocalPane) -> StagedEndpoint { StagedEndpoint(pane: pane, dir: pane.dir, location: .local) }
  static func remote(_ pane: RemotePane, _ shell: any RemoteShell) -> StagedEndpoint { StagedEndpoint(pane: pane, dir: pane.dir, location: .remote(shell)) }

  var context: PathContext { if case .local = location { return p } else { return .posix } }
  func display(_ path: String) -> String { if case let .remote(s) = location { return "\(s.host):\(path)" } else { return path } }

  func listNames() async throws -> Set<String> {
    switch location {
    case .local: try await dirNames(dir)
    case let .remote(s): Set(try await s.list(dir).map(\.name))
    }
  }

  func createStaging() async throws -> String {
    switch location {
    case .local: try makeTempDir(".fm-ee2e-scp.", in: dir)
    case let .remote(s): try await s.transferTemp(dir)
    }
  }

  func removeStaging(_ path: String) async throws {
    switch location {
    case .local: try FileManager.default.removeItem(atPath: path)
    case let .remote(s): try await s.remove([path])
    }
  }

  func exists(_ path: String) async throws -> Bool {
    switch location {
    case .local: lstatPath(path).type != .notFound
    case let .remote(s): try await s.exists(path)
    }
  }

  func move(_ from: String, _ to: String) async throws {
    switch location {
    case .local: try await movePath(from, to)
    case let .remote(s): try await s.move(from, to)
    }
  }
}

/// ステージング領域経由の単一転送コマンド（SCP 全向き・多段 SSH・Container tar ストリーム統合）。
final class StagedTransferCommand: Command {
  typealias Transport = (_ from: String, _ to: String) async throws -> ProcResult

  init(label: String, title: String, resolve: @escaping (CommandContext) -> (source: StagedEndpoint, dest: StagedEndpoint, checkPane: Pane, transport: Transport)?) {
    text = label; self.title = title; self.resolve = resolve
  }

  private let text: String
  let title: String
  private let resolve: (CommandContext) -> (source: StagedEndpoint, dest: StagedEndpoint, checkPane: Pane, transport: Transport)?

  override var label: String { text }
  override var writes: Bool { true }
  private struct StagingKept: Error, CustomStringConvertible { let description: String }

  override func run(_ c: CommandContext) async {
    let pane = c.pane, app = c.app
    guard let (source, dest, checkPane, transport) = resolve(c) else { app.showStatus(tr("transfer.ssh_not_selected")); return }
    let targets = c.targets
    guard await checkPane.checkWritable(), source.pane.ready, dest.pane.ready, !targets.isEmpty else { return }
    let itemLabel = targets.count == 1 ? targets[0].entry.name : tr("command.items", ["count": targets.count])
    guard await app.confirm(title, tr("transfer.scp_confirm", ["label": itemLabel, "title": title]), yes: title) else { return }
    var existing: Set<String>
    do { existing = try await dest.listNames() } catch { await app.showError(error); return }
    let conflicts = Conflicts { path in await askConflict(app, path) }
    var jobs: [(mark: Mark, from: String, to: String, overwrite: Bool)] = []
    do {
      for mark in targets {
        var target = mark.entry.name, overwrite = false
        if existing.contains(target) {
          switch try await conflicts.ask(dest.display(dest.context.join(dest.dir, target))) {
          case .skip: continue
          case .overwrite: overwrite = true
          case .rename: target = uniqueName(target, existing)
          }
        }
        existing.insert(target)
        jobs.append((mark, source.pane.pathOfMark(mark), dest.context.join(dest.dir, target), overwrite))
      }
    } catch { return }
    guard !jobs.isEmpty else { return }
    let items = jobs.enumerated().map { index, job in
      let name = job.mark.entry.name
      return TransferItem(name, isDir: job.mark.entry.isDir, size: job.mark.entry.size, group: index) {
        try await Self.send(dest: dest, transport: transport, from: job.from, to: job.to, overwrite: job.overwrite)
        pane.marks.removeAll { _, m in m.parent == job.mark.parent && m.entry.name == name }
      }
    }
    let job = TransferJob(tr("transfers.job", ["title": title, "dest": dest.display(dest.dir)]), items) { _ in
      async let a: Void = source.pane.load()
      async let b: Void = dest.pane.load()
      _ = await (a, b)
    }
    c.workspace.startTransfer(job, to: dest.pane)
  }

  private static func send(dest: StagedEndpoint, transport: Transport, from: String, to: String, overwrite: Bool) async throws {
    let staging = try await dest.createStaging()
    var failure: (any Error)?
    var cleanStaging = true
    do {
      let payload = dest.context.join(staging, "payload"), previous = dest.context.join(staging, "previous")
      let result = try await transport(from, payload)
      try Task.checkCancellation()
      if result.exitCode != 0 {
        let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        throw SshException(message.isEmpty ? exitStatusText(result.exitCode) : message)
      }
      try await uncancelled {
        let exists = try await dest.exists(to)
        if exists && !overwrite { throw SshException(tr("transfer.created_during_transfer")) }
        if exists { try await dest.move(to, previous) }
        do { try await dest.move(payload, to) } catch {
          let moveError = error
          if exists {
            do { try await dest.move(previous, to) } catch { throw StagingKept(description: tr("transfer.replace_failed", ["previous": previous])) }
          }
          throw moveError
        }
      }
    } catch let error as StagingKept {
      cleanStaging = false; failure = error
    } catch { failure = error }
    if cleanStaging {
      do { try await uncancelled { try await dest.removeStaging(staging) } } catch {
        failure = failure ?? SshException(tr("transfer.staging_remove_failed", ["staging": staging, "error": errorMessage(error)]))
      }
    }
    if let failure { throw failure }
  }
}

func makeScpUpload(label: String = "SCP G →", localPane: @escaping (CommandContext) -> LocalPane, sshPane: @escaping (CommandContext) -> SshPane) -> Command {
  StagedTransferCommand(label: label, title: tr("transfer.upload")) { c in
    let local = localPane(c), remotePane = sshPane(c)
    guard let ssh = remotePane.sshConnection else { return nil }
    return (.local(local), .remote(remotePane, ssh), local, { from, to in
      let (prog, args) = try ssh.scpCommand(from, try ssh.remote(to))
      return try await runProcess(prog, args)
    })
  }
}

func makeScpDownload(label: String = "SCP G ←", sshPane: @escaping (CommandContext) -> SshPane, localPane: @escaping (CommandContext) -> LocalPane) -> Command {
  StagedTransferCommand(label: label, title: tr("transfer.download")) { c in
    let local = localPane(c), remotePane = sshPane(c)
    guard let ssh = remotePane.sshConnection else { return nil }
    return (.remote(remotePane, ssh), .local(local), local, { from, to in
      let (prog, args) = try ssh.scpCommand(try ssh.remote(from), to)
      return try await runProcess(prog, args)
    })
  }
}

func makeViaScpTransfer(uploadToRight: Bool) -> Command {
  StagedTransferCommand(label: uploadToRight ? "SCP G →" : "SCP G ←", title: tr(uploadToRight ? "transfer.copy_right" : "transfer.copy_left")) { c in
    let leftPane = c.workspace.sshLeft, rightPane = c.workspace.ssh
    guard let rightSsh = rightPane.sshConnection, let via = rightSsh.via else { return nil }
    if uploadToRight {
      return (.remote(leftPane, via), .remote(rightPane, rightSsh), leftPane, { from, to in
        let (prog, args) = try rightSsh.scpCommand(from, try rightSsh.remote(to))
        return try await runProcess(prog, args)
      })
    }
    return (.remote(rightPane, rightSsh), .remote(leftPane, via), leftPane, { from, to in
      let (prog, args) = try rightSsh.scpCommand(try rightSsh.remote(from), to)
      return try await runProcess(prog, args)
    })
  }
}

func LocalScp() -> Command { makeScpUpload(localPane: { $0.workspace.local }, sshPane: { $0.workspace.ssh }) }
func SshScp() -> Command { makeScpDownload(sshPane: { $0.workspace.ssh }, localPane: { $0.workspace.local }) }
func LeftSshScp() -> Command { makeViaScpTransfer(uploadToRight: true) }
func RightSshScp() -> Command { makeViaScpTransfer(uploadToRight: false) }
func LeftSshDownload() -> Command { makeScpDownload(label: "SCP G →", sshPane: { $0.workspace.sshLeft }, localPane: { $0.workspace.localRight }) }
func RightLocalUpload() -> Command { makeScpUpload(label: "SCP G ←", localPane: { $0.workspace.localRight }, sshPane: { $0.workspace.sshLeft }) }

private func directoryExists(_ path: String) -> Bool { statPath(path).type == .directory }

private func createDirectory(_ path: String) throws {
  if mkdir(path, 0o777) != 0 {
    let code = errno
    if code == EEXIST && directoryExists(path) { return }
    throw FileSystemException("Creation failed: \(String(cString: strerror(code)))", path)
  }
}

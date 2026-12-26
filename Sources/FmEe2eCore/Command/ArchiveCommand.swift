/// 対象を形式と名前を聞いて開いているフォルダーに圧縮する（Z・Shift+F1）。
final class CompressCommand: Command {
  init(
    formats: @escaping (CommandContext) async throws -> [ArchiveFormat],
    unavailable: @escaping (CommandContext) -> String = { _ in tr("archive_command.unavailable") },
    place: @escaping (CommandContext) -> String,
    existing: @escaping (CommandContext) async throws -> Set<String>,
    compress: @escaping (CommandContext, [Mark], String, ArchiveFormat, @escaping ArchiveProgress) async throws -> Void
  ) {
    self.formats = formats; self.unavailable = unavailable; self.place = place; self.existing = existing; self.compress = compress
  }

  private let formats: (CommandContext) async throws -> [ArchiveFormat]
  private let unavailable: (CommandContext) -> String
  private let place: (CommandContext) -> String
  private let existing: (CommandContext) async throws -> Set<String>
  private let compress: (CommandContext, [Mark], String, ArchiveFormat, @escaping ArchiveProgress) async throws -> Void
  override var writes: Bool { true }

  override func run(_ c: CommandContext) async {
    let pane = c.pane, targets = c.targets, app = c.app
    guard !targets.isEmpty else { return }
    do {
      let available = try await app.withProgress(tr("archive_command.checking")) { try await self.formats(c) }
      guard !available.isEmpty else { await app.showError(unavailable(c)); return }
      guard let choice = await app.askChoice(tr("archive_command.format_title"), available.map(\.label)) else { return }
      let format = available[choice]
      guard let name = await askName(
        app, tr("archive_command.compress_title"),
        message: tr("archive_command.compress_message", ["count": targets.count, "place": place(c)]),
        initial: "\(targets[0].entry.name)\(format.extension)", existing: try await existing(c)
      ) else { return }
      do {
        try await app.withUpdatingProgress(tr("archive_command.compressing")) { update in
          try await self.compress(c, targets, name, format) { done, total, item in
            update(tr("archive_command.compressing_count", ["done": done, "total": total, "name": item]))
          }
        }
        pane.marks.clear()
      } catch is CancellationError {
        app.showStatus(tr("archive_command.compress_cancelled", ["name": name]))
      } catch { await app.showError(error) }
      await pane.load(focus: name)
    } catch { await app.showError(error) }
  }
}

func LocalCompress() -> Command {
  CompressCommand(formats: { _ in ArchiveFormat.allCases }, place: { ($0.pane as! LocalPane).dir }, existing: { try await dirNames(($0.pane as! LocalPane).dir) }) { c, targets, name, format, progress in
    let pane = c.pane as! LocalPane
    try await compressPaths(targets.map(pane.pathOfMark), p.join(pane.dir, name), format, progress: progress)
  }
}

func SshCompress() -> Command {
  CompressCommand(
    formats: { try await ($0.pane as! RemotePane).ssh!.archiveFormats() },
    unavailable: { tr("archive_command.ssh_unavailable", ["host": ($0.pane as! RemotePane).ssh!.host]) },
    place: { ($0.pane as! RemotePane).location },
    existing: { ($0.pane as! RemotePane).names }
  ) { c, targets, name, format, _ in
    let pane = c.pane as! RemotePane
    try await pane.ssh!.compress(targets.map(pane.pathOfMark), PathContext.posix.join(pane.dir, name), format)
  }
}

typealias OpenedArchive = (items: [ArchiveItem], extractAll: (_ keepExisting: Bool, _ progress: @escaping ArchiveProgress) async throws -> Void)

/// 対象の圧縮ファイルを開いているフォルダーに展開する（U・Shift+F2）。
final class ExtractCommand: Command {
  init(place: @escaping (CommandContext) -> String, existing: @escaping (CommandContext) async throws -> Set<String>, open: @escaping (CommandContext, Mark) async throws -> OpenedArchive) {
    self.place = place; self.existing = existing; self.open = open
  }

  private let place: (CommandContext) -> String
  private let existing: (CommandContext) async throws -> Set<String>
  private let open: (CommandContext, Mark) async throws -> OpenedArchive
  override var writes: Bool { true }
  override var single: Bool { true }

  override func run(_ c: CommandContext) async {
    guard let target = c.targets.first, !target.entry.isDir, isBrowsableArchive(target.entry.name) else { return }
    let pane = c.pane, entry = target.entry, app = c.app
    do {
      let archive = try await app.withProgress(tr("archive_command.reading", ["name": entry.name])) { try await self.open(c, target) }
      let names = try await existing(c)
      let clashes = archiveChildren(archive.items, "").filter { names.contains($0.name) }.map(\.name)
      var keepExisting = false
      if clashes.isEmpty {
        guard await app.confirm(tr("archive_command.extract_title"), tr("archive_command.extract_confirm", ["name": entry.name, "place": place(c)]), yes: tr("archive_command.extract_yes")) else { return }
      } else {
        let shown = clashes.prefix(5).joined(separator: tr("archive_command.name_separator")) + (clashes.count > 5 ? tr("archive_command.clash_more") : "")
        guard let choice = await app.askChoice(tr("archive_command.clash_title", ["names": shown]), [tr("archive_command.overwrite"), tr("archive_command.keep_existing")]) else { return }
        keepExisting = choice == 1
      }
      try await app.withUpdatingProgress(tr("archive_command.extracting", ["name": entry.name])) { update in
        try await archive.extractAll(keepExisting) { done, total, item in
          update(tr("archive_command.extracting_count", ["archive": entry.name, "done": done, "total": total, "name": item]))
        }
      }
    } catch is CancellationError {
      app.showStatus(tr("archive_command.extract_cancelled", ["name": entry.name]))
    } catch { await app.showError(error) }
    await pane.load(focus: entry.name)
  }
}

func LocalExtract() -> Command {
  ExtractCommand(place: { ($0.pane as! LocalPane).dir }, existing: { try await dirNames(($0.pane as! LocalPane).dir) }) { c, target in
    let pane = c.pane as! LocalPane, archive = pane.pathOfMark(target), items = try await listArchive(archive)
    return (items, { keep, progress in try await extractArchive(archive, items, pane.dir, keepExisting: keep, progress: progress) })
  }
}

func SshExtract() -> Command {
  ExtractCommand(place: { ($0.pane as! RemotePane).location }, existing: { ($0.pane as! RemotePane).names }) { c, target in
    let pane = c.pane as! RemotePane, archive = try await RemoteArchive.open(pane.ssh!, pane.pathOfMark(target))
    return (archive.items, { keep, _ in try await archive.extractAll(pane.dir, keepExisting: keep) })
  }
}

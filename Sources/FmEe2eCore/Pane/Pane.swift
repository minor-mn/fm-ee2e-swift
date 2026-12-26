import AppKit

/// 一覧の1行。
final class Entry {
  init(
    name: String, isDir: Bool, size: Int? = nil, modified: Date? = nil,
    executable: Bool = false, mode: Int? = nil, isLink: Bool = false, data: Any
  ) {
    self.name = name
    self.isDir = isDir
    self.size = size
    self.modified = modified
    self.executable = executable
    self.mode = mode
    self.isLink = isLink
    self.data = data
  }

  let name: String
  let isDir: Bool
  let mode: Int?
  let executable: Bool
  let isLink: Bool
  let size: Int?
  let modified: Date?
  let data: Any

  static let parent = Entry(name: "..", isDir: true, data: ())
  var isParent: Bool { self === Entry.parent }
}

struct Ownership {
  init(_ owner: String, _ group: String, _ permissions: String, linkTarget: String? = nil) {
    self.owner = owner
    self.group = group
    self.permissions = permissions
    self.linkTarget = linkTarget
  }

  let owner: String
  let group: String
  let permissions: String
  let linkTarget: String?
}

struct Mark {
  init(_ entry: Entry, _ parent: String) {
    self.entry = entry
    self.parent = parent
  }

  let entry: Entry
  let parent: String
}

nonisolated func compareCodeUnits(_ a: String, _ b: String) -> Int {
  var ia = a.utf16.makeIterator()
  var ib = b.utf16.makeIterator()
  while true {
    switch (ia.next(), ib.next()) {
    case (nil, nil): return 0
    case (nil, _): return -1
    case (_, nil): return 1
    case let (x?, y?) where x != y: return x < y ? -1 : 1
    default: continue
    }
  }
}

enum EntrySortOrder { case name, dateDescending }

func compareEntries(_ a: Entry, _ b: Entry, order: EntrySortOrder = .name) -> Int {
  if a.isParent != b.isParent { return a.isParent ? -1 : 1 }
  if a.isDir != b.isDir { return a.isDir ? -1 : 1 }
  if order == .dateDescending {
    switch (a.modified, b.modified) {
    case let (da?, db?) where da != db: return da > db ? -1 : 1
    case (_?, nil): return -1
    case (nil, _?): return 1
    default: break
    }
  }
  let ci = compareCodeUnits(a.name.lowercased(), b.name.lowercased())
  return ci != 0 ? ci : compareCodeUnits(a.name, b.name)
}

struct OrderedMap<K: Hashable, V> {
  private(set) var keys: [K] = []
  private var storage: [K: V] = [:]

  var isEmpty: Bool { keys.isEmpty }
  var count: Int { keys.count }
  var values: [V] { keys.map { storage[$0]! } }

  subscript(key: K) -> V? {
    get { storage[key] }
    set {
      if let newValue {
        if storage.updateValue(newValue, forKey: key) == nil { keys.append(key) }
      } else {
        removeValue(forKey: key)
      }
    }
  }

  func containsKey(_ key: K) -> Bool { storage[key] != nil }

  @discardableResult
  mutating func removeValue(forKey key: K) -> V? {
    guard let value = storage.removeValue(forKey: key) else { return nil }
    keys.removeAll { $0 == key }
    return value
  }

  mutating func removeAll(where test: (K, V) -> Bool) {
    keys.removeAll { key in
      guard test(key, storage[key]!) else { return false }
      storage.removeValue(forKey: key)
      return true
    }
  }

  mutating func clear() {
    keys.removeAll()
    storage.removeAll()
  }
}

enum PaneSide { case left, right }

/// 基底ペイン。カーソル・スクロール・マーク・読み込み・描画・共通キーマップを担う。
/// すべての個別ペインは LeftPane または RightPane を経由して継承する。
class Pane {
  init(_ app: App) { self.app = app }

  let app: App
  var entries: [Entry] = []
  var cursor = 0
  var scroll = 0
  var marks = OrderedMap<String, Mark>()
  var loading = false
  var error: (any Error)?
  private var generation = 0
  var usage: DiskUsage?
  private(set) var visibleRows = 0

  var title: String {
    if let s = self as? SshPane { return s.sshTitle }
    if let c = self as? ContainerPane { return c.containerTitle }
    if self is TransfersPane { return tr("transfers.title") }
    if self is LocalPane { return "Local" }
    return ""
  }

  var location: String {
    if let s = self as? SshPane { return s.sshLocation }
    if let c = self as? ContainerPane { return c.containerLocation }
    if let l = self as? LocalPane { return l.localLocation }
    return ""
  }

  var themeKey: ThemeKey {
    if self is SshPane { return .ssh }
    if self is ContainerPane { return .container }
    if self is LocalPane { return .local }
    return .defaults
  }

  var colors: ThemeColors { Appearance.current.theme(themeKey).colors }

  var accent: Rgb {
    if self is SshPane { return colors.accent ?? colors.cyan }
    if self is ContainerPane { return colors.accent ?? colors.orange }
    if self is TransfersPane { return colors.accent ?? colors.lime }
    if self is LocalPane { return colors.accent ?? colors.purple }
    return colors.outline
  }

  var selection: Rgb {
    if self is SshPane { return colors.selection ?? colors.cyanDark }
    if self is ContainerPane { return colors.selection ?? colors.orangeDark }
    return colors.selection ?? colors.selected
  }

  var usageLabels: [String] {
    if let c = self as? ContainerPane { return c.containerUsageLabels }
    if self is TransfersPane { return [] }
    return ["Total", "Used", "Free"]
  }

  var memory: MemoryUsage? {
    if self is RemotePane { return usage?.memory }
    if self is LocalPane { return memoryUsage() }
    return nil
  }

  var headerText: String? { (self as? TransfersPane)?.browser.headerText }
  var headerFields: [[(String, String)]]? { (self as? ContainerPane)?.containerHeaderFields }

  var placeholder: [String]? {
    if let s = self as? SshPane { return s.sshState.message }
    if let c = self as? ContainerPane { return c.containerState.notice }
    return nil
  }

  var keepsEntriesWhileLoading: Bool { false }

  func fetch() async throws -> [Entry] {
    if let s = self as? SshPane { return try await s.performSshFetch() }
    if let c = self as? ContainerPane { return try await c.performContainerFetch() }
    if let l = self as? LocalPane { return try await l.localFetch() }
    if let t = self as? TransfersPane { return t.browser.rows() }
    return []
  }

  var canGoUp: Bool {
    if let r = self as? RemotePane { return r.remoteCanGoUp }
    if let l = self as? LocalPane { return l.found == nil && (l.inArchive || p.dirname(l.dir) != l.dir) }
    return false
  }

  func fetchUsage() async throws -> DiskUsage? {
    if let r = self as? RemotePane { return try await r.ssh?.usage(r.dir) }
    if let l = self as? LocalPane { return try await l.localFetchUsage() }
    return nil
  }

  func ownershipOf(_ entry: Entry) -> Ownership? {
    if let r = self as? RemotePane { return r.remoteOwnership(of: entry) }
    if let l = self as? LocalPane { return l.localOwnership(of: entry) }
    return nil
  }

  var current: Entry? {
    guard !entries.isEmpty else { return nil }
    let entry = entries[min(max(cursor, 0), entries.count - 1)]
    return tiled && !tileable(entry) ? nil : entry
  }

  var folderKey: String {
    if let c = self as? ContainerPane, c.ssh == nil { return "container-list" }
    if let r = self as? RemotePane { return r.remoteFolderKey }
    if let l = self as? LocalPane { return l.localFolderKey }
    return ""
  }

  func keyOf(_ entry: Entry) -> String {
    if let t = entry.data as? ContainerTarget { return "container:\(t.name)" }
    if let r = self as? RemotePane { return entry.data is RemoteEntry ? r.pathOf(entry) : "\(folderKey)/\(entry.name)" }
    if let l = self as? LocalPane { return l.pathOf(entry) }
    if self is TransfersPane { return "\(ObjectIdentifier(entry.data as AnyObject).hashValue)" }
    return "\(folderKey)/\(entry.name)"
  }

  func isMarked(_ entry: Entry) -> Bool { !entry.isParent && marks.containsKey(keyOf(entry)) }

  func targetsFor(includeParent: Bool = false) -> [Mark] {
    !marks.isEmpty ? marks.values : cursorTargets(includeParent: includeParent)
  }

  func cursorTargets(includeParent: Bool = false) -> [Mark] {
    guard let entry = current, !entry.isParent || includeParent else { return [] }
    return [markFor(entry)]
  }

  func markFor(_ entry: Entry) -> Mark { (self as? PathPane)?.foundMarkFor(entry) ?? Mark(entry, folderKey) }
  var targetMarks: [Mark] { targetsFor() }
  var marksElsewhere: Int { marks.values.filter { $0.parent != folderKey }.count }

  func load(focus: String? = nil) async {
    generation += 1
    let generation = generation
    let keep = focus ?? current?.name
    loading = true
    error = nil
    app.requestRender()
    Task {
      let value = try? await fetchUsage()
      if generation == self.generation {
        usage = value
        app.requestRender()
      }
    }
    do {
      let list = try await fetch()
      guard generation == self.generation else { return }
      entries = (canGoUp ? [Entry.parent] : []) + list
      refreshMarks(list)
      let index = keep.flatMap { name in entries.firstIndex { $0.name == name } }
      cursor = index ?? min(max(cursor, 0), entries.isEmpty ? 0 : entries.count - 1)
      if !entries.isEmpty { cursor = nearestSelectable(cursor, 1) }
      if tiled { snapToTile() }
    } catch {
      guard generation == self.generation else { return }
      entries = []
      self.error = error
    }
    if generation == self.generation {
      loading = false
      app.requestRender()
    }
  }

  func open(_ entry: Entry) async {
    if let s = self as? SshPane { await s.performSshOpen(entry); return }
    if let c = self as? ContainerPane { await c.performContainerOpen(entry); return }
    if let l = self as? LocalPane { await l.open(entry, editFrame: .panel) }
  }

  func up() async {
    if let r = self as? RemotePane { await r.remoteUp(); return }
    if let l = self as? LocalPane { await l.performLocalUp() }
  }

  func resetCursor() {
    cursor = 0
    scroll = 0
  }

  func selectable(_ entry: Entry) -> Bool {
    !(entry.data is ContainerSection) && ((self as? PathPane)?.foundSelectable(entry) ?? true)
  }

  func move(_ delta: Int) {
    guard !entries.isEmpty else { return }
    if tiled {
      let tiles = tileIndices
      if !tiles.isEmpty {
        let pos = tiles.firstIndex(of: cursor) ?? 0
        cursor = tiles[min(max(pos + delta, 0), tiles.count - 1)]
      }
      return
    }
    cursor = nearestSelectable(min(max(cursor + delta, 0), entries.count - 1), delta < 0 ? -1 : 1)
  }

  private func nearestSelectable(_ from: Int, _ step: Int) -> Int {
    for s in [step, -step] {
      var i = from
      while i >= 0 && i < entries.count {
        if selectable(entries[i]) { return i }
        i += s
      }
    }
    return cursor
  }

  private func refreshMarks(_ list: [Entry]) {
    var byKey: [String: Entry] = [:]
    for e in list { byKey[keyOf(e)] = e }
    let folder = folderKey
    marks.removeAll { _, mark in mark.parent == folder && byKey[keyOf(mark.entry)] == nil }
    for key in marks.keys {
      if let fresh = byKey[key] { marks[key] = markFor(fresh) }
    }
  }

  var canMark: Bool {
    if let c = self as? ContainerPane { return c.ssh == nil || !c.inArchive }
    if let s = self as? SshPane { return s.ssh != nil && !s.inArchive }
    if let l = self as? LocalPane { return !l.inArchive }
    return true
  }

  func markable(_ entry: Entry) -> Bool {
    if entry.data is ContainerTarget { return true }
    if entry.data is ContainerSection { return false }
    if let r = self as? RemotePane { return entry.data is RemoteEntry && r.foundMarkable(entry) }
    return (self as? PathPane)?.foundMarkable(entry) ?? true
  }

  private func toggle(_ entry: Entry) {
    guard !entry.isParent, canMark, markable(entry) else { return }
    let key = keyOf(entry)
    if marks.removeValue(forKey: key) == nil { marks[key] = markFor(entry) }
  }

  func toggleMark() {
    guard let entry = current else { return }
    toggle(entry)
    move(1)
  }

  func invertMarks() {
    for entry in entries where !tiled || tileable(entry) { toggle(entry) }
  }

  // ---- タイル表示（Ctrl+T） ----

  private var tileOn = false
  var tiled: Bool { tileOn && canTile }

  var canTile: Bool {
    if let r = self as? RemotePane { return r.ssh != nil && r.found == nil }
    if let l = self as? LocalPane { return l.found == nil }
    return false
  }

  func tileable(_ entry: Entry) -> Bool {
    let ok = canTile && !entry.isDir && !entry.isParent && previewKindOf(entry.name) != nil
    return self is RemotePane ? (ok && entry.data is RemoteEntry) : ok
  }

  var tileIndices: [Int] { entries.indices.filter { tileable(entries[$0]) } }
  private(set) var tileColumns = 1
  private var tileScroll = 0
  private lazy var tileImages = TileImages(app)

  func toggleTiles() {
    tileOn.toggle()
    if tiled { snapToTile() }
  }

  fileprivate func snapToTile() {
    guard cursor >= 0, cursor < entries.count, !tileable(entries[cursor]) else { return }
    if let next = entries.indices.first(where: { $0 > cursor && tileable(entries[$0]) })
      ?? entries.indices.last(where: { $0 < cursor && tileable(entries[$0]) })
    {
      cursor = next
    }
  }

  func thumbnail(_ entry: Entry, _ kind: PreviewKind) async -> NSImage? {
    if let r = self as? RemotePane { return await r.remoteThumbnail(entry, kind) }
    if let l = self as? LocalPane { return (try? await l.preview(entry) { await makeThumbnail($0) }) ?? nil }
    return nil
  }

  func thumbnailNote(_ entry: Entry, _ kind: PreviewKind) -> String? {
    self is RemotePane && kind == .video ? tr("tiles.video_unavailable") : nil
  }

  private static let tileWidth = 22
  private static let tileHeight = 11

  private func drawTiles(_ screen: Screen, _ x: Int, _ y: Int, _ width: Int, _ rows: Int, focused: Bool) {
    let bg = Style()
    let tiles = tileIndices
    if tiles.isEmpty {
      visibleRows = rows
      screen.text(x + 1, y, tr("tiles.empty"), bg.copyWith(fg: Palette.muted))
      return
    }
    let columns = max(1, width / Self.tileWidth)
    let tileW = width / columns
    let tileH = max(3, min(rows, Self.tileHeight))
    let visibleTileRows = max(1, rows / tileH)
    tileColumns = columns
    visibleRows = columns * visibleTileRows
    let rowCount = (tiles.count + columns - 1) / columns
    let cursorRow = (tiles.firstIndex(of: cursor) ?? 0) / columns
    tileScroll = fitScroll(cursor: cursorRow, scroll: tileScroll, length: rowCount, rows: visibleTileRows)
    var wanted: [(id: String, make: () async -> NSImage?)] = []
    var placed: [(x: Int, y: Int, entry: Entry)] = []
    for row in 0..<visibleTileRows {
      for column in 0..<columns {
        let index = (tileScroll + row) * columns + column
        guard index < tiles.count else { break }
        let entry = entries[tiles[index]]
        let kind = previewKindOf(entry.name)!
        let (tx, ty) = (x + column * tileW, y + row * tileH)
        placed.append((tx, ty, entry))
        let style = tiles[index] == cursor ? bg.copyWith(bg: colors.cursorBackground(selection, focused: focused)) : bg
        screen.fill(tx, ty, tileW - 1, tileH - 1, style)
        let marked = isMarked(entry)
        screen.text(tx, ty, marked ? "[x]" : "[ ]", style.copyWith(fg: Palette.marked, bold: true))
        screen.text(tx + 4, ty, truncate(entry.name, max(0, tileW - 5)), style.copyWith(fg: marked ? Palette.marked : fileColor, bold: marked))
        let (ix, iy, iw, ih) = (tx + 1, ty + 1, max(1, tileW - 3), max(1, tileH - 2))
        let muted = style.copyWith(fg: Palette.muted)
        if let note = thumbnailNote(entry, kind) {
          screen.text(ix, iy, truncate(note, iw), muted)
          continue
        }
        let id = "\(keyOf(entry))|\(entry.size.map(String.init) ?? "null")|\(entry.modified.map { "\($0.timeIntervalSince1970)" } ?? "null")"
        switch tileImages.image(id) {
        case .some(.some(let image)):
          screen.images.append(ScreenImage(ix, iy, iw, ih, image, badge: kind == .video ? "🎬" : "🪟"))
        case .some(.none):
          screen.text(ix, iy, truncate(tr("preview_overlay.unavailable"), iw), muted)
        case .none:
          screen.text(ix, iy, truncate(tr("preview_overlay.loading"), iw), muted)
          wanted.append((id, { [weak self] in await self?.thumbnail(entry, kind) ?? nil }))
        }
      }
    }
    tileImages.request(wanted)
    if dragsFiles {
      screen.filesAt = { [weak self] cx, cy in
        guard let self, let tile = placed.first(where: { cx >= $0.x && cx < $0.x + tileW && cy >= $0.y && cy < $0.y + tileH }) else { return nil }
        return dragPaths(tile.entry)
      }
    }
    if rowCount > visibleTileRows {
      let thumb = Int((Double(tileScroll) / Double(rowCount - visibleTileRows) * Double(rows - 1)).rounded())
      screen.text(x + width, y + thumb, "┃", bg.copyWith(fg: accent))
    }
  }

  // ---- 描画 ----

  var fileColor: Rgb { Palette.text }

  func draw(_ screen: Screen, _ x: Int, _ y: Int, _ w: Int, _ h: Int, focused: Bool, accentBorder: Bool) {
    if let t = self as? TransfersPane, t.needsRefresh { t.refresh() }
    let bg = Style()
    screen.box(
      x, y, w, h, bg.copyWith(fg: accentBorder ? accent : Palette.outline),
      title: title, titleStyle: bg.copyWith(fg: accent, bold: focused)
    )
    screen.text(x + 1, y + 1, truncateLeft(location, w - 2), bg.copyWith(fg: Palette.location))
    drawBody(screen, x + 1, y + 2, w - 2, h - 3, focused: focused)
  }

  func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ width: Int, _ rows: Int, focused: Bool) {
    (self as? ContainerPane)?.updateWidestDetail()
    visibleRows = rows
    let bg = Style()
    if let placeholder {
      var row = 0
      for paragraph in placeholder.flatMap({ $0.components(separatedBy: "\n") }) {
        let links = TerminalModal.urls(in: paragraph)
        var offset = 0
        for line in wrap(paragraph, width - 2) {
          if row >= rows { return }
          var col = x + 1
          for cell in cells(line) {
            let link = links.first { $0.range.contains(offset) }?.url
            col += screen.text(col, y + row, cell, link == nil ? bg : bg.copyWith(underline: true, link: link))
            offset += cell.utf16.count
          }
          row += 1
        }
      }
      return
    }
    if loading && !(keepsEntriesWhileLoading && !entries.isEmpty) {
      screen.text(x + 1, y, tr("pane.loading"), bg.copyWith(fg: Palette.muted))
      return
    }
    if let error {
      let lines = wrap(tr("pane.load_failed", ["message": errorMessage(error)]), width - 2)
      for i in 0..<max(0, min(lines.count, rows - 2)) {
        screen.text(x + 1, y + i, lines[i], bg.copyWith(fg: Palette.error))
      }
      screen.text(x + 1, y + min(lines.count, rows - 2) + 1, tr("pane.reload_hint"), bg.copyWith(fg: Palette.muted))
      return
    }
    if tiled {
      drawTiles(screen, x, y, width, rows, focused: focused)
      return
    }
    if entries.isEmpty {
      screen.text(x + 1, y, tr("pane.empty_folder"), bg.copyWith(fg: Palette.muted))
      return
    }
    scroll = fitScroll(cursor: cursor, scroll: scroll, length: entries.count, rows: rows)
    var i = 0
    while i < rows && scroll + i < entries.count {
      let index = scroll + i
      let entry = entries[index]
      let style = index == cursor ? bg.copyWith(bg: colors.cursorBackground(selection, focused: focused)) : bg
      screen.fill(x, y + i, width, 1, style)
      drawRow(screen, entry, x, y + i, width, style, marked: isMarked(entry))
      i += 1
    }
    if dragsFiles {
      let first = scroll
      screen.filesAt = { [weak self] cx, cy in
        guard let self, cx >= x, cx < x + width, cy >= y, cy < y + rows, first + cy - y < entries.count else { return nil }
        return dragPaths(entries[first + cy - y])
      }
    }
    if entries.count == 1 && entries[0].isParent && rows > 1 {
      screen.text(x + 2, y + 1, tr("pane.empty_folder"), bg.copyWith(fg: Palette.muted))
    }
    if entries.count > rows {
      let thumb = Int((Double(scroll) / Double(entries.count - rows) * Double(rows - 1)).rounded())
      screen.text(x + width, y + thumb, "┃", bg.copyWith(fg: accent))
    }
  }

  func drawRow(_ screen: Screen, _ entry: Entry, _ x: Int, _ y: Int, _ width: Int, _ style: Style, marked: Bool) {
    if let s = self as? SshPane { s.drawSshRow(screen, entry, x, y, width, style, marked: marked); return }
    if let c = self as? ContainerPane { c.drawContainerRow(screen, entry, x, y, width, style, marked: marked); return }
    if let t = self as? TransfersPane { t.drawTransfersRow(screen, entry, x, y, width, style, marked: marked); return }
    if let path = self as? PathPane { path.drawFoundOrStandardRow(screen, entry, x, y, width, style, marked: marked); return }
    drawStandardRow(screen, entry, x, y, width, style, marked: marked)
  }

  func drawStandardRow(_ screen: Screen, _ entry: Entry, _ x: Int, _ y: Int, _ width: Int, _ style: Style, marked: Bool) {
    let showDate = width >= 50
    let nameWidth = width - 2 - 1 - 9 - (showDate ? 15 : 0) - 1
    let nameColor =
      marked ? Palette.marked
      : entry.isLink ? Palette.symlink
      : entry.executable ? Palette.executable
      : !entry.isParent && entry.name.hasPrefix(".") ? Palette.hidden
      : entry.isDir ? Palette.directory : fileColor
    screen.text(x, y, marked ? "*" : " ", style.copyWith(fg: Palette.marked, bold: true))
    screen.text(
      x + 2, y, truncate(entry.isDir && !entry.isParent ? "\(entry.name)/" : entry.name, nameWidth),
      style.copyWith(fg: nameColor, bold: marked)
    )
    let size = entry.isParent ? "<UP>" : entry.isDir ? "<DIR>" : (entry.size.map(formatBytes) ?? "")
    let col = x + 2 + nameWidth + 1
    screen.text(col, y, padLeft(size, 9), style.copyWith(fg: Palette.muted))
    if showDate, let modified = entry.modified {
      screen.text(col + 10, y, formatDate(modified), style.copyWith(fg: Palette.muted))
    }
  }

  // ---- 操作の前提 ----

  var ready: Bool { !loading && error == nil && placeholder == nil }
  var readOnly: Bool { (self as? LocalPane)?.inArchive ?? (self as? RemotePane)?.inArchive ?? false }

  func checkWritable() async -> Bool {
    if let r = self as? RemotePane { return await r.checkRemoteWritable() }
    if let l = self as? LocalPane { return await l.checkLocalWritable() }
    return true
  }

  func reload() async {
    if let c = self as? ContainerPane { await c.performContainerReload(); return }
    if let r = self as? RemotePane { await r.reloadRemoteArchiveIfNeeded(); await load(); return }
    if let l = self as? LocalPane { l.forgetArchiveList(); await load(); return }
    await load()
  }

  // ---- 基底ペインのキーマップ ----

  func keyMap(in workspace: Workspace) -> KeyMap {
    var map = KeyMap()
    buildKeyMap(&map, in: workspace)
    return map
  }

  func bindCursorMovement(_ map: inout KeyMap) {
    map.bind(.up) { p, _ in p.move(p.tiled ? -p.tileColumns : -1) }
    map.bind(.down) { p, _ in p.move(p.tiled ? p.tileColumns : 1) }
    map.bind(.pageUp) { p, _ in p.move(-max(1, p.visibleRows)) }
    map.bind(.pageDown) { p, _ in p.move(max(1, p.visibleRows)) }
    map.bind(.home) { p, _ in p.move(-p.entries.count) }
    map.bind(.end) { p, _ in p.move(p.entries.count) }
    if tiled {
      map.bind(.left) { p, _ in p.move(-1) }
      map.bind(.right) { p, _ in p.move(1) }
    }
  }

  func bindMarking(_ map: inout KeyMap, allowInvert: Bool = true) {
    map.bind(.char(" "), .char("　"), label: tr("main_view.keys.mark"), available: { $0.canMark }) { p, w in
      p.toggleMark()
      w.clearOtherMarks(p)
    }
    if allowInvert {
      map.bind(.char("*"), available: { $0.canMark }) { p, w in
        p.invertMarks()
        w.clearOtherMarks(p)
      }
    }
  }

  func buildKeyMap(_ map: inout KeyMap, in workspace: Workspace) {
    bindCursorMovement(&map)
    bindMarking(&map)
    map.bind(.char("h"), .char("?"), command: BlockCommand("Help") { c in await c.workspace.showHelp() }, label: "Help")
    map.bindDynamic(.char("v"), label: { [weak workspace] _ in "View [\((workspace?.previewOn ?? false) ? "On" : "Off")]" }, highlight: "V") { _, w in
      w.previewOn.toggle()
    }
    if let label = escapeLabel {
      map.bind(.escape, command: BlockCommand(label) { c in await c.pane.closeByEscape() }, label: label)
    }
  }

  func bindSideNavigation(_ map: inout KeyMap, in workspace: Workspace) {
    if !tiled {
      map.bind(.left, label: tr("main_view.keys.switch_pane")) { _, w in w.focusSide(right: false) }
      map.bind(.right, label: tr("main_view.keys.switch_pane")) { _, w in w.focusSide(right: true) }
    }
    map.bind(.tab, label: tr("main_view.keys.tab")) { _, w in w.switchRightTab() }
    map.bind(.backTab, label: tr("main_view.keys.left_tab"), available: { [weak workspace] _ in workspace?.canSwitchLeftTab == true }) { _, w in
      w.switchLeftTab()
    }
  }

  var bindsCrossPaneTransfer: Bool { !(self is TransfersPane) }
  var escapeLabel: String? { (self as? PathPane)?.foundEscapeLabel }

  func closeByEscape() async {
    if let path = self as? PathPane { await path.closeFoundByEscape() }
  }

  func makeClip(_ targets: [Mark], move: Bool) -> Clip? {
    if let r = self as? RemotePane { return r.makeRemoteClip(targets, move: move) }
    if let l = self as? LocalPane { return l.localMakeClip(targets, move: move) }
    return nil
  }

  var canClip: Bool {
    if let r = self as? RemotePane { return r.ssh != nil && !readOnly }
    if self is LocalPane { return !readOnly }
    return false
  }

  var dragsFiles: Bool { self is LocalPane && !readOnly }
  func dragPaths(_ entry: Entry) -> [String]? { (self as? LocalPane)?.localDragPaths(entry) }
}

// MARK: - 左右ペイン基底クラス

/// 左ペイン基底。右ペインへのフォーカス移動・タブ切替・G/F12 連携・右ペインへの追従情報提供を担う。
class LeftPane: Pane {
  final var side: PaneSide { .left }

  override func bindSideNavigation(_ map: inout KeyMap, in workspace: Workspace) {
    super.bindSideNavigation(&map, in: workspace)
  }

  override func buildKeyMap(_ map: inout KeyMap, in workspace: Workspace) {
    super.buildKeyMap(&map, in: workspace)
    bindSideNavigation(&map, in: workspace)
    if bindsCrossPaneTransfer, !(workspace.right is TransfersPane),
      let transfer = workspace.right.commandFromLeft(self, in: workspace)
    {
      map.bind(.char("g"), .function(12), command: transfer, highlight: "G")
    }
  }

  var followerLocalDir: String? { nil }
  var followerRemoteDir: (remote: any RemoteShell, dir: String)? { nil }
  var followerSshJumpHost: Ssh? { nil }
  var followerWaitingNoticeKey: String? { nil }
}

/// 右ペイン基底。左ペインへのフォーカス移動・タブ切替・G/F12 連携・左ペイン追従フックを担う。
class RightPane: Pane {
  final var side: PaneSide { .right }

  override func bindSideNavigation(_ map: inout KeyMap, in workspace: Workspace) {
    super.bindSideNavigation(&map, in: workspace)
  }

  override func buildKeyMap(_ map: inout KeyMap, in workspace: Workspace) {
    super.buildKeyMap(&map, in: workspace)
    bindSideNavigation(&map, in: workspace)
    if bindsCrossPaneTransfer, !(workspace.left is TransfersPane),
      let transfer = commandOnRight(with: workspace.left, in: workspace)
    {
      map.bind(.char("g"), .function(12), command: transfer, highlight: "G")
    }
  }

  func onLeftChanged(_ left: LeftPane) async {}
  func onLeftDisconnecting(_ shell: any RemoteShell) async {}
  func commandFromLeft(_ left: LeftPane, in workspace: Workspace) -> Command? { nil }
  func commandOnRight(with left: LeftPane, in workspace: Workspace) -> Command? { nil }
}

// MARK: - パス操作・検索結果の共通コンポーネント

final class PathBrowserState {
  final class Found {
    init(_ query: FindQuery, _ items: [FoundItem], focus: String?) {
      self.query = query
      self.items = items
      paths = items.map(\.path)
      self.focus = focus
    }

    let query: FindQuery
    var items: [FoundItem]?
    let paths: [String]
    let focus: String?
  }

  var showHidden = false
  var sortOrder = EntrySortOrder.name
  var found: Found?
  var foundPaths: [ObjectIdentifier: String] = [:]
}

protocol PathPane: Pane {
  var pathState: PathBrowserState { get }
  var context: PathContext { get }
  var dirPath: String { get }
  func goToDir(_ path: String, focus: String?) async
  func editFile(_ path: String) async
  func refind(_ found: PathBrowserState.Found) async throws -> [FoundItem]
  func foundData(_ item: FoundItem) -> Any
}

extension PathPane {
  var showHidden: Bool {
    get { pathState.showHidden }
    set { pathState.showHidden = newValue }
  }

  var sortOrder: EntrySortOrder {
    get { pathState.sortOrder }
    set { pathState.sortOrder = newValue }
  }

  func sortEntries(_ list: [Entry]) -> [Entry] {
    list.sorted { compareEntries($0, $1, order: sortOrder) < 0 }
  }

  func toggleSort() {
    sortOrder = sortOrder == .name ? .dateDescending : .name
    let keep = current
    entries.sort { compareEntries($0, $1, order: sortOrder) < 0 }
    if let keep, let idx = entries.firstIndex(where: { $0 === keep }) { cursor = idx }
    if tiled { snapToTile() }
    app.showStatus(tr(sortOrder == .name ? "pane.sort_name" : "pane.sort_date"))
  }

  var found: PathBrowserState.Found? { pathState.found }
  func goToDir(_ path: String) async { await goToDir(path, focus: nil) }

  func defaultPathOf(_ entry: Entry) -> String {
    found != nil ? (pathState.foundPaths[ObjectIdentifier(entry)] ?? context.join(dirPath, entry.name)) : context.join(dirPath, entry.name)
  }

  func pathOf(_ entry: Entry) -> String { defaultPathOf(entry) }
  func pathOfMark(_ mark: Mark) -> String { context.join(mark.parent, mark.entry.name) }
  func refind(_ found: PathBrowserState.Found) async throws -> [FoundItem] { [] }
  func foundData(_ item: FoundItem) -> Any { () }

  func showFound(_ query: FindQuery, _ items: [FoundItem]) async {
    pathState.found = PathBrowserState.Found(query, items, focus: current?.name)
    resetCursor()
    await load()
  }

  func clearFound() {
    pathState.found = nil
    pathState.foundPaths = [:]
  }

  func leaveFoundForFolder(_ entry: Entry) -> String? {
    guard found != nil, entry.isDir else { return nil }
    let path = pathOf(entry)
    clearFound()
    resetCursor()
    return path
  }

  func fetchFound() async throws -> [Entry] {
    guard let found else { return [] }
    let items: [FoundItem]
    if let first = found.items {
      items = first
      found.items = nil
    } else {
      items = try await refind(found)
    }
    var paths: [ObjectIdentifier: String] = [:]
    var list: [Entry] = []
    for item in items {
      if !list.isEmpty && !found.query.content.isEmpty {
        list.append(Entry(name: "", isDir: false, data: FoundLine(.blank)))
      }
      let file = Entry(
        name: context.basename(item.path), isDir: item.isDir, size: item.size, modified: item.modified,
        executable: !item.isDir && (item.mode ?? 0) & 0x49 != 0, mode: item.mode.map { $0 & 0xfff }, data: foundData(item)
      )
      paths[ObjectIdentifier(file)] = item.path
      list.append(file)
      list += item.lines.map { Entry(name: "", isDir: false, data: $0) }
    }
    pathState.foundPaths = paths
    return list
  }

  var foundEscapeLabel: String? { found == nil ? nil : tr("find.close") }

  func closeFoundByEscape() async {
    guard let found else { return }
    clearFound()
    resetCursor()
    await load(focus: found.focus)
  }

  var foundLocation: String { tr("find.location", ["count": found?.paths.count ?? 0, "path": found?.query.root ?? ""]) }
  func foundSelectable(_ entry: Entry) -> Bool { !(entry.data is FoundLine) }
  func foundMarkable(_ entry: Entry) -> Bool { !(entry.data is FoundLine) }
  func foundMarkFor(_ entry: Entry) -> Mark { found == nil ? Mark(entry, folderKey) : Mark(entry, context.dirname(pathOf(entry))) }

  func buildFoundKeyMap(_ map: inout KeyMap) {
    map.clear()
    bindCursorMovement(&map)
    bindMarking(&map, allowInvert: false)
    if let label = escapeLabel {
      map.bind(.escape, command: BlockCommand(label) { c in await c.pane.closeByEscape() }, label: label)
    }
    map.bind(.enter, command: EnterCommand())
    map.bind(.char("e"), .function(8), command: PathEdit(), label: "Edit", highlight: "E")
  }

  func bindPathCommon(_ map: inout KeyMap, in workspace: Workspace) {
    map.bind(.backspace, command: BlockCommand { c in await c.pane.up() })
    map.bind(.char("."), command: ToggleHiddenCommand(), label: "Hidden [\(showHidden ? "on" : "off")]")
    map.bind(.char("S"), label: "Sort", available: { $0.ready }) { p, _ in (p as? PathPane)?.toggleSort() }
    map.bindClip()
    map.bindTileAndPreview(in: workspace)
  }

  func drawFoundOrStandardRow(_ screen: Screen, _ entry: Entry, _ x: Int, _ y: Int, _ width: Int, _ style: Style, marked: Bool) {
    guard let found else {
      drawStandardRow(screen, entry, x, y, width, style, marked: marked)
      return
    }
    if let line = entry.data as? FoundLine {
      switch line.kind {
      case .gap: screen.text(x + 4, y, "…", style.copyWith(fg: Palette.muted))
      case .more: screen.text(x + 4, y, truncate(tr("find.more"), max(0, width - 4)), style.copyWith(fg: Palette.muted))
      case .blank: break
      case .line:
        let label = padLeft(String(line.number), 6) + ": "
        screen.text(x + 4, y, label, style.copyWith(fg: line.matched ? Palette.lime : Palette.muted, bold: line.matched))
        drawFoundText(screen, line, x + 4 + textWidth(label), y, x + width, style)
      }
      return
    }
    let relative = Entry(
      name: context.relative(pathOf(entry), from: found.query.root), isDir: entry.isDir, size: entry.size, modified: entry.modified,
      executable: entry.executable, mode: entry.mode, isLink: entry.isLink, data: entry.data
    )
    drawStandardRow(screen, relative, x, y, width, style, marked: marked)
  }

  private func drawFoundText(_ screen: Screen, _ line: FoundLine, _ x: Int, _ y: Int, _ limit: Int, _ style: Style) {
    let base = style.copyWith(fg: line.matched ? Palette.text : Palette.muted)
    let characters = Array(line.text)
    var parts: [(text: ArraySlice<Character>, hit: Bool)] = []
    var pos = 0
    for range in line.matches where range.lowerBound >= pos && range.upperBound <= characters.count {
      parts.append((characters[pos..<range.lowerBound], false))
      parts.append((characters[range], true))
      pos = range.upperBound
    }
    parts.append((characters[pos...], false))
    var col = x
    for part in parts where !part.text.isEmpty {
      let text = String(String(part.text).replacingOccurrences(of: "\t", with: "    ").unicodeScalars.map { $0.value < 0x20 ? " " : Character($0) })
      guard col < limit else { return }
      let shown = truncate(text, limit - col)
      col += screen.text(col, y, shown, part.hit ? base.copyWith(fg: Palette.findMatch, bold: true) : base)
      if shown != text { return }
    }
  }
}

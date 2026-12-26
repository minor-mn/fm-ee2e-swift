import Foundation

/// F・F9 の検索の条件。
nonisolated struct FindQuery: Sendable {
  let root: String
  let content: String
  let names: [String]
  let extensions: [String]
  let ignored: Set<String>

  static let contentLimit = 10 * 1024 * 1024
  static let context = 1
  static let shownMatches = 3

  func matchesName(_ name: String) -> Bool {
    (names.isEmpty || names.contains { name.contains($0) }) && (extensions.isEmpty || extensions.contains { name.hasSuffix(".\($0)") })
  }

  var listsFolders: Bool { content.isEmpty && !names.isEmpty }
}

/// 中身の検索で出す1行。
nonisolated struct FoundLine: Sendable {
  enum Kind: Sendable { case line, gap, more, blank }

  init(_ kind: Kind, number: Int = 0, text: String = "", matched: Bool = false, matches: [Range<Int>] = []) {
    self.kind = kind; self.number = number; self.text = text; self.matched = matched; self.matches = matches
  }

  let kind: Kind
  let number: Int
  let text: String
  let matched: Bool
  let matches: [Range<Int>]
}

nonisolated struct FoundItem: Sendable {
  let path: String
  let size: Int?
  let modified: Date?
  let mode: Int?
  let lines: [FoundLine]
  var isDir = false
}

private nonisolated func sortFound(_ items: [FoundItem]) -> [FoundItem] {
  items.sorted { compareCodeUnits($0.path.lowercased(), $1.path.lowercased()) < 0 }
}

private nonisolated func buildFoundLines(_ hits: [Int], more: Bool, _ lineAt: (Int) -> String?, _ regex: NSRegularExpression?) -> [FoundLine] {
  let matched = Set(hits)
  var result: [FoundLine] = []
  var last = 0
  for hit in hits {
    let start = max(hit - FindQuery.context, last + 1, 1), end = hit + FindQuery.context
    guard start <= end else { continue }
    for number in start...end {
      guard var text = lineAt(number).map({ String($0.prefix(1000)) }) else { continue }
      if last > 0 && number > last + 1 { result.append(FoundLine(.gap)) }
      last = number
      if text.hasSuffix("\r") { text.removeLast() }
      guard matched.contains(number) else {
        result.append(FoundLine(.line, number: number, text: text))
        continue
      }
      let ranges = (regex?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []).compactMap { Range($0.range, in: text) }
        .filter { !$0.isEmpty }
        .map { text.distance(from: text.startIndex, to: $0.lowerBound)..<text.distance(from: text.startIndex, to: $0.upperBound) }
      result.append(FoundLine(.line, number: number, text: text, matched: true, matches: ranges))
    }
  }
  if more { result.append(FoundLine(.more)) }
  return result
}

// ---- ローカル検索 ----

nonisolated func findFiles(_ query: FindQuery) throws -> [FoundItem] {
  let regex = query.content.isEmpty ? nil : try NSRegularExpression(pattern: query.content)
  let wholeText = try regex.map { try NSRegularExpression(pattern: $0.pattern, options: $0.options.union(.anchorsMatchLines)) }
  return try withUnsafeCurrentTask { task in
    let cancelled = FindCancelFlag(task)
    var candidates: [FoundItem] = [], level = [query.root]
    while !level.isEmpty {
      try Task.checkCancellation()
      let dirs = level
      let scanned = FindSlots<(folders: [String], items: [FoundItem])>(dirs.count, ([], []))
      DispatchQueue.concurrentPerform(iterations: dirs.count) { i in
        if !cancelled.isSet { scanned.set(i, scanFolder(dirs[i], query)) }
      }
      if cancelled.isSet { throw CancellationError() }
      level = []
      for (folders, items) in scanned.values { level += folders; candidates += items }
    }
    guard let regex, let wholeText else { return sortFound(candidates) }
    let files = candidates, workers = max(1, ProcessInfo.processInfo.activeProcessorCount)
    let found = FindSlots<[FoundItem]>(workers, [])
    DispatchQueue.concurrentPerform(iterations: workers) { worker in
      var items: [FoundItem] = []
      for index in stride(from: worker, to: files.count, by: workers) {
        if cancelled.isSet { return }
        let file = files[index], stat = lstatPath(file.path)
        if let lines = matchingLines(file.path, stat, regex, wholeText), !lines.isEmpty {
          items.append(localItem(file.path, stat, lines))
        }
      }
      found.set(worker, items)
    }
    if cancelled.isSet { throw CancellationError() }
    return sortFound(found.values.flatMap { $0 })
  }
}

private nonisolated func scanFolder(_ dir: String, _ query: FindQuery) -> (folders: [String], items: [FoundItem]) {
  var folders: [String] = [], items: [FoundItem] = []
  for (name, kind) in readEntries(dir) ?? [] {
    let path = dir.hasSuffix("/") ? dir + name : dir + "/" + name
    switch kind {
    case .directory where !query.ignored.contains(name):
      folders.append(path)
      if query.listsFolders && query.matchesName(name) { items.append(localItem(path, lstatPath(path), [], isDir: true)) }
    case .file where query.matchesName(name):
      items.append(query.content.isEmpty ? localItem(path, lstatPath(path), []) : FoundItem(path: path, size: nil, modified: nil, mode: nil, lines: []))
    default: break
    }
  }
  return (folders, items)
}

private final nonisolated class FindCancelFlag: @unchecked Sendable {
  init(_ task: UnsafeCurrentTask?) { self.task = task }
  private let task: UnsafeCurrentTask?
  var isSet: Bool { task?.isCancelled ?? false }
}

private final nonisolated class FindSlots<Value>: @unchecked Sendable {
  init(_ count: Int, _ initial: Value) { buffer = Array(repeating: initial, count: count) }
  private let lock = NSLock()
  private var buffer: [Value]
  func set(_ index: Int, _ value: Value) { lock.withLock { buffer[index] = value } }
  var values: [Value] { lock.withLock { buffer } }
}

private nonisolated func readEntries(_ dir: String) -> [(name: String, kind: FileSystemEntityType?)]? {
  guard let handle = opendir(dir) else { return nil }
  defer { closedir(handle) }
  var result: [(name: String, kind: FileSystemEntityType?)] = []
  while let entry = readdir(handle) {
    let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self) }
    if name == "." || name == ".." { continue }
    let kind: FileSystemEntityType? = switch Int32(entry.pointee.d_type) {
    case DT_DIR: .directory
    case DT_REG: .file
    case DT_UNKNOWN:
      { let t = lstatPath(dir.hasSuffix("/") ? dir + name : dir + "/" + name).type; return t == .directory || t == .file ? t : nil }()
    default: nil
    }
    result.append((name, kind))
  }
  return result
}

private nonisolated func localItem(_ path: String, _ stat: FileStat, _ lines: [FoundLine], isDir: Bool = false) -> FoundItem {
  FoundItem(path: path, size: stat.size, modified: stat.modified, mode: stat.mode, lines: lines, isDir: isDir)
}

nonisolated func refindFiles(_ paths: [String], _ query: FindQuery) -> [FoundItem] {
  let regex = query.content.isEmpty ? nil : try? NSRegularExpression(pattern: query.content)
  let whole = regex.flatMap { try? NSRegularExpression(pattern: $0.pattern, options: $0.options.union(.anchorsMatchLines)) }
  return paths.compactMap { path in
    let stat = lstatPath(path)
    if stat.type == .directory && query.listsFolders { return localItem(path, stat, [], isDir: true) }
    guard stat.type == .file else { return nil }
    let lines = (regex != nil && whole != nil) ? (matchingLines(path, stat, regex!, whole!) ?? []) : []
    return localItem(path, stat, lines)
  }
}

private nonisolated func matchingLines(_ path: String, _ stat: FileStat, _ regex: NSRegularExpression, _ wholeText: NSRegularExpression) -> [FoundLine]? {
  guard stat.size <= FindQuery.contentLimit, let data = readTextFile(path) else { return nil }
  let text = String(decoding: data, as: UTF8.self)
  guard wholeText.firstMatch(in: text, options: [], range: NSRange(text.startIndex..., in: text)) != nil else { return [] }
  var lines = text.components(separatedBy: "\n")
  if lines.last == "" { lines.removeLast() }
  var hits: [Int] = []
  for (index, line) in lines.enumerated() where regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
    hits.append(index + 1)
    if hits.count > FindQuery.shownMatches { break }
  }
  return buildFoundLines(Array(hits.prefix(FindQuery.shownMatches)), more: hits.count > FindQuery.shownMatches, { $0 >= 1 && $0 <= lines.count ? lines[$0 - 1] : nil }, regex)
}

nonisolated private let textProbe = 1024

private nonisolated func readTextFile(_ path: String) -> Data? {
  guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
  defer { try? handle.close() }
  guard var data = try? handle.read(upToCount: textProbe) else { return Data() }
  guard looksLikeText(data, truncated: data.count == textProbe) else { return nil }
  if data.count == textProbe, let rest = try? handle.readToEnd() { data.append(rest) }
  return data
}

nonisolated func looksLikeText(_ head: Data, truncated: Bool) -> Bool {
  guard !head.contains(0) else { return false }
  return (0...(truncated ? min(3, head.count) : 0)).contains { String(bytes: head.dropLast($0), encoding: .utf8) != nil }
}

// ---- SSH・Container（接続先の find と grep） ----

nonisolated struct InvalidFindPattern: Error {}

func findRemoteFiles(_ ssh: any RemoteShell, _ query: FindQuery) async throws -> [FoundItem] {
  guard let items = parseRemoteFound(try await ssh.run(remoteFindScript(query)), query) else { throw InvalidFindPattern() }
  return items
}

private nonisolated func globLiteral(_ s: String) -> String {
  s.reduce(into: "") { out, c in if "*?[\\".contains(c) { out.append("\\") }; out.append(c) }
}

nonisolated func remoteFindScript(_ query: FindQuery) -> String {
  var filters: [String] = []
  if !query.ignored.isEmpty {
    filters.append("\\( -type d \\( \(query.ignored.sorted().map { "-name \(shQuote($0))" }.joined(separator: " -o ")) \\) \\) -prune -o")
  }
  filters.append(query.listsFolders ? "\\( -type f -o \\( -type d ! -name . \\) \\)" : "-type f")
  if !query.names.isEmpty {
    filters.append("\\( " + query.names.map { "-name \(shQuote("*\(globLiteral($0))*"))" }.joined(separator: " -o ") + " \\)")
  }
  if !query.extensions.isEmpty {
    filters.append("\\( " + query.extensions.map { "-name \(shQuote("*.\(globLiteral($0))"))" }.joined(separator: " -o ") + " \\)")
  }
  let record = "s=$(stat -c '%s %Y %a' -- \"$f\" 2>/dev/null); [ -d \"$f\" ] && f=\"$f/\"; printf '\\036%s\\037%s\\037' \"$f\" \"$s\""
  var script = "cd \(shQuote(query.root)) || exit 1; "
  if query.content.isEmpty {
    return script + "find . \(filters.joined(separator: " ")) -exec sh -c \(shQuote("for f do \(record); done")) sh {} + 2>/dev/null; true"
  }
  filters.append("-size -\(FindQuery.contentLimit / 1024 + 1)k")
  let inner = "p=$1; shift; grep -l $I -E -e \"$p\" -- \"$@\" 2>/dev/null | while IFS= read -r f; do \(record); grep -n $I $C $M -E -e \"$p\" -- \"$f\" 2>/dev/null; done"
  script += "printf '' | grep -E -e \(shQuote(query.content)) >/dev/null 2>&1; [ $? -le 1 ] || { printf '\\025'; exit 0; }; "
  script += "I=; printf 'x\\n' | grep -I x >/dev/null 2>&1 && I=-I; "
  script += "C=; printf 'x\\n' | grep -C \(FindQuery.context) x >/dev/null 2>&1 && C='-C \(FindQuery.context)'; "
  script += "M=; printf 'x\\n' | grep -m 1 x >/dev/null 2>&1 && M='-m \(FindQuery.shownMatches + 1)'; export I C M; "
  return script + "find . \(filters.joined(separator: " ")) -exec sh -c \(shQuote(inner)) sh \(shQuote(query.content)) {} + 2>/dev/null; true"
}

nonisolated func parseRemoteFound(_ out: Data, _ query: FindQuery) -> [FoundItem]? {
  if out.first == 0x15 { return nil }
  let regex = query.content.isEmpty ? nil : try? NSRegularExpression(pattern: query.content)
  var items: [FoundItem] = []
  for record in out.split(separator: 0x1E, omittingEmptySubsequences: true) {
    let fields = record.split(separator: 0x1F, maxSplits: 2, omittingEmptySubsequences: false)
    guard fields.count >= 2 else { continue }
    var relative = String(decoding: fields[0], as: UTF8.self)
    let isDir = relative.hasSuffix("/")
    if isDir { relative.removeLast() }
    let path = PathContext.posix.join(query.root, relative.hasPrefix("./") ? String(relative.dropFirst(2)) : relative)
    let stat = String(decoding: fields[1], as: UTF8.self).split(separator: " ")
    let size = stat.count == 3 ? Int(stat[0]) : nil
    let modified = stat.count == 3 ? Double(stat[1]).map { Date(timeIntervalSince1970: $0) } : nil
    let mode = stat.count == 3 ? Int(stat[2], radix: 8) : nil
    if query.content.isEmpty {
      items.append(FoundItem(path: path, size: size, modified: modified, mode: mode, lines: [], isDir: isDir))
      continue
    }
    let grep = fields.count == 3 ? fields[2] : Data()
    if grep.contains(0) { continue }
    var lines: [Int: String] = [:], hits: [Int] = []
    for line in String(decoding: grep, as: UTF8.self).components(separatedBy: "\n") {
      let digits = line.prefix { $0.isASCII && $0.isNumber }
      guard let number = Int(digits), let sep = line.dropFirst(digits.count).first, sep == ":" || sep == "-" else { continue }
      lines[number] = String(line.dropFirst(digits.count + 1))
      if sep == ":" { hits.append(number) }
    }
    hits.sort()
    guard !hits.isEmpty else { continue }
    items.append(FoundItem(path: path, size: size, modified: modified, mode: mode,
      lines: buildFoundLines(Array(hits.prefix(FindQuery.shownMatches)), more: hits.count > FindQuery.shownMatches, { lines[$0] }, regex)))
  }
  return sortFound(items)
}

// ---- 小窓とコマンド ----

final class FindDialog: Modal {
  struct Input { let path: String, content: String, names: String, extensions: String, ignored: String }

  init(_ close: @escaping (Input?) -> Void) {
    self.close = close
    fields = [InputField(initial: "./"), InputField(), InputField(), InputField(), InputField(initial: "vendor ios android node_modules")]
    super.init(tr("find.title"))
  }

  let close: (Input?) -> Void
  private let fields: [InputField]
  private(set) var row = 0

  override var focusedField: InputField? { fields[row] }
  override func preferredWidth(_ screen: Screen) -> Int { min(screen.width - 4, InputDialog.defaultWidth) }
  override func bodyHeight(_ innerWidth: Int) -> Int { 7 }

  var result: Input {
    let v = fields.map { $0.value.trimmingCharacters(in: .whitespaces) }
    return Input(path: v[0], content: v[1], names: v[2], extensions: v[3], ignored: v[4])
  }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ innerWidth: Int) {
    let labels = ["path", "content", "names", "extensions", "ignored"].map { tr("find.\($0)") }
    let columns = formColumns(labels, innerWidth: innerWidth)
    for (i, label) in labels.enumerated() { drawFormField(screen, x, y + i, columns, label, fields[i], selected: i == row) }
    screen.text(x, y + labels.count + 1, truncate(tr("find.note"), innerWidth), background.copyWith(fg: Palette.muted))
  }

  override var hints: [(String, String)] {
    [("↑↓", tr("dialogs.hint.move")), ("Enter", tr("find.search")), ("Esc", tr("dialogs.cancel"))]
  }

  override func handleKey(_ key: Key) {
    switch key.name {
    case "escape": close(nil)
    case "enter": close(result)
    case "up", "backTab": row = cycled(row, by: -1, in: fields.count)
    case "down", "tab": row = cycled(row, by: 1, in: fields.count)
    default: _ = fields[row].handleKey(key)
    }
  }
}

final class FindCommand: Command {
  init(
    available: @escaping (Pane) -> Bool,
    root: @escaping (CommandContext, String) async -> String?,
    search: @escaping (CommandContext, FindQuery) async throws -> [FoundItem]
  ) {
    predicate = available; resolveRoot = root; runSearch = search
  }

  private let predicate: (Pane) -> Bool
  private let resolveRoot: (CommandContext, String) async -> String?
  private let runSearch: (CommandContext, FindQuery) async throws -> [FoundItem]
  override var label: String { "Find" }
  override func available(_ pane: Pane) -> Bool { predicate(pane) }

  override func run(_ c: CommandContext) async {
    let pane = c.pane as! PathPane
    guard let input: FindDialog.Input = await c.app.showModal({ FindDialog($0) }) else { return }
    func words(_ text: String) -> [String] { text.split(whereSeparator: \.isWhitespace).map(String.init) }
    guard let root = await resolveRoot(c, input.path) else {
      c.app.showStatus(tr("find.not_folder", ["path": input.path.isEmpty ? "." : input.path]))
      return
    }
    let query = FindQuery(
      root: root, content: input.content, names: words(input.names),
      extensions: words(input.extensions).map { $0.hasPrefix(".") ? String($0.dropFirst()) : $0 },
      ignored: Set(words(input.ignored))
    )
    do {
      let items = try await c.app.withUpdatingProgress(tr("find.searching")) { _ in try await self.runSearch(c, query) }
      if items.isEmpty { c.app.showStatus(tr("find.not_found")); return }
      await pane.showFound(query, items)
    } catch is CancellationError { c.app.showStatus(tr("find.cancelled")) }
    catch is InvalidFindPattern { c.app.showStatus(tr("find.invalid_regex", ["pattern": query.content])) }
    catch { await c.app.showError(error) }
  }
}

func LocalFind() -> Command {
  FindCommand(
    available: { !((($0 as? LocalPane)?.inArchive) ?? true) },
    root: { c, input in
      let root = p.normalize(p.join((c.pane as! LocalPane).dir, expandHome(input.isEmpty ? "." : input, homeDir)))
      return statPath(root).type == .directory ? root : nil
    },
    search: { _, query in
      if !query.content.isEmpty, (try? NSRegularExpression(pattern: query.content)) == nil { throw InvalidFindPattern() }
      let task = Task.detached { try findFiles(query) }
      return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
  )
}

func RemoteFind() -> Command {
  FindCommand(
    available: { guard let p = $0 as? RemotePane else { return false }; return p.ssh != nil && !p.inArchive },
    root: { c, input in
      let pane = c.pane as! RemotePane
      guard let ssh = pane.ssh else { return nil }
      var path = input.isEmpty ? "." : input
      if path == "~" || path.hasPrefix("~/") {
        guard let home = try? await ssh.home() else { return nil }
        path = expandHome(path, home)
      }
      return try? await ssh.directory(PathContext.posix.join(pane.dir, path))
    },
    search: { c, query in
      guard let ssh = (c.pane as! RemotePane).ssh else { return [] }
      return try await findRemoteFiles(ssh, query)
    }
  )
}

import Foundation

nonisolated func isBrowsableArchive(_ name: String) -> Bool {
  let lower = name.lowercased()
  return lower.hasSuffix(".zip") || lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tar.xz")
}

nonisolated struct ArchiveItem: Sendable {
  init(path: String, raw: String?, isDir: Bool, size: Int = 0, modified: Date? = nil, readOptions: [String] = []) {
    self.path = path; self.raw = raw; self.isDir = isDir; self.size = size; self.modified = modified; self.readOptions = readOptions
  }

  let path: String
  let raw: String?
  let isDir: Bool
  let size: Int
  let modified: Date?
  let readOptions: [String]

  var name: String { PathContext.posix.basename(path) }
  var parent: String { PathContext.posix.dirname(path) == "." ? "" : PathContext.posix.dirname(path) }
}

func listArchive(_ archive: String) async throws -> [ArchiveItem] {
  let output = try await listTar(archive, [])
  if archive.lowercased().hasSuffix(".zip") && hasBadName(output) {
    let cp932 = ["--options", "zip:hdrcharset=CP932"]
    if let retried = try? await listTar(archive, cp932), !hasBadName(retried) {
      return parseTarListing(retried, Date(), readOptions: cp932)
    }
  }
  return parseTarListing(output, Date())
}

private func listTar(_ archive: String, _ options: [String]) async throws -> String {
  let result = try await runProcess("/usr/bin/tar", options + ["-tvf", archive], environment: ["LC_ALL": "en_US.UTF-8"])
  if result.exitCode != 0 { throw FileSystemException(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines), archive) }
  return result.stdout
}

private nonisolated let badEscape = try! Regex(#"\\[0-3][0-7]{2}"#).matchingSemantics(.unicodeScalar)
private nonisolated func hasBadName(_ output: String) -> Bool {
  output.unicodeScalars.contains("\u{FFFD}") || output.firstMatch(of: badEscape) != nil
}

private nonisolated let tarLine = try! Regex(
  #"^([-dlhcbps])\S*\s+\d+\s+\S+\s+\S+\s+(\d+)\s+([A-Z][a-z]{2})\s+(\d{1,2})\s+(\d{1,2}:\d{2}|\d{4})\s(.*)$"#
).matchingSemantics(.unicodeScalar)

/// tar / zipinfo の1行から ArchiveItem を組み立てる共通処理。
nonisolated func makeArchiveItem(type: String, listed: String, size: Int, modified: Date?, readOptions: [String] = []) -> ArchiveItem? {
  var name = listed
  for arrow in (type == "l" ? [" -> "] : []) + (type == "h" ? [" link to "] : []) {
    if let at = name.range(of: arrow, options: .literal) { name = String(name[..<at.lowerBound]) }
  }
  let raw = name
  let isDir = type == "d" || name.hasSuffix("/")
  while name.hasPrefix("./") { name = String(name.unicodeScalars.dropFirst(2)) }
  while name.hasSuffix("/") { name = String(name.unicodeScalars.dropLast()) }
  guard !name.isEmpty, name != "." else { return nil }
  return ArchiveItem(path: name, raw: raw, isDir: isDir, size: size, modified: modified, readOptions: readOptions)
}

nonisolated func parseTarListing(_ output: String, _ now: Date, readOptions: [String] = []) -> [ArchiveItem] {
  output.components(separatedBy: "\n").compactMap { text in
    guard let m = text.firstMatch(of: tarLine) else { return nil }
    return makeArchiveItem(
      type: regexGroup(m, 1)!,
      listed: regexGroup(m, 6)!,
      size: Int(regexGroup(m, 2)!) ?? 0,
      modified: parseLsDate(regexGroup(m, 3)!, regexGroup(m, 4)!, regexGroup(m, 5)!, now),
      readOptions: readOptions
    )
  }
}

nonisolated func archiveChildren(_ items: [ArchiveItem], _ dir: String) -> [ArchiveItem] {
  var order: [String] = [], children: [String: ArchiveItem] = [:]
  let prefix = dir.isEmpty ? "" : "\(dir)/"
  for item in items where item.path.utf8.starts(with: prefix.utf8) {
    let rest = String(item.path.utf8.dropFirst(prefix.utf8.count))!
    if let slash = rest.unicodeScalars.firstIndex(of: "/") {
      let name = String(rest.unicodeScalars[..<slash])
      if children[name] == nil {
        order.append(name)
        children[name] = ArchiveItem(path: "\(prefix)\(name)", raw: nil, isDir: true)
      }
    } else {
      if children[rest] == nil { order.append(rest) }
      children[rest] = item
    }
  }
  return order.map { children[$0]! }
}

typealias ArchiveProgress = (_ done: Int, _ total: Int, _ name: String) -> Void

private nonisolated func tarErrors(_ stderr: String) -> String {
  stderr.components(separatedBy: "\n").filter { !$0.hasPrefix("a ") && !$0.hasPrefix("x ") }
    .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
}

func extractArchive(_ archive: String, _ items: [ArchiveItem], _ dest: String, keepExisting: Bool, progress: @escaping ArchiveProgress = { _, _, _ in }) async throws {
  var done = 0
  let result = try await runProcess(
    "/usr/bin/tar", (items.first?.readOptions ?? []) + ["-xvf", archive, "-C", dest] + (keepExisting ? ["-k"] : [])
  ) { line in
    guard line.hasPrefix("x ") else { return }
    done += 1
    progress(min(done, items.count), items.count, String(line.dropFirst(2)))
  }
  if result.exitCode != 0 { throw FileSystemException(tarErrors(result.stderr), archive) }
}

nonisolated func escapeTarPattern(_ raw: String) -> String {
  var out = String.UnicodeScalarView()
  for c in raw.unicodeScalars {
    if "\\*?[]".unicodeScalars.contains(c) { out.append("\\") }
    out.append(c)
  }
  return String(out)
}

func extractArchiveItem(_ archive: String, _ item: ArchiveItem, _ dest: String) async throws -> String {
  guard let raw = item.raw else { throw FileSystemException(tr("archive.extract_failed"), item.path) }
  let result = try await runProcess("/usr/bin/tar", item.readOptions + ["-xf", archive, "-C", dest, "--", escapeTarPattern(raw)])
  if result.exitCode != 0 { throw FileSystemException(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines), item.path) }
  return p.join(dest, item.path)
}

nonisolated enum ArchiveFormat: CaseIterable, Sendable {
  case zip, tarGz, tarXz

  var label: String { switch self { case .zip: "zip"; case .tarGz: "tar.gz"; case .tarXz: "tar.xz" } }
  var `extension`: String { "." + label }
  var tarOptions: [String] { switch self { case .zip: ["--format", "zip"]; case .tarGz: ["-z"]; case .tarXz: ["-J"] } }
}

private nonisolated func entryCount(_ paths: [String]) -> Int {
  paths.reduce(0) { count, path in
    var inside = 0
    if lstatPath(path).type == .directory, let walker = FileManager.default.enumerator(atPath: path) {
      while walker.nextObject() != nil { inside += 1 }
    }
    return count + 1 + inside
  }
}

func compressPaths(_ paths: [String], _ output: String, _ format: ArchiveFormat, progress: @escaping ArchiveProgress = { _, _, _ in }) async throws {
  let total = await Task.detached { entryCount(paths) }.value
  var args = ["-c", "-v"] + format.tarOptions + ["-f", output]
  for path in paths {
    let base = p.basename(path)
    args += ["-C", p.dirname(path), base.hasPrefix("-") ? "./\(base)" : base]
  }
  var done = 0
  let result = try await runProcess("/usr/bin/tar", args, environment: ["COPYFILE_DISABLE": "1"]) { line in
    guard line.hasPrefix("a ") else { return }
    done += 1
    progress(min(done, total), total, String(line.dropFirst(2)))
  }
  if result.exitCode != 0 {
    _ = unlink(output)
    throw FileSystemException(tarErrors(result.stderr), output)
  }
}

import Darwin
import Foundation

nonisolated struct Completion: Sendable {
  init(_ before: String, _ candidates: [String] = []) { self.before = before; self.candidates = candidates }
  let before: String
  let candidates: [String]
}

protocol CompletionSource {
  func commands(_ prefix: String) async throws -> Set<String>
  func files(_ dir: String) async throws -> [String: Bool]
}

final class LocalCompletion: CompletionSource {
  init(_ cwd: String) { self.cwd = cwd }
  let cwd: String
  func commands(_ prefix: String) async throws -> Set<String> { localCommands(prefix) }
  func files(_ dir: String) async throws -> [String: Bool] { localFiles(dir, cwd) }
}

final class RemoteCompletion: CompletionSource {
  init(_ ssh: any RemoteShell, _ cwd: String) { self.ssh = ssh; self.cwd = cwd }
  let ssh: any RemoteShell
  let cwd: String
  private var home: String?

  func commands(_ prefix: String) async throws -> Set<String> {
    do {
      let out = try await ssh.run(
        "IFS=:; for d in $PATH; do [ -d \"$d\" ] || continue; "
          + "for f in \"$d\"/\(shQuote(prefix))*; do [ -f \"$f\" ] && [ -x \"$f\" ] && printf '%s\\0' \"${f##*/}\"; done; done; exit 0"
      )
      return Set(String(decoding: out, as: UTF8.self).components(separatedBy: "\0").filter { !$0.isEmpty })
    } catch is SshException { return [] } catch is AppError { return [] }
  }

  func files(_ dir: String) async throws -> [String: Bool] {
    var path = dir.isEmpty ? "." : dir
    if path == "~" || path.hasPrefix("~/") {
      if home == nil { home = try await ssh.home() }
      path = expandHome(path, home!)
    }
    do {
      return Dictionary(uniqueKeysWithValues: try await ssh.list(PathContext.posix.join(cwd, path)).map { ($0.name, $0.isDir) })
    } catch is SshException { return [:] } catch is AppError { return [:] }
  }
}

nonisolated func isRegExpSpace(_ c: Unicode.Scalar) -> Bool {
  switch c.value {
  case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: true
  default: false
  }
}

nonisolated func codeUnitsBefore(_ a: String, _ b: String) -> Bool { a.utf16.lexicographicallyPrecedes(b.utf16) }
private nonisolated func startsWith(_ s: String, _ prefix: String) -> Bool { s.unicodeScalars.starts(with: prefix.unicodeScalars) }

func completeShellWord(_ before: String, _ source: any CompletionSource) async throws -> Completion? {
  let scalars = Array(before.unicodeScalars)
  let start = wordStart(scalars)
  let raw = Array(scalars[start...])
  let word = unescape(String(String.UnicodeScalarView(raw)))
  let headLast = scalars[..<start].last { !isRegExpSpace($0) }
  let isCommand = !word.unicodeScalars.contains("/") && (headLast == nil || "|;&(".unicodeScalars.contains(headLast!))

  let rawDir: String, prefix: String
  var names: [String: Bool] = [:]
  if isCommand {
    rawDir = ""; prefix = word
    for name in try await source.commands(prefix) { names[name] = false }
  } else {
    let slash = raw.lastIndex(of: "/") ?? -1
    rawDir = String(String.UnicodeScalarView(raw[..<(slash + 1)]))
    prefix = unescape(String(String.UnicodeScalarView(raw[(slash + 1)...])))
    for (name, isDir) in try await source.files(unescape(rawDir)) where startsWith(name, prefix) && (prefix.hasPrefix(".") || !name.hasPrefix(".")) {
      names[name] = isDir
    }
  }
  guard !names.isEmpty else { return nil }
  let sorted = names.keys.sorted(by: codeUnitsBefore)
  let completed: String
  if sorted.count == 1 {
    let name = sorted[0]
    completed = "\(escape(name))\(names[name]! ? "/" : " ")"
  } else {
    let common = commonPrefix(sorted)
    if common.unicodeScalars.count <= prefix.unicodeScalars.count {
      return Completion(before, sorted.map { names[$0]! ? "\($0)/" : $0 })
    }
    completed = escape(common)
  }
  return Completion(String(String.UnicodeScalarView(scalars[..<start])) + rawDir + completed)
}

private nonisolated func wordStart(_ s: [Unicode.Scalar]) -> Int {
  var i = s.count - 1
  while i >= 0 {
    if " \t|;&()<>".unicodeScalars.contains(s[i]) && !(i > 0 && s[i - 1] == "\\") { return i + 1 }
    i -= 1
  }
  return 0
}

private nonisolated func unescape(_ s: String) -> String {
  let scalars = Array(s.unicodeScalars)
  var out = String.UnicodeScalarView(), i = 0
  while i < scalars.count {
    if scalars[i] == "\\" && i + 1 < scalars.count && !"\n\r\u{2028}\u{2029}".unicodeScalars.contains(scalars[i + 1]) {
      out.append(scalars[i + 1]); i += 2
    } else {
      out.append(scalars[i]); i += 1
    }
  }
  return String(out)
}

/// シェルの特殊文字・空白の前にバックスラッシュを付けて1語にする共通処理。
nonisolated func escapeShellWord(_ s: String, extra: String.UnicodeScalarView = .init()) -> String {
  var out = String.UnicodeScalarView()
  for c in s.unicodeScalars {
    if isRegExpSpace(c) || "\\'\"`$&|;<>()*?[]{}#~".unicodeScalars.contains(c) || extra.contains(c) { out.append("\\") }
    out.append(c)
  }
  return String(out)
}

private nonisolated func escape(_ s: String) -> String { escapeShellWord(s, extra: "!".unicodeScalars) }

private nonisolated func commonPrefix(_ names: [String]) -> String {
  var common = Array(names[0].unicodeScalars)
  for name in names.dropFirst() {
    let other = Array(name.unicodeScalars)
    var i = 0
    while i < common.count && i < other.count && common[i] == other[i] { i += 1 }
    common = Array(common[..<i])
  }
  return String(String.UnicodeScalarView(common))
}

private nonisolated func localCommands(_ prefix: String) -> Set<String> {
  var result = Set<String>()
  for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":") where !dir.isEmpty {
    guard let entities = try? listDirectory(dir) else { continue }
    for entity in entities {
      let name = p.basename(entity)
      if startsWith(name, prefix), !result.contains(name) {
        let stat = statPath(entity)
        if stat.type == .file && stat.mode & 0x49 != 0 { result.insert(name) }
      }
    }
  }
  return result
}

private nonisolated func localFiles(_ dir: String, _ cwd: String) -> [String: Bool] {
  var path = dir.isEmpty ? "." : dir
  if path == "~" || path.hasPrefix("~/") { path = homeDir + path.dropFirst() }
  guard let entities = try? listDirectory(p.join(cwd, path)) else { return [:] }
  return Dictionary(uniqueKeysWithValues: entities.map { (p.basename($0), statPath($0).type == .directory) })
}

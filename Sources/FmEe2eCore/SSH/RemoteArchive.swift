import Foundation

nonisolated enum RemoteArchiveTool: Sendable { case bsdtar, tar, unzip }

final class RemoteArchive {
  private init(_ ssh: any RemoteShell, _ path: String, _ tool: RemoteArchiveTool, _ items: [ArchiveItem]) {
    self.ssh = ssh; self.path = path; self.tool = tool; self.items = items
  }

  let ssh: any RemoteShell, path: String, tool: RemoteArchiveTool, items: [ArchiveItem]

  static func open(_ ssh: any RemoteShell, _ path: String) async throws -> RemoteArchive {
    let zip = path.lowercased().hasSuffix(".zip")
    let found = String(
      decoding: try await ssh.run(
        "has() { command -v \"$1\" >/dev/null 2>&1; }; "
          + "\(zip ? "if has bsdtar; then echo bsdtar; elif has unzip; then echo unzip; fi" : "has tar && echo tar"); true"
      ),
      as: UTF8.self
    )
    let tool: RemoteArchiveTool = switch found.trimmingCharacters(in: .whitespacesAndNewlines) {
    case "bsdtar": .bsdtar
    case "tar": .tar
    case "unzip": .unzip
    default: throw SshException(tr(zip ? "remote_archive.no_unzip" : "remote_archive.no_tar", ["host": ssh.host]))
    }
    let archive = shQuote(path)
    let script = switch tool {
    case .bsdtar: "LC_ALL=C.UTF-8 bsdtar -tvf \(archive)"
    case .tar: "LC_ALL=C.UTF-8 tar -t -v \(compression(path)) -f \(archive)"
    case .unzip: "LC_ALL=C.UTF-8 unzip -Z -l -T \(archive)"
    }
    let output = String(decoding: try await ssh.run(script), as: UTF8.self)
    let now = Date()
    let items = switch tool {
    case .bsdtar: parseTarListing(output, now)
    case .tar: parseGnuTarListing(output) + parseTarListing(output, now)
    case .unzip: parseZipinfoListing(output)
    }
    return RemoteArchive(ssh, path, tool, items)
  }

  func extractAll(_ dest: String, keepExisting: Bool) async throws {
    let archive = shQuote(path), to = shQuote(dest)
    let script = switch tool {
    case .bsdtar: "bsdtar -xf \(archive) -C \(to)\(keepExisting ? " -k" : "")"
    case .tar:
      "\(keepExisting ? "if tar --help 2>&1 | grep -q -- --skip-old-files; then k=--skip-old-files; else k=-k; fi; " : "")"
        + "tar -x \(compression(path))\(keepExisting ? " $k" : "") -f \(archive) -C \(to)"
    case .unzip: "unzip -qq \(keepExisting ? "-n" : "-o") \(archive) -d \(to)"
    }
    try await ssh.run(script)
  }

  func extract(_ item: ArchiveItem, _ dest: String) async throws -> String {
    guard let raw = item.raw else { throw SshException(tr("remote_archive.cannot_extract", ["path": item.path])) }
    let archive = shQuote(path), to = shQuote(dest)
    let script = switch tool {
    case .bsdtar: "bsdtar -xf \(archive) -C \(to) -- \(shQuote(escapeTarPattern(raw)))"
    case .tar: "tar -x \(compression(path)) -f \(archive) -C \(to) -- \(shQuote(raw))"
    case .unzip: "unzip -qq -o \(archive) \(shQuote(bracketUnzipPattern(raw))) -d \(to)"
    }
    try await ssh.run(script)
    return PathContext.posix.join(dest, item.path)
  }
}

private nonisolated func bracketUnzipPattern(_ raw: String) -> String {
  var out = String.UnicodeScalarView()
  for c in raw.unicodeScalars {
    if "*?[".unicodeScalars.contains(c) { out.append(contentsOf: "[\(c)]".unicodeScalars) } else { out.append(c) }
  }
  return String(out)
}

private nonisolated func compression(_ path: String) -> String { path.lowercased().hasSuffix(".tar.xz") ? "-J" : "-z" }

private nonisolated let gnuLine = try! Regex(
  #"^([-dlhcbps])\S*\s+\S+\s+(\d+)\s+(\d{4})-(\d{2})-(\d{2})\s+(\d{2}):(\d{2})(?::\d{2})?\s(.*)$"#
).matchingSemantics(.unicodeScalar)

private nonisolated let zipinfoLine = try! Regex(
  #"^([-dl])\S*\s+\S+\s+\S+\s+(\d+)\s+\S+\s+\d+\s+\S+\s+(\d{4})(\d{2})(\d{2})\.(\d{2})(\d{2})\d{2}\s(.*)$"#
).matchingSemantics(.unicodeScalar)

private nonisolated func listedItem(_ m: Regex<AnyRegexOutput>.Match) -> ArchiveItem? {
  let n = (2...7).map { Int(regexGroup(m, $0)!)! }
  return makeArchiveItem(type: regexGroup(m, 1)!, listed: regexGroup(m, 8)!, size: n[0], modified: localDateTime(n[1], n[2], n[3], n[4], n[5]))
}

nonisolated func parseGnuTarListing(_ output: String) -> [ArchiveItem] {
  output.components(separatedBy: "\n").compactMap { $0.firstMatch(of: gnuLine).flatMap(listedItem) }
}

nonisolated func parseZipinfoListing(_ output: String) -> [ArchiveItem] {
  output.components(separatedBy: "\n").compactMap { $0.firstMatch(of: zipinfoLine).flatMap(listedItem) }
}

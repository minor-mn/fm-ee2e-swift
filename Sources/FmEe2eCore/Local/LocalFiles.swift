import Darwin
import Foundation

/// ファイル操作の失敗。
nonisolated struct FileSystemException: Error, CustomStringConvertible {
  init(_ message: String = "", _ path: String? = nil) { self.message = message; self.path = path }
  let message: String
  let path: String?
  var description: String { "FileSystemException: \(message)" + (path.map { ", path = '\($0)'" } ?? "") }
}

nonisolated enum FileSystemEntityType: Sendable { case file, directory, link, notFound, other }

nonisolated struct FileStat: Sendable {
  let type: FileSystemEntityType
  let size: Int
  let modified: Date
  let mode: Int
  static let notFound = FileStat(type: .notFound, size: -1, modified: Date(timeIntervalSince1970: 0), mode: 0)
}

private nonisolated func fileStat(_ path: String, follow: Bool) -> FileStat {
  var st = Darwin.stat()
  guard (path.withCString { follow ? stat($0, &st) : lstat($0, &st) }) == 0 else { return .notFound }
  let type: FileSystemEntityType = switch st.st_mode & S_IFMT {
  case S_IFREG: .file
  case S_IFDIR: .directory
  case S_IFLNK: .link
  default: .other
  }
  let modified = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000)
  return FileStat(type: type, size: Int(st.st_size), modified: modified, mode: Int(st.st_mode))
}

nonisolated func statPath(_ path: String) -> FileStat { fileStat(path, follow: true) }
nonisolated func lstatPath(_ path: String) -> FileStat { fileStat(path, follow: false) }

nonisolated func symlinkTarget(_ path: String) -> String? {
  let path = p.absolute(path)
  guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return nil }
  return p.normalize(destination.hasPrefix("/") ? destination : p.join(p.dirname(path), destination))
}

nonisolated func listDirectory(_ dir: String) throws -> [String] {
  do { return try FileManager.default.contentsOfDirectory(atPath: dir).map { p.join(dir, $0) } }
  catch { throw FileSystemException("Directory listing failed: \((error as NSError).localizedDescription)", dir) }
}

/// 一覧に出すファイル・フォルダー。
enum LocalSource {
  case file(String, Int)
  case dir(String)

  var path: String {
    switch self {
    case let .file(path, _), let .dir(path): path
    }
  }

  var isDir: Bool {
    if case .dir = self { return true }
    return false
  }

  var fileSize: Int? {
    if case let .file(_, size) = self { return size }
    return nil
  }
}

func localSourceOf(_ path: String, _ stat: FileStat) -> LocalSource? {
  switch stat.type {
  case .file: .file(path, stat.size)
  case .directory: .dir(path)
  default: nil
  }
}

func dirNames(_ dir: String) async throws -> Set<String> { Set(try listDirectory(dir).map { p.basename($0) }) }

nonisolated func uniqueName(_ name: String, _ existing: Set<String>) -> String {
  guard existing.contains(name) else { return name }
  let ext = p.extension(name)
  let base = ext.isEmpty ? name : String(name.unicodeScalars.dropLast(ext.unicodeScalars.count))
  var i = 1
  while existing.contains("\(base) (\(i))\(ext)") { i += 1 }
  return "\(base) (\(i))\(ext)"
}

private var openTemps: [String] = []

func createOpenTemp() async throws -> String {
  var template = Array(p.join(NSTemporaryDirectory(), "fm-ee2e-open-XXXXXX").utf8CString)
  guard mkdtemp(&template) != nil else {
    throw FileSystemException("Creation of temporary directory failed: \(String(cString: strerror(errno)))", NSTemporaryDirectory())
  }
  let dir = String(cString: template)
  openTemps.append(dir)
  return dir
}

func deleteOpenTemps() async {
  for dir in openTemps { try? FileManager.default.removeItem(atPath: dir) }
  openTemps.removeAll()
}

func copyPath(_ from: String, _ to: String) async throws { try await runFileCommand("/bin/cp", ["-Rp", "--", from, to]) }
func movePath(_ from: String, _ to: String) async throws { try await runFileCommand("/bin/mv", ["--", from, to]) }

private func runFileCommand(_ command: String, _ args: [String]) async throws {
  let result = try await runProcess(command, args)
  if result.exitCode != 0 {
    throw FileSystemException(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines), args.last)
  }
}

func shouldEditInTerminal(_ path: String) async -> Bool {
  guard let result = try? await runProcess("/usr/bin/osascript", ["-l", "JavaScript", "-e", editCheckScript, p.absolute(path)]) else {
    return false
  }
  return result.exitCode == 0 && result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
}

private let editCheckScript = #"""
  ObjC.import("AppKit");
  function run(argv) {
    const ws = $.NSWorkspace.sharedWorkspace;
    const path = argv[0];
    const type = ObjC.unwrap(ws.typeOfFileError(path, null)) || "public.data";
    const unknown = type === "public.data" || type.startsWith("dyn.");
    if (!unknown && !ws.typeConformsToType(type, "public.text")) return false;
    const ext = ObjC.unwrap($(path).pathExtension).toLowerCase();
    const plist = ObjC.deepUnwrap($.NSDictionary.dictionaryWithContentsOfFile(
      $("~/Library/Preferences/com.apple.LaunchServices/com.apple.launchservices.secure.plist").stringByExpandingTildeInPath));
    const handlers = (plist && plist.LSHandlers) || [];
    const assigned = handlers.some(h => {
      const role = h.LSHandlerRoleAll || h.LSHandlerRoleViewer || h.LSHandlerRoleEditor;
      if (!role || role === "-") return false;
      if (h.LSHandlerContentType === type) return true;
      return ext !== "" && h.LSHandlerContentTagClass === "public.filename-extension"
        && String(h.LSHandlerContentTag).toLowerCase() === ext;
    });
    return !assigned;
  }
  """#

func openFile(_ path: String) async throws {
  let result = try await runProcess("/usr/bin/open", [p.absolute(path)])
  if result.exitCode != 0 { throw FileSystemException(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines), path) }
}

func moveToTrash(_ path: String) async throws {
  let result = try await runProcess("/usr/bin/trash", [p.absolute(path)])
  if result.exitCode != 0 { throw FileSystemException(tr("local_files.trash_failed"), path) }
}

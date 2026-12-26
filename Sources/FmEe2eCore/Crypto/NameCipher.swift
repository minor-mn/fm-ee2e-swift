import CryptoKit
import Darwin
import Foundation

extension Data {
  /// RFC 4648 Base64url（パディングなし）。
  nonisolated func base64UrlEncodedString() -> String {
    base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }
}

/// Drive上のファイル名・フォルダー名の暗号化（v1）。
nonisolated struct NameCipher: Sendable {
  init(_ key: Data) {
    nameKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key), salt: Data(), info: Self.info, outputByteCount: 32)
  }

  static let version: UInt8 = 1
  private static let info = Data("fm-ee2e v1 name key".utf8)
  private let nameKey: SymmetricKey

  private static func split(_ name: String) -> (stem: String, ext: String) {
    let bytes = Array(name.utf8)
    guard let dot = bytes.lastIndex(of: UInt8(ascii: ".")), dot > 0 else { return (name, "") }
    return (String(decoding: bytes[..<dot], as: UTF8.self), String(decoding: bytes[dot...], as: UTF8.self))
  }

  private static func aad(_ isFolder: Bool, _ ext: String) -> Data { Data((isFolder ? "dir" : "file:\(ext)").utf8) }

  func encrypt(_ name: String, isFolder: Bool) -> String {
    let (stem, ext) = isFolder ? (name, "") : Self.split(name)
    let box = try! AES.GCM.seal(Data(stem.utf8), using: nameKey, authenticating: Self.aad(isFolder, ext))
    let bytes = Data([Self.version]) + Data(box.nonce) + box.ciphertext + box.tag
    return "\(bytes.base64UrlEncodedString())\(ext)"
  }

  func decrypt(_ name: String, isFolder: Bool) -> String? {
    let (encoded, ext) = isFolder ? (name, "") : Self.split(name)
    guard let decoded = decodeBase64(encoded, requirePadding: false) else { return nil }
    let bytes = [UInt8](decoded)
    guard bytes.count >= 1 + 12 + 16, bytes[0] == Self.version,
      let box = try? AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: bytes[1..<13]), ciphertext: bytes[13..<(bytes.count - 16)], tag: bytes[(bytes.count - 16)...]),
      let stem = try? AES.GCM.open(box, using: nameKey, authenticating: Self.aad(isFolder, ext)),
      let text = String(validating: stem, as: UTF8.self)
    else { return nil }
    return "\(text)\(ext)"
  }
}

/// 標準・URL 用どちらの Base64 も厳密に読む（空白混入・不正パディング・余りビット非0はすべて nil）。
nonisolated func decodeBase64(_ text: String, requirePadding: Bool) -> Data? {
  var normalized = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
  if !requirePadding && !normalized.contains("=") {
    let rem = normalized.utf8.count % 4
    if rem == 1 { return nil }
    if rem > 1 { normalized += String(repeating: "=", count: 4 - rem) }
  }
  guard let data = Data(base64Encoded: normalized), data.base64EncodedString() == normalized else { return nil }
  return data
}

/// 鍵ファイルのテキスト形式（fm-ee2e-key-v1 + 32バイト Base64）。
enum KeyFile {
  static let header = "fm-ee2e-key-v1"
  static let keyLength = 32

  static func generate() -> Data { randomBytes(keyLength) }

  static func encode(_ key: Data) -> String {
    precondition(key.count == keyLength, "鍵は\(keyLength)バイトである必要があります。")
    return "\(header)\n\(key.base64EncodedString())\n"
  }

  static func decode(_ text: String) throws -> Data {
    let blank = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
    let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: blank) }.filter { !$0.isEmpty }
    guard lines.count == 2, lines[0] == header else { throw AppError(tr("key_file.bad_format", ["header": header])) }
    guard let key = decodeBase64(lines[1], requirePadding: true) else { throw AppError(tr("key_file.bad_base64")) }
    guard key.count == keyLength else { throw AppError(tr("key_file.bad_length", ["expected": keyLength, "actual": key.count])) }
    return key
  }

  static func load(_ file: String) async throws -> Data? {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: file, isDirectory: &isDir), !isDir.boolValue else { return nil }
    return try decode(String(contentsOfFile: file, encoding: .utf8))
  }

  static func save(_ file: String, _ key: Data) async throws {
    let text = encode(key)
    try FileManager.default.createDirectory(atPath: p.dirname(file), withIntermediateDirectories: true)
    let fd = Darwin.open(file, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: file]) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
      if fchmod(fd, 0o600) != 0 { throw AppError(tr("key_file.cannot_set_permission", ["reason": String(cString: strerror(errno))])) }
      try handle.write(contentsOf: Data(text.utf8))
      try handle.synchronize()
      try handle.close()
    } catch {
      try? handle.close()
      unlink(file)
      throw error
    }
  }
}

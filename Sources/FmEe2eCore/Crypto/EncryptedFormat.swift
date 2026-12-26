import CryptoKit
import Darwin
import Foundation
import Security

nonisolated protocol Aead: Sendable {
  func seal(_ key: Data, _ nonce: Data, _ plain: Data, _ aad: Data) throws -> Data
  func open(_ key: Data, _ nonce: Data, _ sealed: Data, _ aad: Data) throws -> Data
}

nonisolated struct AuthenticationException: Error, CustomStringConvertible {
  var description: String { "AuthenticationException" }
}

nonisolated struct CryptoKitAead: Aead {
  static let tagLength = 16
  static func load() -> CryptoKitAead { CryptoKitAead() }

  func seal(_ key: Data, _ nonce: Data, _ plain: Data, _ aad: Data) throws -> Data {
    let box = try AES.GCM.seal(plain, using: Self.symmetricKey(key, nonce), nonce: AES.GCM.Nonce(data: nonce), authenticating: aad)
    return box.ciphertext + box.tag
  }

  func open(_ key: Data, _ nonce: Data, _ sealed: Data, _ aad: Data) throws -> Data {
    guard sealed.count >= Self.tagLength else { throw AuthenticationException() }
    let symmetric = Self.symmetricKey(key, nonce)
    let cipherLength = sealed.count - Self.tagLength, start = sealed.startIndex
    do {
      let box = try AES.GCM.SealedBox(
        nonce: AES.GCM.Nonce(data: nonce),
        ciphertext: sealed[start..<start + cipherLength],
        tag: sealed[(start + cipherLength)...]
      )
      return try AES.GCM.open(box, using: symmetric, authenticating: aad)
    } catch CryptoKitError.authenticationFailure {
      throw AuthenticationException()
    }
  }

  private static func symmetricKey(_ key: Data, _ nonce: Data) -> SymmetricKey {
    precondition(key.count == 32 && nonce.count == 12, "鍵は32バイト、nonceは12バイトである必要があります。")
    return SymmetricKey(data: key)
  }
}

nonisolated func randomBytes(_ count: Int) -> Data {
  var bytes = Data(count: count)
  let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
  precondition(status == errSecSuccess, "乱数を作れません。")
  return bytes
}

/// 暗号化ファイルの形式（v1）。
nonisolated struct EncryptedFormat: Sendable {
  init(_ aead: any Aead, chunkSize: Int = defaultChunkSize) {
    precondition(chunkSize > 0 && chunkSize <= Self.maxChunkSize, "chunkSize が不正です（\(chunkSize)）。")
    self.aead = aead
    self.chunkSize = chunkSize
  }

  static let magic: [UInt8] = [0x46, 0x4d, 0x45, 0x45, 0x32, 0x45] // "FMEE2E"
  static let version: UInt8 = 1
  static let headerLength = 52
  static let tagLength = 16
  static let defaultChunkSize = 1024 * 1024
  static let maxChunkSize = 16 * 1024 * 1024
  private static let keyIdLabel = Data("fm-ee2e key id v1".utf8)
  private static let fileKeyInfo = Data("fm-ee2e v1 file key".utf8)

  let aead: any Aead
  let chunkSize: Int

  static func keyId(_ key: Data) -> Data { Data(SHA256.hash(data: keyIdLabel + key).prefix(8)) }

  func encryptedLength(_ plainLength: Int) -> Int {
    let chunks = plainLength == 0 ? 1 : (plainLength + chunkSize - 1) / chunkSize
    return Self.headerLength + plainLength + chunks * Self.tagLength
  }

  static func hasMagic(_ bytes: Data) -> Bool { bytes.count >= magic.count && bytes.prefix(magic.count).elementsEqual(magic) }

  func encrypt(read: (Int) throws -> Data, write: (Data) throws -> Void, key: Data) throws {
    try encrypt(read: read, write: write, key: key, salt: randomBytes(32))
  }

  func encrypt(read: (Int) throws -> Data, write: (Data) throws -> Void, key: Data, salt: Data) throws {
    var header = Data(count: Self.headerLength)
    header.replaceSubrange(0..<6, with: Self.magic)
    header[6] = Self.version
    header.replaceSubrange(8..<16, with: Self.keyId(key))
    header.replaceSubrange(16..<20, with: withUnsafeBytes(of: UInt32(chunkSize).bigEndian) { Data($0) })
    header.replaceSubrange(20..<52, with: salt)
    try write(header)

    let fileKey = Self.fileKey(key, salt)
    var current = try read(chunkSize), index = 0
    while true {
      let next = current.count == chunkSize ? try read(chunkSize) : Data()
      let isFinal = next.isEmpty
      try write(aead.seal(fileKey, Self.nonce(index, isFinal), current, header))
      if isFinal { break }
      current = next
      index += 1
    }
  }

  func decrypt(read: (Int) throws -> Data, write: (Data) throws -> Void, key: Data) throws {
    let header = try read(Self.headerLength)
    guard Self.hasMagic(header) else { throw NotEncryptedException() }
    guard header.count >= Self.headerLength else { throw CorruptedFileException(tr("encrypted_format.truncated_header")) }
    let bytes = [UInt8](header)
    guard bytes[6] == Self.version else { throw CorruptedFileException(tr("encrypted_format.unsupported_version", ["version": bytes[6]])) }
    guard bytes[8..<16].elementsEqual(Self.keyId(key)) else { throw WrongKeyException() }
    let fileChunkSize = bytes[16..<20].reduce(0) { $0 << 8 | Int($1) }
    guard fileChunkSize > 0 && fileChunkSize <= Self.maxChunkSize else {
      throw CorruptedFileException(tr("encrypted_format.bad_chunk_size", ["size": fileChunkSize]))
    }
    let fileKey = Self.fileKey(key, Data(bytes[20..<52])), blockSize = fileChunkSize + Self.tagLength
    var current = try read(blockSize), index = 0
    while true {
      guard current.count >= Self.tagLength else { throw CorruptedFileException(tr("encrypted_format.truncated_data")) }
      let next = current.count == blockSize ? try read(blockSize) : Data()
      let isFinal = next.isEmpty
      let plain: Data
      do { plain = try aead.open(fileKey, Self.nonce(index, isFinal), current, header) }
      catch is AuthenticationException { throw CorruptedFileException(tr("encrypted_format.tampered")) }
      try write(plain)
      if isFinal { break }
      current = next
      index += 1
    }
  }

  func encrypt(from: String, to: String, key: Data) async throws {
    try await Self.detached { [self] in try Self.pipe(from: from, to: to) { try encrypt(read: $0, write: $1, key: key) } }
  }

  func decrypt(from: String, to: String, key: Data) async throws {
    try await Self.detached { [self] in try decrypt(from: from, to: to, key: key, onRead: { _ in }) }
  }

  func decryptWithHashes(from: String, to: String, key: Data) async throws -> (cipherHash: String, plainHash: String) {
    let task = Task.detached { [self] () throws -> (String, String) in
      var cipher = SHA256(), plain = SHA256()
      try Self.pipe(from: from, to: to) { read, write in
        try decrypt(
          read: { let b = try read($0); cipher.update(data: b); return b },
          write: { plain.update(data: $0); try write($0) },
          key: key
        )
      }
      func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
      return (hex(cipher.finalize()), hex(plain.finalize()))
    }
    return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
  }

  private static func detached(_ body: @escaping @Sendable () throws -> Void) async throws {
    let task = Task.detached { try body() }
    try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
  }

  func decrypt(from: String, to: String, key: Data, onRead: (Data) -> Void) throws {
    try Self.pipe(from: from, to: to) { read, write in
      try decrypt(read: { let b = try read($0); onRead(b); return b }, write: write, key: key)
    }
  }

  private static func pipe(from: String, to: String, _ body: (_ read: (Int) throws -> Data, _ write: (Data) throws -> Void) throws -> Void) throws {
    let input = try FileHandle(fileDescriptor: openFile(from, O_RDONLY), closeOnDealloc: true)
    let output = try FileHandle(fileDescriptor: openFile(to, O_WRONLY | O_CREAT | O_TRUNC), closeOnDealloc: true)
    try body(
      { length in
        try Task.checkCancellation()
        var bytes = Data()
        while bytes.count < length, let more = try input.read(upToCount: length - bytes.count), !more.isEmpty { bytes.append(more) }
        return bytes
      },
      { try output.write(contentsOf: $0) }
    )
    try output.close()
  }

  private static func openFile(_ path: String, _ flags: Int32) throws -> Int32 {
    let fd = Darwin.open(path, flags | O_CLOEXEC, 0o666)
    guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: path]) }
    return fd
  }

  private static func fileKey(_ key: Data, _ salt: Data) -> Data {
    HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key), salt: salt, info: fileKeyInfo, outputByteCount: 32)
      .withUnsafeBytes { Data($0) }
  }

  private static func nonce(_ index: Int, _ isFinal: Bool) -> Data {
    var nonce = Data(count: 12)
    nonce.replaceSubrange(3..<11, with: withUnsafeBytes(of: UInt64(index).bigEndian) { Data($0) })
    nonce[11] = isFinal ? 1 : 0
    return nonce
  }
}

nonisolated struct NotEncryptedException: Error, CustomStringConvertible { var description: String { tr("encrypted_format.not_encrypted") } }
nonisolated struct WrongKeyException: Error, CustomStringConvertible { var description: String { tr("encrypted_format.wrong_key") } }
nonisolated struct CorruptedFileException: Error, CustomStringConvertible {
  init(_ message: String) { self.message = message }
  let message: String
  var description: String { message }
}

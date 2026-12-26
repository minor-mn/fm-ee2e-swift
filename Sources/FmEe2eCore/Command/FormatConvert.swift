import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 画像の変換先フォーマットと大きさを選ぶ小窓（F）。
final class FormatDialog: Modal {
  init(_ title: String, _ options: [String], width: Int, height: Int, _ close: @escaping (((Int, Int, Int))?) -> Void) {
    self.options = options; originalWidth = width; originalHeight = height; self.close = close
    widthField = InputField(initial: String(width))
    heightField = InputField(initial: String(height))
    widthField.selectAll()
    super.init(title)
  }

  let options: [String]
  let originalWidth: Int
  let originalHeight: Int
  let close: (((Int, Int, Int))?) -> Void
  private let widthField: InputField
  private let heightField: InputField
  private var editingHeight = false
  private var index = 0
  private static let fieldWidth = 6
  private static let sizeColumn = fieldWidth * 2 + 5

  override var focusedField: InputField? { editingHeight ? heightField : widthField }
  override func bodyHeight(_ innerWidth: Int) -> Int { max(options.count, 1) }

  override func preferredWidth(_ screen: Screen) -> Int {
    let listWidth = options.map(textWidth).max().map { $0 + 2 } ?? 2
    return min(screen.width - 4, max(textWidth(title) + 8, Self.sizeColumn + listWidth + 4, hintsWidth + 4))
  }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ innerWidth: Int) {
    let w = Self.fieldWidth
    widthField.draw(screen, x, y, w, focused: !editingHeight)
    screen.text(x + w, y, " x ", background.copyWith(fg: Palette.muted))
    heightField.draw(screen, x + w + 3, y, w, focused: editingHeight)
    let listX = x + Self.sizeColumn, listWidth = max(1, innerWidth - Self.sizeColumn)
    for (i, option) in options.enumerated() where i < bodyRows {
      drawListRow(screen, listX, y + i, listWidth, option, selected: i == index)
    }
  }

  override var hints: [(String, String)] {
    [("↑↓", tr("dialogs.hint.select")), ("Tab", tr("format.hint.size")), ("Enter", tr("dialogs.hint.decide")), ("Esc", tr("dialogs.cancel"))]
  }

  override func handleKey(_ key: Key) {
    switch key.name {
    case "escape": close(nil)
    case "enter":
      guard let w = Int(widthField.value), let h = Int(heightField.value), w > 0, h > 0 else { return }
      close((index, w, h))
    case "up": index = cycled(index, by: -1, in: options.count)
    case "down": index = cycled(index, by: 1, in: options.count)
    case "tab", "backTab":
      editingHeight.toggle()
      focusedField?.selectAll()
    default:
      let field = editingHeight ? heightField : widthField
      if let char = key.char, !char.allSatisfy({ ("0"..."9").contains($0) }) { return }
      let handled: Bool
      if let paste = key.paste {
        let digits = paste.filter { ("0"..."9").contains($0) }
        handled = digits.isEmpty ? false : field.handleKey(.paste(digits))
      } else {
        handled = field.handleKey(key)
      }
      if handled { follow() }
    }
  }

  private func follow() {
    if editingHeight {
      guard let h = Int(heightField.value), h > 0 else { return }
      widthField.set(String(max(1, Int((Double(h) * Double(originalWidth) / Double(originalHeight)).rounded()))))
    } else {
      guard let w = Int(widthField.value), w > 0 else { return }
      heightField.set(String(max(1, Int((Double(w) * Double(originalHeight) / Double(originalWidth)).rounded()))))
    }
  }
}

struct FormatTarget {
  let name: String
  let convert: (_ from: String, _ to: String) async throws -> Void
}

private(set) var formatConversions: [String: [FormatTarget]] = [:]
private let formatAliases = ["jpeg": "jpg", "tif": "tiff", "aif": "aiff"]
private let resizableImages: Set<String> = ["png", "jpg", "tiff", "webp"]
private let imageIOTypes: [String: UTType] = ["png": .png, "jpg": .jpeg, "tiff": .tiff]

func locateConverters() {
  var table: [String: [FormatTarget]] = [:]
  func add(_ command: String, _ sources: [String], _ target: String, _ arguments: @escaping (String, String) -> [String]) {
    let path = resolveExecutable(command)
    guard path.contains("/") else { return }
    for source in sources where (formatAliases[source] ?? source) != target {
      table[source, default: []].append(FormatTarget(name: target) { from, to in try await runOrThrow(path, arguments(from, to)) })
    }
  }
  add("cwebp", ["png", "jpg", "jpeg", "tif", "tiff"], "webp") { ["-quiet", "-lossless", $0, "-o", $1] }
  add("gif2webp", ["gif"], "webp") { ["-quiet", $0, "-o", $1] }
  add("dwebp", ["webp"], "png") { ["-quiet", $0, "-o", $1] }
  add("ffmpeg", ["webp"], "jpg") { ["-nostdin", "-loglevel", "error", "-n", "-i", $0, "-q:v", "2", $1] }
  let videos = ["mov", "mp4", "m4v"]
  let sounds = ["wav", "aif", "aiff", "aifc", "caf", "m4a", "m4b", "mp3", "aac", "flac", "au", "snd"] + videos
  add("afconvert", sounds, "wav") { ["-f", "WAVE", "-d", "LEI24", $0, $1] }
  add("afconvert", sounds, "aiff") { ["-f", "AIFF", "-d", "BEI24", $0, $1] }
  add("afconvert", sounds, "flac") { ["-f", "flac", "-d", "flac", $0, $1] }
  add("afconvert", sounds, "m4a") { ["-f", "m4af", "-d", "aac", "-s", "3", "-u", "vbrq", "127", $0, $1] }
  add("ffmpeg", sounds, "mp3") { ["-nostdin", "-loglevel", "error", "-n", "-i", $0, "-vn", "-codec:a", "libmp3lame", "-q:a", "0", $1] }
  for target in videos { add("avconvert", videos, target) { ["--source", $0, "--preset", "PresetHighestQuality", "--output", $1] } }
  for source in ["tif", "tiff"] {
    table[source, default: []].append(FormatTarget(name: "png") { from, to in try await convertImage(from, to, .png) })
  }
  formatConversions = table
}

private func imageFailed(_ from: String) -> AppError { AppError(tr("format.image_failed", ["name": p.basename(from)])) }
private struct ImageInfo { let width: Int, height: Int, orientation: Int }

nonisolated private func openImage(_ path: String) -> (CGImageSource, ImageInfo)? {
  guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
    let width = props[kCGImagePropertyPixelWidth] as? Int,
    let height = props[kCGImagePropertyPixelHeight] as? Int
  else { return nil }
  return (source, ImageInfo(width: width, height: height, orientation: props[kCGImagePropertyOrientation] as? Int ?? 1))
}

private func convertImage(_ from: String, _ to: String, _ type: UTType) async throws {
  let failed = imageFailed(from)
  let image = try await Task.detached { () -> CGImage in
    guard let (source, _) = openImage(from), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw failed }
    return image
  }.value
  try await writeImage(image, to, type, failed)
}

private var pngToWebp: FormatTarget? { formatConversions["png"]?.first { $0.name == "webp" } }
private func canWriteResized(_ format: String) -> Bool { imageIOTypes[format] != nil || (format == "webp" && pngToWebp != nil) }

private func imageSize(_ path: String) async -> (Int, Int)? {
  await Task.detached { () -> (Int, Int)? in
    guard let (_, info) = openImage(path) else { return nil }
    return info.orientation >= 5 ? (info.height, info.width) : (info.width, info.height)
  }.value
}

private func writeResized(_ from: String, _ to: String, _ width: Int, _ height: Int, _ format: String) async throws {
  let failed = imageFailed(from)
  let image = try await Task.detached { () -> CGImage in
    guard let (source, info) = openImage(from),
      let original = CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: max(info.width, info.height),
      ] as CFDictionary)
    else { throw failed }
    let space = original.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw failed }
    ctx.interpolationQuality = .high
    ctx.draw(original, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let resized = ctx.makeImage() else { throw failed }
    return resized
  }.value
  if let type = imageIOTypes[format] { try await writeImage(image, to, type, failed); return }
  guard let webp = pngToWebp else { throw failed }
  let temp = try makeTempDir("fm-ee2e-resize-")
  defer { try? FileManager.default.removeItem(atPath: temp) }
  let png = p.join(temp, "resized.png")
  try await writeImage(image, png, .png, failed)
  try await webp.convert(png, to)
}

private func writeImage(_ image: CGImage, _ to: String, _ type: UTType, _ failed: AppError) async throws {
  try await Task.detached {
    guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: to) as CFURL, type.identifier as CFString, 1, nil) else { throw failed }
    CGImageDestinationAddImage(dest, image, type == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary : nil)
    if !CGImageDestinationFinalize(dest) { throw failed }
  }.value
}

private func formatKey(_ entry: Entry) -> String? {
  guard !entry.isDir else { return nil }
  let ext = p.extension(entry.name)
  guard !ext.isEmpty else { return nil }
  let key = String(ext.dropFirst()).lowercased()
  return formatConversions[key] == nil ? nil : formatAliases[key] ?? key
}

func formatTargets(_ entry: Entry) -> [FormatTarget] {
  guard !entry.isDir else { return [] }
  let ext = p.extension(entry.name)
  return ext.isEmpty ? [] : formatConversions[String(ext.dropFirst()).lowercased()] ?? []
}

/// 対象のファイルを別のフォーマットに変換する（F・F9）。
final class LocalFormat: Command {
  override var label: String { "Format" }
  override var writes: Bool { true }

  override func available(_ pane: Pane) -> Bool {
    let targets = pane.targetsFor()
    guard let first = targets.first.flatMap({ formatKey($0.entry) }) else { return false }
    return targets.allSatisfy { formatKey($0.entry) == first }
  }

  override func run(_ c: CommandContext) async {
    guard let first = c.targets.first else { return }
    let formats = formatTargets(first.entry)
    guard !formats.isEmpty else { return }
    let pane = c.pane as! LocalPane, from = p.absolute(pane.pathOfMark(first))
    if c.targets.count == 1, let key = formatKey(first.entry), resizableImages.contains(key), let (width, height) = await imageSize(from) {
      let same = canWriteResized(key) ? [key] : []
      let names = same + formats.map(\.name)
      guard let (choice, newWidth, newHeight) = await c.app.showModal({ FormatDialog(tr("format.title"), names, width: width, height: height, $0) }) else { return }
      let name = names[choice]
      if newWidth == width && newHeight == height && choice >= same.count {
        await convertOne(c, first, from, outputName(first.entry, name)) { try await formats[choice - same.count].convert($0, $1) }
      } else {
        await convertOne(c, first, from, "\(p.withoutExtension(first.entry.name))-\(newWidth)x\(newHeight).\(name)") {
          try await writeResized($0, $1, newWidth, newHeight, name)
        }
      }
      return
    }
    guard let choice = await c.app.askChoice(tr("format.title"), formats.map(\.name)) else { return }
    let format = formats[choice]
    if c.targets.count > 1 {
      await convertAll(c, pane, format)
    } else {
      await convertOne(c, first, from, outputName(first.entry, format.name)) { try await format.convert($0, $1) }
    }
  }

  private func outputName(_ entry: Entry, _ format: String) -> String { "\(p.withoutExtension(entry.name)).\(format)" }

  private func convertOne(_ c: CommandContext, _ first: Mark, _ from: String, _ initial: String, _ convert: @escaping (String, String) async throws -> Void) async {
    let existing: Set<String>
    do { existing = try await dirNames(first.parent) } catch { await c.app.showError(error); return }
    let name = await askName(c.app, tr("format.title"), message: tr("format.name"), initial: initial, selectStem: true, existing: existing)
    await applyName(c.pane, name) { try await convert(from, p.join(p.absolute(first.parent), $0)) }
  }

  private func convertAll(_ c: CommandContext, _ pane: LocalPane, _ format: FormatTarget) async {
    let jobs = c.targets.map { (from: p.absolute(pane.pathOfMark($0)), to: p.join(p.absolute($0.parent), outputName($0.entry, format.name))) }
    var taken: [String] = []
    do {
      var names: [String: Set<String>] = [:], seen = Set<String>()
      for job in jobs {
        let dir = p.dirname(job.to)
        if names[dir] == nil { names[dir] = try await dirNames(dir) }
        let name = p.basename(job.to)
        if names[dir]!.contains(name) || !seen.insert(job.to).inserted { taken.append(name) }
      }
    } catch { await c.app.showError(error); return }
    if !taken.isEmpty { c.app.showStatus(tr("format.exists", ["names": taken.joined(separator: ", ")])); return }
    do {
      try await c.app.withProgress(tr("format.converting", ["count": jobs.count])) {
        for job in jobs { try await format.convert(job.from, job.to) }
      }
    } catch { await c.app.showError(error) }
    pane.marks.clear()
    await pane.load()
  }
}

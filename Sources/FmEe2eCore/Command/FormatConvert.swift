import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 変換先のフォーマット。[name] は拡張子（「.」なし）を兼ねる。
struct FormatTarget {
  let name: String

  /// [from] のファイルを変換して [to] に書く（どちらも絶対パス）。
  let convert: (_ from: String, _ to: String) async throws -> Void
}

/// 変換元の拡張子（「.」なし・小文字）ごとの、変換先のフォーマット。起動時に一度だけ [locateConverters] で作る。
/// 変換のコマンドが見つからなければ空。
private(set) var formatConversions: [String: [FormatTarget]] = [:]

/// PATH から変換のコマンドを探し、変換できる組み合わせ（[formatConversions]）を作る。
func locateConverters() {
  var table: [String: [FormatTarget]] = [:]
  /// [command] が PATH にあれば、[sources] の拡張子から [target] への変換を足す。[arguments] は元と先から引数を作る。
  func add(_ command: String, _ sources: [String], _ target: String, _ arguments: @escaping (String, String) -> [String]) {
    // 見つからなければ、名前がそのまま返る。
    let path = resolveExecutable(command)
    if !path.contains("/") {
      return
    }
    // 同じフォーマットへの変換は足さない（wav から wav、aif から aiff など）。
    for source in sources where (formatAliases[source] ?? source) != target {
      table[source, default: []].append(FormatTarget(name: target) { from, to in try await runOrThrow(path, arguments(from, to)) })
    }
  }
  // WebP へは劣化させない（gif2webp は既定で劣化なし）。dwebp は PNG を書く。
  add("cwebp", ["png", "jpg", "jpeg", "tif", "tiff"], "webp") { ["-quiet", "-lossless", $0, "-o", $1] }
  add("gif2webp", ["gif"], "webp") { ["-quiet", $0, "-o", $1] }
  add("dwebp", ["webp"], "png") { ["-quiet", $0, "-o", $1] }
  // JPEG は劣化ありなので、画質を高くする（-q:v は 2 が高画質、既定はかなり粗い）。先があれば上書きしない（-n）。
  add("ffmpeg", ["webp"], "jpg") { ["-nostdin", "-loglevel", "error", "-n", "-i", $0, "-q:v", "2", $1] }
  // 音声と動画は macOS 標準の afconvert（音声）と avconvert（動画）で変換する。動画からの音声への変換は、音声だけを取り出す。
  let videos = ["mov", "mp4", "m4v"]
  let sounds = ["wav", "aif", "aiff", "aifc", "caf", "m4a", "m4b", "mp3", "aac", "flac", "au", "snd"] + videos
  // PCM は 24bit にして劣化させない。AAC は最高画質の VBR（固定ビットレートだと、低いサンプリングレートで失敗する）。
  add("afconvert", sounds, "wav") { ["-f", "WAVE", "-d", "LEI24", $0, $1] }
  add("afconvert", sounds, "aiff") { ["-f", "AIFF", "-d", "BEI24", $0, $1] }
  add("afconvert", sounds, "flac") { ["-f", "flac", "-d", "flac", $0, $1] }
  add("afconvert", sounds, "m4a") { ["-f", "m4af", "-d", "aac", "-s", "3", "-u", "vbrq", "127", $0, $1] }
  // macOS 標準では MP3 に書けないので ffmpeg を使う（-q:a 0 が最高画質の VBR）。
  add("ffmpeg", sounds, "mp3") { ["-nostdin", "-loglevel", "error", "-n", "-i", $0, "-vn", "-codec:a", "libmp3lame", "-q:a", "0", $1] }
  for target in videos {
    add("avconvert", videos, target) { ["--source", $0, "--preset", "PresetHighestQuality", "--output", $1] }
  }
  // TIFF から PNG へは、macOS 標準の ImageIO でアプリの中で変換する（sips は読めないファイルでも成功で終わり、失敗がわからない）。
  for source in ["tif", "tiff"] {
    table[source, default: []].append(FormatTarget(name: "png") { from, to in try await convertImage(from, to, UTType.png) })
  }
  formatConversions = table
}

/// [from] の画像を、ImageIO で [type] の形式にして [to] に書く。ページが複数あれば最初のページだけ。
private func convertImage(_ from: String, _ to: String, _ type: UTType) async throws {
  try await Task.detached {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: from) as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
      let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: to) as CFURL, type.identifier as CFString, 1, nil)
    else {
      throw AppError(tr("format.image_failed", ["name": p.basename(from)]))
    }
    CGImageDestinationAddImage(destination, image, nil)
    if !CGImageDestinationFinalize(destination) {
      throw AppError(tr("format.image_failed", ["name": p.basename(from)]))
    }
  }.value
}

/// 大きさを変えられる画像の拡張子（[formatAliases] で揃えたもの）。F で幅・高さを入れられる。
private let resizableImages: Set<String> = ["png", "jpg", "tiff", "webp"]

/// ImageIO で書けるフォーマット。webp は書けないので、PNG にしてから cwebp で変換する。
private let imageIOTypes: [String: UTType] = ["png": .png, "jpg": .jpeg, "tiff": .tiff]

/// 大きさを変えて同じフォーマットで書けるか。webp は cwebp（PNG から webp への変換）があるときだけ。
private func canWriteResized(_ format: String) -> Bool {
  imageIOTypes[format] != nil || (format == "webp" && pngToWebp != nil)
}

private var pngToWebp: FormatTarget? { formatConversions["png"]?.first { $0.name == "webp" } }

/// [path] の画像の、見たままの向きでの幅・高さ。読めなければ nil。
private func imageSize(_ path: String) async -> (Int, Int)? {
  await Task.detached { () -> (Int, Int)? in
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int
    else {
      return nil
    }
    // EXIF の向きが 5〜8 なら、90度回して見せるので幅と高さが入れ替わる。
    let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
    return orientation >= 5 ? (height, width) : (width, height)
  }.value
}

/// [from] の画像を、見たままの向きで幅 [width]・高さ [height] にして、フォーマット [format]（拡張子）で [to] に書く。
private func writeResized(_ from: String, _ to: String, _ width: Int, _ height: Int, _ format: String) async throws {
  let failed = AppError(tr("format.image_failed", ["name": p.basename(from)]))
  let image = try await Task.detached { () -> CGImage in
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: from) as CFURL, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let rawWidth = properties[kCGImagePropertyPixelWidth] as? Int,
      let rawHeight = properties[kCGImagePropertyPixelHeight] as? Int,
      // 元の大きさのまま、EXIF の向きを反映した画像を読む。
      let original = CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: max(rawWidth, rawHeight),
        ] as CFDictionary)
    else {
      throw failed
    }
    let space = original.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
    guard
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else {
      throw failed
    }
    context.interpolationQuality = .high
    context.draw(original, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let resized = context.makeImage() else { throw failed }
    return resized
  }.value
  if let type = imageIOTypes[format] {
    try await writeImage(image, to, type, failed)
    return
  }
  // webp は、一時フォルダーに PNG で書いてから cwebp で変換する。
  guard let webp = pngToWebp else { throw failed }
  let temp = try makeTempDir("fm-ee2e-resize-")
  defer { try? FileManager.default.removeItem(atPath: temp) }
  let png = p.join(temp, "resized.png")
  try await writeImage(image, png, .png, failed)
  try await webp.convert(png, to)
}

/// [image] を [type] の形式で [to] に書く。JPEG は画質を高くする。
private func writeImage(_ image: CGImage, _ to: String, _ type: UTType, _ failed: AppError) async throws {
  try await Task.detached {
    guard let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: to) as CFURL, type.identifier as CFString, 1, nil) else {
      throw failed
    }
    let options = type == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary : nil
    CGImageDestinationAddImage(destination, image, options)
    if !CGImageDestinationFinalize(destination) {
      throw failed
    }
  }.value
}

/// 書き方が違うだけで同じフォーマットの拡張子（小文字）を、表の名前に揃える。
private let formatAliases = ["jpeg": "jpg", "tif": "tiff", "aif": "aiff"]

/// [entry] の拡張子（「.」なし・小文字・[formatAliases] で揃えたもの）。変換できないもの（フォルダー・表にない拡張子）は nil。
private func formatKey(_ entry: Entry) -> String? {
  if entry.isDir {
    return nil
  }
  let ext = p.extension(entry.name)
  if ext.isEmpty {
    return nil
  }
  let key = String(ext.dropFirst()).lowercased()
  return formatConversions[key] == nil ? nil : formatAliases[key] ?? key
}

/// [entry] を変換できるフォーマット。フォルダーは変換しない。
func formatTargets(_ entry: Entry) -> [FormatTarget] {
  if entry.isDir {
    return []
  }
  let ext = p.extension(entry.name)
  return ext.isEmpty ? [] : formatConversions[String(ext.dropFirst()).lowercased()] ?? []
}

/// 対象のファイルを、別のフォーマットに変換する（F・F9）。対象は、マークがあればマークした全部、なければカーソルのファイル。
/// 変換先のフォーマットを選び、1つなら変換先の名前を聞く。2つ以上なら、名前は元の名前の拡張子を変えたものにする。
final class LocalFormat: Command {
  override var label: String { "Format" }

  override var writes: Bool { true }

  /// 対象がすべて変換できるファイルで、フォーマットが1種類のときだけ使える（フォルダーが混ざっていれば使えない）。
  override func available(_ pane: Pane) -> Bool {
    let targets = pane.targetsFor()
    guard let first = targets.first.flatMap({ formatKey($0.entry) }) else {
      return false
    }
    return targets.allSatisfy { formatKey($0.entry) == first }
  }

  override func run(_ c: CommandContext) async {
    guard let first = c.targets.first else {
      return
    }
    let formats = formatTargets(first.entry)
    if formats.isEmpty {
      return
    }
    let pane = c.pane as! LocalPane
    let from = p.absolute(pane.pathOfMark(first))
    // 画像1つなら、幅・高さも選べる小窓にする。一覧の先頭は、書けるなら同じフォーマット（大きさだけを変える）。
    if c.targets.count == 1, let key = formatKey(first.entry), resizableImages.contains(key), let (width, height) = await imageSize(from) {
      let same = canWriteResized(key) ? [key] : []
      let names = same + formats.map { $0.name }
      let picked = await c.app.showModal { close in FormatDialog(tr("format.title"), names, width: width, height: height, close) }
      guard let (choice, newWidth, newHeight) = picked else {
        return
      }
      let name = names[choice]
      // 大きさが同じで、別のフォーマットなら、これまでどおりの変換にする。
      if newWidth == width && newHeight == height && choice >= same.count {
        await convertOne(c, pane, first, from, outputName(first.entry, name)) { try await formats[choice - same.count].convert($0, $1) }
        return
      }
      let initial = "\(p.withoutExtension(first.entry.name))-\(newWidth)x\(newHeight).\(name)"
      await convertOne(c, pane, first, from, initial) { try await writeResized($0, $1, newWidth, newHeight, name) }
      return
    }
    guard let choice = await c.app.askChoice(tr("format.title"), formats.map { $0.name }) else {
      return
    }
    let format = formats[choice]
    if c.targets.count > 1 {
      await convertAll(c, pane, format)
      return
    }
    await convertOne(c, pane, first, from, outputName(first.entry, format.name)) { try await format.convert($0, $1) }
  }

  /// [first]（絶対パスは [from]）を、変換先の名前を聞いてから [convert] で変換する。名前は [initial] から始める。
  private func convertOne(
    _ c: CommandContext, _ pane: LocalPane, _ first: Mark, _ from: String, _ initial: String,
    _ convert: @escaping (String, String) async throws -> Void
  ) async {
    // 隠しファイルを表示していないときも衝突させないよう、実際のフォルダーの中身で確認する。
    let existing: Set<String>
    do {
      existing = try await dirNames(first.parent)
    } catch {
      await c.app.showError(error)
      return
    }
    // 拡張子の前までを選択した状態で開く。
    let name = await askName(c.app, tr("format.title"), message: tr("format.name"), initial: initial, selectStem: true, existing: existing)
    await applyName(c.pane, name) { name in try await convert(from, p.join(p.absolute(first.parent), name)) }
  }

  /// 元の名前の拡張子を、フォーマット [format] のもの（拡張子）に変えた名前。
  private func outputName(_ entry: Entry, _ format: String) -> String { "\(p.withoutExtension(entry.name)).\(format)" }

  /// マークした全部を、元の名前の拡張子を変えた名前で変換する。変換先にすでにある名前（変換先どうしの重なりを含む）が
  /// 1つでもあれば、何も変換しない。終わったらマークを外して読み直す。
  private func convertAll(_ c: CommandContext, _ pane: LocalPane, _ format: FormatTarget) async {
    let jobs = c.targets.map { (from: p.absolute(pane.pathOfMark($0)), to: p.join(p.absolute($0.parent), outputName($0.entry, format.name))) }
    var taken: [String] = []
    do {
      // 隠しファイルを表示していないときも衝突させないよう、実際のフォルダーの中身で確認する。
      var names: [String: Set<String>] = [:]
      var seen = Set<String>()
      for job in jobs {
        let dir = p.dirname(job.to)
        if names[dir] == nil {
          names[dir] = try await dirNames(dir)
        }
        let name = p.basename(job.to)
        if names[dir]!.contains(name) || !seen.insert(job.to).inserted {
          taken.append(name)
        }
      }
    } catch {
      await c.app.showError(error)
      return
    }
    if !taken.isEmpty {
      c.app.showStatus(tr("format.exists", ["names": taken.joined(separator: ", ")]))
      return
    }
    do {
      try await c.app.withProgress(tr("format.converting", ["count": jobs.count])) {
        for job in jobs {
          try await format.convert(job.from, job.to)
        }
      }
    } catch {
      await c.app.showError(error)
    }
    pane.marks.clear()
    await pane.load()
  }
}

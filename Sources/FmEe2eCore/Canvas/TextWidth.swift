import Foundation

/// 端末上の表示幅。全角（東アジアの広い文字・絵文字）は2、結合文字は0。
nonisolated func runeWidth(_ rune: UInt32) -> Int {
  if rune == 0 || rune < 0x20 || (rune >= 0x7f && rune < 0xa0) || isCombining(rune) { return 0 }
  return isWide(rune) ? 2 : 1
}

private nonisolated func isCombining(_ r: UInt32) -> Bool {
  (r >= 0x0300 && r <= 0x036f) || (r >= 0x1ab0 && r <= 0x1aff) || (r >= 0x1dc0 && r <= 0x1dff)
    || (r >= 0x200b && r <= 0x200f) || (r >= 0x20d0 && r <= 0x20ff) || (r >= 0x3099 && r <= 0x309a)
    || (r >= 0xfe00 && r <= 0xfe0f) || (r >= 0xfe20 && r <= 0xfe2f) || (r >= 0xe0100 && r <= 0xe01ef)
}

private nonisolated func isWide(_ r: UInt32) -> Bool {
  (r >= 0x1100 && r <= 0x115f) || (r >= 0x2e80 && r <= 0x303e) || (r >= 0x3041 && r <= 0x33ff)
    || (r >= 0x3400 && r <= 0x4dbf) || (r >= 0x4e00 && r <= 0x9fff) || (r >= 0xa000 && r <= 0xa4cf)
    || (r >= 0xac00 && r <= 0xd7a3) || (r >= 0xf900 && r <= 0xfaff) || (r >= 0xfe30 && r <= 0xfe4f)
    || (r >= 0xff00 && r <= 0xff60) || (r >= 0xffe0 && r <= 0xffe6) || (r >= 0x1f300 && r <= 0x1f64f)
    || (r >= 0x1f900 && r <= 0x1f9ff) || (r >= 0x20000 && r <= 0x3fffd)
}

/// macOS のファイル名は NFD（「が」=「か」+結合濁点）なので、かなの結合濁点（U+3099）・結合半濁点（U+309A）だけ
/// Unicode 正準合成（Foundation）で1スカラーに合成して表示する。それ以外の結合文字は直前の文字に付けたまま表示する。
nonisolated func composeKana(_ s: String) -> String {
  guard s.unicodeScalars.contains(where: { $0.value == 0x3099 || $0.value == 0x309a }) else { return s }
  var out: [Unicode.Scalar] = []
  for scalar in s.unicodeScalars {
    if (scalar.value == 0x3099 || scalar.value == 0x309a), let last = out.last {
      let composed = String(String.UnicodeScalarView([last, scalar])).precomposedStringWithCanonicalMapping
      if composed.unicodeScalars.count == 1, let single = composed.unicodeScalars.first {
        out[out.count - 1] = single
        continue
      }
    }
    out.append(scalar)
  }
  return String(String.UnicodeScalarView(out))
}

nonisolated func cells(_ s: String) -> [String] {
  var out: [String] = []
  for scalar in composeKana(s).unicodeScalars {
    let r = scalar.value
    if runeWidth(r) > 0 {
      out.append(String(scalar))
    } else if isCombining(r) && !out.isEmpty {
      out[out.count - 1].unicodeScalars.append(scalar)
    }
  }
  return out
}

nonisolated func cellWidth(_ cell: String) -> Int { cell.unicodeScalars.first.map { runeWidth($0.value) } ?? 0 }
nonisolated func textWidth(_ s: String) -> Int { cells(s).reduce(0) { $0 + cellWidth($1) } }

nonisolated func truncate(_ s: String, _ width: Int) -> String {
  guard width > 0 else { return "" }
  if textWidth(s) <= width { return s }
  var buffer = "", used = 0
  for cell in cells(s) {
    let w = cellWidth(cell)
    if used + w > width - 1 { break }
    buffer += cell; used += w
  }
  return buffer + "…"
}

nonisolated func truncateLeft(_ s: String, _ width: Int) -> String {
  guard width > 0 else { return "" }
  if textWidth(s) <= width { return s }
  var kept: [String] = [], used = 0
  for cell in cells(s).reversed() {
    let w = cellWidth(cell)
    if used + w > width - 1 { break }
    kept.append(cell); used += w
  }
  return "…" + kept.reversed().joined()
}

nonisolated func padRight(_ s: String, _ width: Int) -> String {
  s + String(repeating: " ", count: min(max(width - textWidth(s), 0), max(width, 0)))
}

nonisolated func padLeft(_ s: String, _ width: Int) -> String {
  String(repeating: " ", count: min(max(width - textWidth(s), 0), max(width, 0))) + s
}

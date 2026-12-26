import AppKit

/// 図の色の役割。実際の色は描くときに [UmlPalette] で決める（配色を変えても並べ直さずに済む）。
public enum UmlRole: Sendable {
  case background
  case text
  case muted
  case title
  case boxFill
  case boxStroke
  case line
  case lifeline
  case fragmentStroke
  case fragmentTab
  case activationFill
  case dividerFill
  case noteFill
  case noteStroke

  /// box … end box の地と枠。
  case groupFill
  case groupStroke

  /// クラス図のパッケージの地と枠。
  case packageFill
  case packageStroke

  /// クラス図の箱の左上の印（C・A・I・E）の地と文字。
  case iconClass
  case iconAbstract
  case iconInterface
  case iconEnum
  case iconText

  /// 選んでいる参加者・リンクで飛んできたクラスの縁取り。
  case highlight
}

/// 役割ごとの色。
public struct UmlPalette: Sendable {
  public init(colors: [UmlRole: NSColor]) {
    self.colors = colors
  }

  public var colors: [UmlRole: NSColor]

  public subscript(role: UmlRole) -> NSColor { colors[role] ?? .gray }

  /// 白地の既定の配色（テストや画像の書き出し用）。
  public static let light = UmlPalette(colors: [
    .background: .white,
    .text: .black,
    .muted: NSColor(white: 0.4, alpha: 1),
    .title: .black,
    .boxFill: NSColor(red: 0.996, green: 0.996, blue: 0.808, alpha: 1),
    .boxStroke: NSColor(red: 0.66, green: 0.0, blue: 0.21, alpha: 1),
    .line: NSColor(red: 0.66, green: 0.0, blue: 0.21, alpha: 1),
    .lifeline: NSColor(red: 0.66, green: 0.0, blue: 0.21, alpha: 1),
    .fragmentStroke: .black,
    .fragmentTab: NSColor(white: 0.93, alpha: 1),
    .activationFill: .white,
    .dividerFill: NSColor(white: 0.93, alpha: 1),
    .noteFill: NSColor(red: 0.984, green: 0.984, blue: 0.467, alpha: 1),
    .noteStroke: NSColor(red: 0.66, green: 0.0, blue: 0.21, alpha: 1),
    .groupFill: NSColor(red: 0.87, green: 0.87, blue: 0.87, alpha: 0.6),
    .groupStroke: NSColor(white: 0.55, alpha: 1),
    .packageFill: NSColor(white: 1, alpha: 0),
    .packageStroke: .black,
    .iconClass: NSColor(red: 0.68, green: 0.82, blue: 0.70, alpha: 1),
    .iconAbstract: NSColor(red: 0.64, green: 0.75, blue: 0.85, alpha: 1),
    .iconInterface: NSColor(red: 0.72, green: 0.58, blue: 0.85, alpha: 1),
    .iconEnum: NSColor(red: 0.92, green: 0.71, blue: 0.47, alpha: 1),
    .iconText: .black,
    .highlight: NSColor(red: 0.0, green: 0.48, blue: 1.0, alpha: 1),
  ])
}

/// 文字の大きさと書体。並べるときと描くときで同じものを使う。
public struct UmlFont: Sendable {
  public init(name: String? = nil, size: Double = 13) {
    self.name = name
    self.size = size
  }

  /// nil ならシステムフォント。
  public var name: String?
  public var size: Double

  func font(bold: Bool = false, italic: Bool = false, scale: Double = 1) -> NSFont {
    let size = CGFloat(self.size * scale)
    var font = name.flatMap { NSFont(name: $0, size: size) } ?? (bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size))
    if bold && name != nil {
      font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
    }
    if italic {
      font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
    }
    return font
  }
}

/// 文字の種類。
public enum UmlTextStyle: Sendable {
  case normal
  case bold
  case small
  case title

  /// 斜体（抽象クラスの名前・ステレオタイプ）。
  case boldItalic
  case smallItalic
}

/// 並べ終えた図。座標は左上が原点で、下に向かって y が増える。
public struct UmlScene {
  init(size: CGSize, shapes: [UmlShape], font: UmlFont, anchors: [UmlAnchor] = []) {
    self.size = size
    self.shapes = shapes
    self.font = font
    self.anchors = anchors
    let metrics = UmlTextMetrics(font)
    var cached: [Int: CGSize] = [:]
    for (index, shape) in shapes.enumerated() {
      if case let .text(text, _, style, _, _) = shape {
        cached[index] = metrics.size(text, style)
      }
    }
    textSizes = cached
  }

  public var size: CGSize
  public var shapes: [UmlShape]
  let font: UmlFont
  private var textSizes: [Int: CGSize]

  /// クリックで選んだり、リンクで飛んだりできる場所。
  public var anchors: [UmlAnchor] = []
}

/// 図の中の、選べる場所（シーケンス図の参加者の箱・クラス図の箱）。
public struct UmlAnchor: Sendable {
  public enum Target: Hashable, Sendable {
    case participant(Int)
    case classNode(Int)
  }

  public let target: Target
  public let rect: CGRect
}

/// 矢じりの形。
public enum UmlArrowHead: Sendable {
  /// 塗った三角。
  case filled

  /// 線だけの V 字。
  case open

  /// 白抜きの三角（汎化・実現）。
  case hollowTriangle

  /// 塗った菱形・白抜きの菱形（コンポジション・集約）。
  case filledDiamond
  case hollowDiamond
}

/// 図を作る部品。
public enum UmlShape {
  case rect(CGRect, fill: UmlRole?, stroke: UmlRole?, radius: CGFloat = 0, dashed: Bool = false, width: CGFloat = 1)
  case ellipse(CGRect, fill: UmlRole?, stroke: UmlRole?)

  /// 点をつないだ線。
  case line([CGPoint], stroke: UmlRole, dashed: Bool = false, width: CGFloat = 1)

  /// 塗りと線を持つ任意の形。
  case path(CGPath, fill: UmlRole?, stroke: UmlRole?)

  /// [tip] を先にして、[from] の側から来る矢じり。
  case arrowHead(tip: CGPoint, from: CGPoint, head: UmlArrowHead, color: UmlRole)

  /// 文字（改行を含んでよい）。[origin] は左上。
  case text(String, origin: CGPoint, style: UmlTextStyle, color: UmlRole, align: NSTextAlignment = .left)
}

/// 文字の大きさを測り、描く。
struct UmlTextMetrics {
  init(_ font: UmlFont) {
    self.font = font
  }

  let font: UmlFont

  func nsFont(_ style: UmlTextStyle) -> NSFont {
    switch style {
    case .normal: font.font()
    case .bold: font.font(bold: true)
    case .small: font.font(scale: 0.85)
    case .title: font.font(bold: true, scale: 1.25)
    case .boldItalic: font.font(bold: true, italic: true)
    case .smallItalic: font.font(italic: true, scale: 0.85)
    }
  }

  func attributed(_ text: String, _ style: UmlTextStyle, color: NSColor = .black, align: NSTextAlignment = .left) -> NSAttributedString {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = align
    return NSAttributedString(string: text, attributes: [.font: nsFont(style), .foregroundColor: color, .paragraphStyle: paragraph])
  }

  /// [text] を描いたときの幅と高さ（空なら 0）。
  func size(_ text: String, _ style: UmlTextStyle) -> CGSize {
    if text.isEmpty {
      return .zero
    }
    let rect = attributed(text, style).boundingRect(with: CGSize(width: 100_000, height: 100_000), options: [.usesLineFragmentOrigin])
    return CGSize(width: ceil(rect.width), height: ceil(rect.height))
  }
}

extension UmlScene {
  /// [context] に描く。[context] は左上を原点に、下に向かって y が増える向きにしておく。
  public func draw(in context: CGContext, palette: UmlPalette) {
    let metrics = UmlTextMetrics(font)
    let previous = NSGraphicsContext.current
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
    defer { NSGraphicsContext.current = previous }
    context.setFillColor(palette[.background].cgColor)
    context.fill(CGRect(origin: .zero, size: size))
    context.setLineJoin(.round)
    context.setLineCap(.butt)
    for (index, shape) in shapes.enumerated() {
      switch shape {
      case let .rect(rect, fill, stroke, radius, dashed, width):
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        fillAndStroke(context, path, fill, stroke, palette, dashed: dashed, width: width)
      case let .ellipse(rect, fill, stroke):
        fillAndStroke(context, CGPath(ellipseIn: rect, transform: nil), fill, stroke, palette)
      case let .line(points, stroke, dashed, width):
        guard let first = points.first else { continue }
        let path = CGMutablePath()
        path.move(to: first)
        for point in points.dropFirst() {
          path.addLine(to: point)
        }
        fillAndStroke(context, path, nil, stroke, palette, dashed: dashed, width: width)
      case let .path(path, fill, stroke):
        fillAndStroke(context, path, fill, stroke, palette)
      case let .arrowHead(tip, from, head, color):
        drawArrowHead(context, tip, from, head, palette[color], fill: palette[.background])
      case let .text(text, origin, style, color, align):
        let attributed = metrics.attributed(text, style, color: palette[color], align: align)
        let size = textSizes[index] ?? metrics.size(text, style)
        attributed.draw(with: CGRect(origin: origin, size: CGSize(width: size.width + 1, height: size.height + 1)), options: [.usesLineFragmentOrigin])
      }
    }
  }

  /// [palette] で描いた画像。
  public func image(palette: UmlPalette) -> NSImage {
    NSImage(size: size, flipped: true) { _ in
      if let context = NSGraphicsContext.current?.cgContext {
        self.draw(in: context, palette: palette)
      }
      return true
    }
  }

  /// [palette] で描いた PNG（[scale] 倍の解像度）。
  public func png(palette: UmlPalette, scale: CGFloat = 2) -> Data? {
    let width = Int(ceil(size.width * scale))
    let height = Int(ceil(size.height * scale))
    guard
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      )
    else {
      return nil
    }
    // 左上を原点にする。
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: scale, y: -scale)
    draw(in: context, palette: palette)
    guard let image = context.makeImage() else {
      return nil
    }
    return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
  }
}

private func fillAndStroke(
  _ context: CGContext, _ path: CGPath, _ fill: UmlRole?, _ stroke: UmlRole?, _ palette: UmlPalette, dashed: Bool = false, width: CGFloat = 1
) {
  if let fill {
    context.addPath(path)
    context.setFillColor(palette[fill].cgColor)
    context.fillPath()
  }
  if let stroke {
    context.addPath(path)
    context.setStrokeColor(palette[stroke].cgColor)
    context.setLineWidth(width)
    context.setLineDash(phase: 0, lengths: dashed ? [5, 4] : [])
    context.strokePath()
    context.setLineDash(phase: 0, lengths: [])
  }
}

private func drawArrowHead(_ context: CGContext, _ tip: CGPoint, _ from: CGPoint, _ head: UmlArrowHead, _ color: NSColor, fill background: NSColor) {
  let dx = tip.x - from.x
  let dy = tip.y - from.y
  let length = max(sqrt(dx * dx + dy * dy), 0.001)
  let (ux, uy) = (dx / length, dy / length)
  let size: CGFloat = 9
  let half: CGFloat = 4
  let base = CGPoint(x: tip.x - ux * size, y: tip.y - uy * size)
  let left = CGPoint(x: base.x - uy * half, y: base.y + ux * half)
  let right = CGPoint(x: base.x + uy * half, y: base.y - ux * half)
  let path = CGMutablePath()
  switch head {
  case .filled:
    path.move(to: tip)
    path.addLine(to: left)
    path.addLine(to: right)
    path.closeSubpath()
    context.addPath(path)
    context.setFillColor(color.cgColor)
    context.fillPath()
  case .open:
    path.move(to: left)
    path.addLine(to: tip)
    path.addLine(to: right)
    context.addPath(path)
    context.setStrokeColor(color.cgColor)
    context.setLineWidth(1)
    context.strokePath()
  case .hollowTriangle, .filledDiamond, .hollowDiamond:
    // 三角は大きめに、菱形は先から2つ分の長さ。白抜きは地の色で塗って、下の線を隠す。
    let length: CGFloat = head == .hollowTriangle ? 13 : 16
    let width: CGFloat = head == .hollowTriangle ? 7 : 5.5
    let back = CGPoint(x: tip.x - ux * length, y: tip.y - uy * length)
    let middle = CGPoint(x: tip.x - ux * length / 2, y: tip.y - uy * length / 2)
    let base = head == .hollowTriangle ? back : middle
    path.move(to: tip)
    path.addLine(to: CGPoint(x: base.x - uy * width, y: base.y + ux * width))
    if head != .hollowTriangle {
      path.addLine(to: back)
    }
    path.addLine(to: CGPoint(x: base.x + uy * width, y: base.y - ux * width))
    path.closeSubpath()
    context.addPath(path)
    context.setFillColor((head == .filledDiamond ? color : background).cgColor)
    context.fillPath()
    context.addPath(path)
    context.setStrokeColor(color.cgColor)
    context.setLineWidth(1)
    context.strokePath()
  }
}

/// 円柱の胴と、上の楕円の手前の縁（database）。
func cylinderPaths(_ rect: CGRect, cap: CGFloat) -> (body: CGPath, rim: CGPath) {
  let body = CGMutablePath()
  body.move(to: CGPoint(x: rect.minX, y: rect.minY + cap / 2))
  body.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - cap / 2))
  body.addCurve(
    to: CGPoint(x: rect.maxX, y: rect.maxY - cap / 2), control1: CGPoint(x: rect.minX, y: rect.maxY + cap * 0.17),
    control2: CGPoint(x: rect.maxX, y: rect.maxY + cap * 0.17)
  )
  body.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + cap / 2))
  body.addCurve(
    to: CGPoint(x: rect.minX, y: rect.minY + cap / 2), control1: CGPoint(x: rect.maxX, y: rect.minY - cap * 0.17),
    control2: CGPoint(x: rect.minX, y: rect.minY - cap * 0.17)
  )
  body.closeSubpath()
  let rim = CGMutablePath()
  rim.move(to: CGPoint(x: rect.minX, y: rect.minY + cap / 2))
  rim.addCurve(
    to: CGPoint(x: rect.maxX, y: rect.minY + cap / 2), control1: CGPoint(x: rect.minX, y: rect.minY + cap * 1.17),
    control2: CGPoint(x: rect.maxX, y: rect.minY + cap * 1.17)
  )
  return (body, rim)
}

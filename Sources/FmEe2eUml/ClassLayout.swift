import AppKit

/// クラス図を並べる。
///
/// パッケージごとに、中の箱と子のパッケージ（1つの大きな箱として扱う）を並べ、外のパッケージはそれを1つの箱として並べる（入れ子の数だけ繰り返す）。
/// 1つのまとまりの中では、関係でつながった箱を上から段に分け（左に書いた箱を上に）、段の中の順は交差が減るように並べ替える。
/// どこともつながらない箱は、その下に格子に並べる。関係の線は、箱の縁から縁へまっすぐ引く。
final class ClassLayout {
  init(_ diagram: ClassDiagram, title: String?, font: UmlFont) {
    self.diagram = diagram
    self.title = title
    self.font = font
    metrics = UmlTextMetrics(font)
    unit = CGFloat(font.size)
  }

  let diagram: ClassDiagram
  let title: String?
  let font: UmlFont
  let metrics: UmlTextMetrics
  let unit: CGFloat

  var margin: CGFloat { unit * 1.5 }
  var padding: CGFloat { unit * 0.6 }

  /// 箱どうしの横と、段どうしの縦の間。縦は、多重度と線の文が入るように広めにする。
  var columnGap: CGFloat { unit * 2.2 }
  var rowGap: CGFloat { unit * 4 }

  /// 箱の左上の印の直径。
  var iconSize: CGFloat { unit * 1.3 }

  /// 並べるもの（箱か、子のパッケージ）。
  enum Item: Hashable {
    case node(Int)
    case package(Int)
  }

  /// 並べたまとまりの大きさと、中のものの左上の位置（まとまりの左上から）。
  struct Block {
    var size: CGSize
    var places: [Item: CGPoint]
  }

  private var blocks: [Int: Block] = [:]
  private var topBlock = Block(size: .zero, places: [:])
  private var nodeSizes: [CGSize] = []
  private(set) var nodeRects: [CGRect] = []
  private(set) var packageRects: [CGRect] = []

  // ---- 箱の大きさ ----

  /// 箱の見出し（印・ステレオタイプ・名前）の高さ。
  private func headerHeight(_ node: ClassNode) -> CGFloat {
    let name = metrics.size(node.name, nameStyle(node)).height
    let stereotype = node.stereotype.map { metrics.size("«\($0)»", .smallItalic).height } ?? 0
    return max(iconSize, name + stereotype) + padding
  }

  private func nameStyle(_ node: ClassNode) -> UmlTextStyle { node.kind == .abstractClass ? .boldItalic : .bold }

  private var hasCompartments: Set<ClassNode.Kind> { [.class, .abstractClass, .interface, .enum, .annotation, .entity] }

  /// 属性・操作の欄の高さ（空なら細い欄）。
  private func compartmentHeight(_ lines: [String]) -> CGFloat {
    lines.isEmpty ? unit * 0.5 : metrics.size(lines.joined(separator: "\n"), .small).height + padding
  }

  private func nodeSize(_ node: ClassNode) -> CGSize {
    let name = metrics.size(node.name, nameStyle(node))
    if !hasCompartments.contains(node.kind) {
      // cloud・database などは、名前だけの形。
      let extra = node.kind == .database ? unit * 1.2 : node.kind == .cloud ? unit : 0
      return CGSize(width: name.width + padding * 2 + extra, height: name.height + padding * 2 + (node.kind == .database ? unit * 0.9 : 0))
    }
    let stereotype = node.stereotype.map { metrics.size("«\($0)»", .smallItalic).width } ?? 0
    let members = metrics.size((node.fields + node.methods).joined(separator: "\n"), .small).width
    let header = iconSize + padding * 1.5 + max(name.width, stereotype) + padding
    let width = max(header, members + padding * 2, unit * 6)
    return CGSize(width: ceil(width), height: ceil(headerHeight(node) + compartmentHeight(node.fields) + compartmentHeight(node.methods)))
  }

  // ---- 並べる ----

  /// パッケージ [package]（nil なら一番外）の中で、[node] を代表するもの。外にあれば nil。
  private func representative(_ node: Int, in package: Int?) -> Item? {
    var item = Item.node(node)
    var current = diagram.nodes[node].package
    while current != package {
      guard let p = current else { return nil }
      item = .package(p)
      current = diagram.packages[p].parent
    }
    return item
  }

  private func size(_ item: Item) -> CGSize {
    switch item {
    case .node(let i): nodeSizes[i]
    case .package(let p): blocks[p]!.size
    }
  }

  /// パッケージの見出しの高さ。
  private func tabHeight(_ package: Int) -> CGFloat {
    metrics.size(diagram.packages[package].name.isEmpty ? " " : diagram.packages[package].name, .bold).height + unit * 0.5
  }

  /// [package] の中を並べる（子のパッケージを先に並べる）。
  private func layoutGroup(_ package: Int?) -> Block {
    let children = diagram.packages.indices.filter { diagram.packages[$0].parent == package }
    for child in children {
      var block = layoutGroup(child)
      // パッケージの枠と見出しの分を足す。中身は余白と見出しの下にずらす。
      let tab = tabHeight(child)
      let titleWidth = metrics.size(diagram.packages[child].name, .bold).width + padding * 2
      block.places = block.places.mapValues { CGPoint(x: $0.x + padding, y: $0.y + tab + padding) }
      block.size = CGSize(width: max(block.size.width + padding * 2, titleWidth + unit), height: block.size.height + tab + padding * 2)
      blocks[child] = block
    }
    let items = diagram.nodes.indices.filter { diagram.nodes[$0].package == package }.map { Item.node($0) } + children.map { Item.package($0) }
    if items.isEmpty {
      return Block(size: CGSize(width: unit * 4, height: unit * 2), places: [:])
    }
    // このまとまりの中の、上下の関係（上, 下, 段の差）と、横に並べる関係。
    var vertical: [(Item, Item, Int)] = []
    var horizontal: [(Item, Item)] = []
    for relation in diagram.relations {
      guard let a = representative(relation.from, in: package), let b = representative(relation.to, in: package), a != b else { continue }
      switch relation.direction {
      case "left", "right":
        horizontal.append((a, b))
      case "up":
        vertical.append((b, a, max(1, relation.length - 1)))
      default:
        if relation.length <= 1 {
          horizontal.append((a, b))
        } else {
          vertical.append((a, b, relation.length - 1))
        }
      }
    }
    let ranks = layer(items, vertical, horizontal)
    let connected = items.filter { ranks[$0] != nil }
    let loose = items.filter { ranks[$0] == nil }
    // 段ごとに並べ、交差が減るように順を入れ替える。
    let maxRank = connected.compactMap { ranks[$0] }.max() ?? -1
    var layers: [[Item]] = (0...max(0, maxRank)).map { r in connected.filter { ranks[$0] == r } }
    let neighbors = neighborMap(vertical, horizontal)
    order(&layers, ranks, neighbors)
    // 幅の広すぎる段は、何行かに折り返す。
    let area = items.reduce(CGFloat(0)) { $0 + size($1).width * size($1).height }
    let widest = items.map { size($0).width }.max() ?? 0
    let limit = max(widest, sqrt(area) * 2.5, unit * 90)
    var rows: [[Item]] = []
    for layer in layers where !layer.isEmpty {
      var row: [Item] = []
      var width: CGFloat = 0
      for item in layer {
        let w = size(item).width
        if !row.isEmpty && width + columnGap + w > limit {
          rows.append(row)
          row = []
          width = 0
        }
        width += (row.isEmpty ? 0 : columnGap) + w
        row.append(item)
      }
      rows.append(row)
    }
    var centers = placeRows(rows, neighbors)
    // 行の高さに合わせて、縦の位置を決める（行の中は縦の真ん中をそろえる）。
    var places: [Item: CGPoint] = [:]
    var y: CGFloat = 0
    var right: CGFloat = 0
    for row in rows {
      let height = row.map { size($0).height }.max() ?? 0
      for item in row {
        let s = size(item)
        places[item] = CGPoint(x: centers[item]! - s.width / 2, y: y + (height - s.height) / 2)
        right = max(right, centers[item]! + s.width / 2)
      }
      y += height + rowGap
    }
    // つながりのないものは、下に格子に並べる。
    if !loose.isEmpty {
      if rows.isEmpty {
        y = 0
      } else {
        y -= rowGap - unit * 1.5
      }
      let gridLimit = max(right, limit)
      var x: CGFloat = 0
      var rowHeight: CGFloat = 0
      for item in loose {
        let s = size(item)
        if x > 0 && x + s.width > gridLimit {
          x = 0
          y += rowHeight + unit * 1.5
          rowHeight = 0
        }
        places[item] = CGPoint(x: x, y: y)
        centers[item] = x + s.width / 2
        x += s.width + columnGap
        rowHeight = max(rowHeight, s.height)
        right = max(right, x - columnGap)
      }
      y += rowHeight
    } else {
      y -= rowGap
    }
    return Block(size: CGSize(width: right, height: max(y, 0)), places: places)
  }

  /// 段の番号。上下の関係でつながっていないものは nil（横の関係だけなら、相手と同じ段）。
  private func layer(_ items: [Item], _ vertical: [(Item, Item, Int)], _ horizontal: [(Item, Item)]) -> [Item: Int] {
    var outgoing: [Item: [(Item, Int)]] = [:]
    for (a, b, length) in vertical {
      outgoing[a, default: []].append((b, length))
    }
    // 輪になっている関係は、深さ優先でたどって戻る向きの関係を逆にする。
    var state: [Item: Int] = [:]
    var edges: [(Item, Item, Int)] = []
    func visit(_ item: Item) {
      state[item] = 1
      for (next, length) in outgoing[item] ?? [] {
        if state[next] == 1 {
          edges.append((next, item, length))
        } else {
          edges.append((item, next, length))
          if state[next] == nil {
            visit(next)
          }
        }
      }
      state[item] = 2
    }
    for item in items where state[item] == nil {
      visit(item)
    }
    // 上から順に、親より下の段に置く（一番長い道の長さ）。
    var incoming: [Item: [(Item, Int)]] = [:]
    var children: [Item: [(Item, Int)]] = [:]
    for (a, b, length) in edges {
      incoming[b, default: []].append((a, length))
      children[a, default: []].append((b, length))
    }
    var rank: [Item: Int] = [:]
    var pending = Dictionary(uniqueKeysWithValues: items.map { ($0, incoming[$0]?.count ?? 0) })
    var queue = items.filter { pending[$0] == 0 && (children[$0] != nil) }
    var orderList: [Item] = []
    while !queue.isEmpty {
      let item = queue.removeFirst()
      orderList.append(item)
      let r = (incoming[item] ?? []).map { rank[$0.0]! + $0.1 }.max() ?? 0
      rank[item] = r
      for (child, _) in children[item] ?? [] {
        pending[child]! -= 1
        if pending[child] == 0 {
          queue.append(child)
        }
      }
    }
    // 親のない箱は、一番近い子のすぐ上まで下げる（長い線を減らす）。
    for item in orderList.reversed() where (incoming[item] ?? []).isEmpty {
      if let lowest = (children[item] ?? []).map({ rank[$0.0]! - $0.1 }).min(), lowest > rank[item]! {
        rank[item] = lowest
      }
    }
    // 横の関係だけのものは、相手と同じ段に置く。
    for _ in 0..<2 {
      for (a, b) in horizontal {
        if rank[a] == nil, let r = rank[b] {
          rank[a] = r
        } else if rank[b] == nil, let r = rank[a] {
          rank[b] = r
        }
      }
    }
    for (a, b) in horizontal where rank[a] == nil && rank[b] == nil {
      rank[a] = 0
      rank[b] = 0
    }
    return rank
  }

  private func neighborMap(_ vertical: [(Item, Item, Int)], _ horizontal: [(Item, Item)]) -> [Item: [Item]] {
    var map: [Item: [Item]] = [:]
    for (a, b, _) in vertical {
      map[a, default: []].append(b)
      map[b, default: []].append(a)
    }
    for (a, b) in horizontal {
      map[a, default: []].append(b)
      map[b, default: []].append(a)
    }
    return map
  }

  /// 段の中の順を、上下の段のつながる相手の位置の平均に近づける（上から・下からを何度か）。
  private func order(_ layers: inout [[Item]], _ ranks: [Item: Int], _ neighbors: [Item: [Item]]) {
    guard layers.count > 1 else { return }
    for pass in 0..<6 {
      var position: [Item: Double] = [:]
      for layer in layers {
        for (i, item) in layer.enumerated() {
          position[item] = Double(i) / Double(max(1, layer.count - 1))
        }
      }
      let downward = pass % 2 == 0
      let indices = downward ? Array(1..<layers.count) : Array((0..<(layers.count - 1)).reversed())
      for r in indices {
        let keyed = layers[r].enumerated().map { (i, item) -> (Item, Double) in
          let others = (neighbors[item] ?? []).filter { other in
            guard let rank = ranks[other] else { return false }
            return downward ? rank < r : rank > r
          }
          let key = others.isEmpty ? position[item]! : others.map { position[$0]! }.reduce(0, +) / Double(others.count)
          return (item, key + Double(i) * 1e-6)
        }
        layers[r] = keyed.sorted { $0.1 < $1.1 }.map(\.0)
        for (i, item) in layers[r].enumerated() {
          position[item] = Double(i) / Double(max(1, layers[r].count - 1))
        }
      }
    }
  }

  /// 行ごとに横の位置（箱の真ん中の x）を決める。つながる相手の上・下に寄せ、重ならないように押し広げる。
  private func placeRows(_ rows: [[Item]], _ neighbors: [Item: [Item]]) -> [Item: CGFloat] {
    var center: [Item: CGFloat] = [:]
    var rowOf: [Item: Int] = [:]
    for (r, row) in rows.enumerated() {
      var x: CGFloat = 0
      for item in row {
        let w = size(item).width
        center[item] = x + w / 2
        x += w + columnGap
        rowOf[item] = r
      }
    }
    // 一番広い行の真ん中にそろえる。
    let widths = rows.map { row in row.map { size($0).width }.reduce(0, +) + columnGap * CGFloat(max(0, row.count - 1)) }
    let widest = widths.max() ?? 0
    for (r, row) in rows.enumerated() {
      for item in row {
        center[item]! += (widest - widths[r]) / 2
      }
    }
    func align(_ r: Int, toward: (Int) -> Bool) {
      let row = rows[r]
      let desired = row.map { item -> CGFloat in
        let others = (neighbors[item] ?? []).filter { rowOf[$0].map(toward) ?? false }
        return others.isEmpty ? center[item]! : others.map { center[$0]! }.reduce(0, +) / CGFloat(others.count)
      }
      // 順を保って、重ならないように右へ押す。そのあと、ずれの平均だけ全体を戻す。
      var placed = desired
      for i in 1..<max(1, row.count) {
        let gap = (size(row[i - 1]).width + size(row[i]).width) / 2 + columnGap
        placed[i] = max(placed[i], placed[i - 1] + gap)
      }
      let shift = zip(desired, placed).map { $0 - $1 }.reduce(0, +) / CGFloat(max(1, row.count))
      for (i, item) in row.enumerated() {
        center[item] = placed[i] + shift
      }
    }
    for pass in 0..<4 {
      if pass % 2 == 0 {
        for r in rows.indices.dropFirst() {
          align(r) { $0 < r }
        }
      } else {
        for r in rows.indices.dropLast().reversed() {
          align(r) { $0 > r }
        }
      }
    }
    // 左端を 0 にする。
    let left = rows.flatMap { $0 }.map { center[$0]! - size($0).width / 2 }.min() ?? 0
    return center.mapValues { $0 - left }
  }

  /// [package] のまとまりの中身を、[origin] を左上にして置く。
  private func place(_ block: Block, at origin: CGPoint) {
    for (item, point) in block.places {
      let p = CGPoint(x: origin.x + point.x, y: origin.y + point.y)
      switch item {
      case .node(let i):
        nodeRects[i] = CGRect(origin: p, size: nodeSizes[i])
      case .package(let child):
        let inner = blocks[child]!
        packageRects[child] = CGRect(origin: p, size: inner.size)
        place(inner, at: p)
      }
    }
  }

  // ---- 描く ----

  func scene() -> UmlScene {
    nodeSizes = diagram.nodes.map(nodeSize)
    nodeRects = Array(repeating: .zero, count: diagram.nodes.count)
    packageRects = Array(repeating: .zero, count: diagram.packages.count)
    topBlock = layoutGroup(nil)
    var top = margin
    var width = topBlock.size.width + margin * 2
    var shapes: [UmlShape] = []
    if let title, !title.isEmpty {
      let size = metrics.size(title, .title)
      width = max(width, size.width + margin * 2)
      shapes.append(.text(title, origin: CGPoint(x: width / 2 - size.width / 2, y: margin), style: .title, color: .title, align: .center))
      top += size.height + unit
    }
    // 図が題より狭ければ、真ん中に置く。
    place(topBlock, at: CGPoint(x: (width - topBlock.size.width) / 2, y: top))
    let height = top + topBlock.size.height + margin
    // パッケージは外から順に（中のものが上に重なるように）。
    let depth = diagram.packages.indices.map { p -> Int in
      var d = 0
      var current = diagram.packages[p].parent
      while let c = current {
        d += 1
        current = diagram.packages[c].parent
      }
      return d
    }
    for p in diagram.packages.indices.sorted(by: { depth[$0] < depth[$1] }) where packageRects[p] != .zero {
      shapes += packageShapes(p, packageRects[p])
    }
    var labels: [UmlShape] = []
    var pairs: [String: Int] = [:]
    var pairIndex: [Int] = []
    for relation in diagram.relations {
      let key = [relation.from, relation.to].sorted().map(String.init).joined(separator: "-")
      pairIndex.append(pairs[key, default: 0])
      pairs[key, default: 0] += 1
    }
    for (k, relation) in diagram.relations.enumerated() {
      let key = [relation.from, relation.to].sorted().map(String.init).joined(separator: "-")
      let (lines, texts) = relationShapes(relation, index: pairIndex[k], count: pairs[key]!)
      shapes += lines
      labels += texts
    }
    // 線の文は箱の下に描く（箱の名前を隠さない）。
    shapes += labels
    var anchors: [UmlAnchor] = []
    for (i, node) in diagram.nodes.enumerated() {
      shapes += nodeShapes(node, nodeRects[i])
      anchors.append(UmlAnchor(target: .classNode(i), rect: nodeRects[i]))
    }
    return UmlScene(size: CGSize(width: ceil(width), height: ceil(height)), shapes: shapes, font: font, anchors: anchors)
  }

  /// パッケージの枠と、左上の見出しのつまみ。
  private func packageShapes(_ p: Int, _ rect: CGRect) -> [UmlShape] {
    let name = diagram.packages[p].name
    let size = metrics.size(name.isEmpty ? " " : name, .bold)
    let tab = CGRect(x: rect.minX, y: rect.minY, width: size.width + padding * 2, height: tabHeight(p))
    return [
      .rect(rect, fill: .packageFill, stroke: .packageStroke, radius: 2),
      .line([CGPoint(x: tab.minX, y: tab.maxY), CGPoint(x: tab.maxX, y: tab.maxY), CGPoint(x: tab.maxX + unit * 0.4, y: tab.minY)], stroke: .packageStroke),
      .text(name, origin: CGPoint(x: tab.minX + padding, y: tab.minY + unit * 0.25), style: .bold, color: .text),
    ]
  }

  /// 箱。クラスなどは見出し・属性・操作の3段、cloud・database などは名前だけの形。
  private func nodeShapes(_ node: ClassNode, _ rect: CGRect) -> [UmlShape] {
    let name = metrics.size(node.name, nameStyle(node))
    switch node.kind {
    case .database:
      let (body, rim) = cylinderPaths(rect, cap: unit * 0.9)
      return [
        .path(body, fill: .boxFill, stroke: .boxStroke), .path(rim, fill: nil, stroke: .boxStroke),
        .text(node.name, origin: CGPoint(x: rect.midX - name.width / 2, y: rect.minY + unit * 0.9 + padding * 0.6), style: .bold, color: .text, align: .center),
      ]
    case .cloud, .component, .node, .rectangle:
      let radius = node.kind == .cloud ? min(rect.height / 2, unit * 1.2) : 2
      return [
        .rect(rect, fill: .boxFill, stroke: .boxStroke, radius: radius),
        .text(node.name, origin: CGPoint(x: rect.midX - name.width / 2, y: rect.midY - name.height / 2), style: .bold, color: .text, align: .center),
      ]
    default:
      break
    }
    var shapes: [UmlShape] = [.rect(rect, fill: .boxFill, stroke: .boxStroke, radius: 2)]
    let header = headerHeight(node)
    // 左上の印。
    let (letter, role): (String, UmlRole) =
      switch node.kind {
      case .abstractClass: ("A", .iconAbstract)
      case .interface: ("I", .iconInterface)
      case .enum: ("E", .iconEnum)
      case .annotation: ("@", .iconInterface)
      default: ("C", .iconClass)
      }
    let icon = CGRect(x: rect.minX + padding * 0.8, y: rect.minY + (header - iconSize) / 2, width: iconSize, height: iconSize)
    shapes.append(.ellipse(icon, fill: role, stroke: .boxStroke))
    let letterSize = metrics.size(letter, .bold)
    shapes.append(.text(letter, origin: CGPoint(x: icon.midX - letterSize.width / 2, y: icon.midY - letterSize.height / 2), style: .bold, color: .iconText))
    // ステレオタイプと名前は、印の右の残りの真ん中。
    let textLeft = icon.maxX + padding * 0.5
    let textCenter = (textLeft + rect.maxX - padding * 0.5) / 2
    let stereotype = node.stereotype.map { "«\($0)»" }
    let stereotypeHeight = stereotype.map { metrics.size($0, .smallItalic).height } ?? 0
    var y = rect.minY + (header - stereotypeHeight - name.height) / 2
    if let stereotype {
      let size = metrics.size(stereotype, .smallItalic)
      shapes.append(.text(stereotype, origin: CGPoint(x: textCenter - size.width / 2, y: y), style: .smallItalic, color: .text, align: .center))
      y += size.height
    }
    shapes.append(.text(node.name, origin: CGPoint(x: textCenter - name.width / 2, y: y), style: nameStyle(node), color: .text, align: .center))
    // 属性と操作の欄。
    var top = rect.minY + header
    for lines in [node.fields, node.methods] {
      shapes.append(.line([CGPoint(x: rect.minX, y: top), CGPoint(x: rect.maxX, y: top)], stroke: .boxStroke))
      if !lines.isEmpty {
        shapes.append(.text(lines.joined(separator: "\n"), origin: CGPoint(x: rect.minX + padding, y: top + padding / 2), style: .small, color: .text))
      }
      top += compartmentHeight(lines)
    }
    return shapes
  }

  /// 関係の線と端の形、それに多重度と文（文は線の上に重ねるので別に返す）。
  private func relationShapes(_ relation: ClassRelation, index: Int, count: Int) -> ([UmlShape], [UmlShape]) {
    let a = nodeRects[relation.from]
    let b = nodeRects[relation.to]
    var shapes: [UmlShape] = []
    var labels: [UmlShape] = []
    if relation.from == relation.to {
      // 自分への関係は、右上に輪を出す。
      let start = CGPoint(x: a.maxX, y: a.minY + a.height * 0.3)
      let end = CGPoint(x: a.maxX - a.width * 0.2, y: a.minY)
      let corner = CGPoint(x: a.maxX + unit * 1.5, y: a.minY - unit * 1.5)
      shapes.append(.line([start, CGPoint(x: corner.x, y: start.y), corner, CGPoint(x: end.x, y: corner.y), end], stroke: .line, dashed: relation.dashed))
      if let head = relation.toHead {
        shapes.append(.arrowHead(tip: end, from: CGPoint(x: end.x, y: corner.y), head: arrowHead(head), color: .line))
      }
      return (shapes, labels)
    }
    // 同じ箱どうしの線が何本もあれば、少しずつずらす。
    let offset = (CGFloat(index) - CGFloat(count - 1) / 2) * unit * 0.9
    let dx = b.midX - a.midX
    let dy = b.midY - a.midY
    let length = max(sqrt(dx * dx + dy * dy), 0.001)
    let normal = CGPoint(x: -dy / length * offset, y: dx / length * offset)
    let ca = CGPoint(x: a.midX + normal.x, y: a.midY + normal.y)
    let cb = CGPoint(x: b.midX + normal.x, y: b.midY + normal.y)
    let start = borderPoint(a, from: ca, toward: cb)
    let end = borderPoint(b, from: cb, toward: ca)
    shapes.append(.line([start, end], stroke: .line, dashed: relation.dashed))
    if let head = relation.fromHead {
      shapes.append(.arrowHead(tip: start, from: end, head: arrowHead(head), color: .line))
    }
    if let head = relation.toHead {
      shapes.append(.arrowHead(tip: end, from: start, head: arrowHead(head), color: .line))
    }
    // 多重度は端の近くの、線の右側。文は線の真ん中。
    let ux = (end.x - start.x) / max(length, 0.001)
    let uy = (end.y - start.y) / max(length, 0.001)
    func endLabel(_ text: String, _ at: CGPoint, _ sign: CGFloat) {
      guard !text.isEmpty else { return }
      let size = metrics.size(text, .small)
      let point = CGPoint(x: at.x + ux * sign * unit * 1.6 - uy * unit * 0.9, y: at.y + uy * sign * unit * 1.6 + ux * unit * 0.9)
      labels.append(.text(text, origin: CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2), style: .small, color: .text))
    }
    endLabel(relation.fromLabel, start, 1)
    endLabel(relation.toLabel, end, -1)
    if !relation.label.isEmpty {
      let size = metrics.size(relation.label, .small)
      let mid = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
      let box = CGRect(x: mid.x - size.width / 2 - 2, y: mid.y - size.height / 2 - 1, width: size.width + 4, height: size.height + 2)
      labels.append(.rect(box, fill: .background, stroke: nil))
      labels.append(.text(relation.label, origin: CGPoint(x: box.minX + 2, y: box.minY + 1), style: .small, color: .muted))
    }
    return (shapes, labels)
  }

  private func arrowHead(_ head: RelationHead) -> UmlArrowHead {
    switch head {
    case .arrow: .open
    case .triangle: .hollowTriangle
    case .filledDiamond: .filledDiamond
    case .hollowDiamond: .hollowDiamond
    }
  }

  /// [rect] の中の [from] から [toward] へ向かう線が、[rect] の縁と交わる点。
  private func borderPoint(_ rect: CGRect, from: CGPoint, toward: CGPoint) -> CGPoint {
    let dx = toward.x - from.x
    let dy = toward.y - from.y
    var t = CGFloat.infinity
    if dx > 0 { t = min(t, (rect.maxX - from.x) / dx) }
    if dx < 0 { t = min(t, (rect.minX - from.x) / dx) }
    if dy > 0 { t = min(t, (rect.maxY - from.y) / dy) }
    if dy < 0 { t = min(t, (rect.minY - from.y) / dy) }
    if !t.isFinite || t < 0 {
      return from
    }
    return CGPoint(x: from.x + dx * t, y: from.y + dy * t)
  }
}

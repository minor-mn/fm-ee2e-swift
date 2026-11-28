import AppKit

/// [document] を並べる。
public func layoutUml(_ document: UmlDocument, font: UmlFont = UmlFont()) -> UmlScene? {
  switch document.kind {
  case .sequence:
    return SequenceLayout(document.sequence ?? SequenceDiagram(), title: document.title, font: font).scene()
  case .classDiagram:
    return ClassLayout(document.classDiagram ?? ClassDiagram(), title: document.title, font: font).scene()
  }
}

/// シーケンス図を並べる。参加者を横一列に置き、出来事を上から順に積む。
private struct SequenceLayout {
  init(_ diagram: SequenceDiagram, title: String?, font: UmlFont) {
    self.diagram = diagram
    self.title = title
    self.font = font
    metrics = UmlTextMetrics(font)
    unit = CGFloat(font.size)
  }

  let diagram: SequenceDiagram
  let title: String?
  let font: UmlFont
  let metrics: UmlTextMetrics

  /// 間隔の基準（文字の大きさ）。
  let unit: CGFloat

  var margin: CGFloat { unit * 1.5 }

  /// 箱の中の文字の周りの余白。
  var boxPadding: CGSize { CGSize(width: unit * 0.8, height: unit * 0.45) }

  /// 自分へのメッセージの、右に出す幅と下がる高さ。
  var selfWidth: CGFloat { unit * 2.4 }
  var selfHeight: CGFloat { unit * 1.1 }

  /// 活性区間の棒の幅と、重なるごとにずらす幅。
  var barWidth: CGFloat { unit * 0.8 }
  var barShift: CGFloat { unit * 0.4 }

  /// actor の人の形の高さ。
  var actorHeight: CGFloat { unit * 2.6 }

  /// 参加者の箱の大きさ（actor は人の形と名前を合わせた大きさ）。
  private func boxSize(_ participant: Participant) -> CGSize {
    let text = metrics.size(participant.label, .normal)
    switch participant.kind {
    case .actor:
      return CGSize(width: max(text.width, unit * 2), height: actorHeight + unit * 0.3 + text.height)
    case .database:
      return CGSize(width: text.width + boxPadding.width * 2, height: text.height + boxPadding.height * 2 + unit * 0.9)
    case .queue:
      return CGSize(width: text.width + boxPadding.width * 2 + unit * 0.8, height: text.height + boxPadding.height * 2)
    case .cloud:
      return CGSize(width: text.width + boxPadding.width * 2 + unit, height: text.height + boxPadding.height * 2)
    default:
      return CGSize(width: text.width + boxPadding.width * 2, height: text.height + boxPadding.height * 2)
    }
  }

  /// 参加者の生命線の x を決める。箱どうしが重ならず、メッセージの文が両端の間に収まるように広げる。
  private func centers(_ sizes: [CGSize]) -> [CGFloat] {
    let count = sizes.count
    guard count > 0 else {
      return []
    }
    var x = [margin + sizes[0].width / 2]
    for i in 1..<count {
      x.append(x[i - 1] + sizes[i - 1].width / 2 + unit * 1.6 + sizes[i].width / 2)
    }
    // (左の参加者, 右の参加者, 要る間隔)。右端の参加者の自分へのメッセージは、右に余白を足す（count 番目）。
    var needs: [(Int, Int, CGFloat)] = []
    for event in diagram.events {
      guard case .message(let message) = event else { continue }
      let label = metrics.size(message.text, .normal).width
      if message.from == message.to {
        needs.append((message.from, message.from + 1, selfWidth + label + unit * 1.2 + (message.from + 1 < count ? 0 : -margin)))
      } else {
        needs.append((min(message.from, message.to), max(message.from, message.to), label + unit * 2.4))
      }
    }
    // 横に置くノートは、隣の参加者との間に収める（両端のノートは、図の外側に広げる）。
    for case .note(let note) in diagram.events {
      let width = noteSize(note).width + noteGap * 2
      switch note.position {
      case .right(let i) where i + 1 < count: needs.append((i, i + 1, width))
      case .left(let i) where i > 0: needs.append((i - 1, i, width))
      default: break
      }
    }
    // 間の狭いものから順に広げる。広げる分は、間の参加者に均等に配る（右の参加者より右は、そのままずらす）。
    var positions = x + [x[count - 1] + sizes[count - 1].width / 2 + margin]
    for _ in 0..<2 {
      for (left, right, need) in needs.sorted(by: { $0.1 - $0.0 < $1.1 - $1.0 }) {
        let lack = need - (positions[right] - positions[left])
        if lack <= 0 {
          continue
        }
        for k in (left + 1)...count {
          positions[k] += k >= right ? lack : lack * CGFloat(k - left) / CGFloat(right - left)
        }
      }
    }
    x = Array(positions[0..<count])
    // 左端の参加者の左に置くノート・box の枠が、余白にかかるなら全体を右にずらす。
    var left = x[0] - sizes[0].width / 2
    for case .note(let note) in diagram.events {
      left = min(left, noteSpan(note, x).0)
    }
    for i in 0..<count where participants(inBox: diagram.participants[i].box).first == i {
      left = min(left, x[i] - sizes[i].width / 2 - boxPadding.width)
    }
    let shift = max(0, margin - left)
    return x.map { $0 + shift }
  }

  /// [box] に入っている参加者の位置（box がなければ空）。
  private func participants(inBox box: Int?) -> [Int] {
    guard let box else { return [] }
    return diagram.participants.indices.filter { diagram.participants[$0].box == box }
  }

  /// ノートと生命線の間。
  private var noteGap: CGFloat { unit * 0.6 }

  /// ノートの文の周りの余白。
  private var notePadding: CGSize { CGSize(width: unit * 0.6, height: unit * 0.4) }

  /// ノートの大きさ（折った角・六角形のとがった分を含む）。
  private func noteSize(_ note: Note) -> CGSize {
    let text = metrics.size(note.text.isEmpty ? " " : note.text, .normal)
    let extra = note.shape == .rectangle ? 0 : unit * 0.6
    return CGSize(width: text.width + notePadding.width * 2 + extra, height: text.height + notePadding.height * 2)
  }

  /// ノートの左端と右端の x。
  private func noteSpan(_ note: Note, _ x: [CGFloat]) -> (CGFloat, CGFloat) {
    let width = noteSize(note).width
    switch note.position {
    case .over(let who):
      let lo = who.map { x[$0] }.min()!
      let hi = who.map { x[$0] }.max()!
      let span = max(width, hi - lo + unit * 1.2)
      return ((lo + hi) / 2 - span / 2, (lo + hi) / 2 + span / 2)
    case .left(let i):
      return (x[i] - noteGap - width, x[i] - noteGap)
    case .right(let i):
      return (x[i] + noteGap, x[i] + noteGap + width)
    }
  }

  /// ノートの形。[rect] に、文を左上から置く。
  private func noteShapes(_ note: Note, _ rect: CGRect) -> [UmlShape] {
    let corner = unit * 0.6
    let path = CGMutablePath()
    switch note.shape {
    case .folded:
      path.move(to: CGPoint(x: rect.minX, y: rect.minY))
      path.addLine(to: CGPoint(x: rect.maxX - corner, y: rect.minY))
      path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + corner))
      path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
      path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
      path.closeSubpath()
    case .hexagon:
      path.move(to: CGPoint(x: rect.minX + corner / 2, y: rect.minY))
      path.addLine(to: CGPoint(x: rect.maxX - corner / 2, y: rect.minY))
      path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
      path.addLine(to: CGPoint(x: rect.maxX - corner / 2, y: rect.maxY))
      path.addLine(to: CGPoint(x: rect.minX + corner / 2, y: rect.maxY))
      path.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
      path.closeSubpath()
    case .rectangle:
      path.addRect(rect)
    }
    var shapes: [UmlShape] = [.path(path, fill: .noteFill, stroke: .noteStroke)]
    if note.shape == .folded {
      let fold = CGMutablePath()
      fold.move(to: CGPoint(x: rect.maxX - corner, y: rect.minY))
      fold.addLine(to: CGPoint(x: rect.maxX - corner, y: rect.minY + corner))
      fold.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + corner))
      shapes.append(.path(fold, fill: nil, stroke: .noteStroke))
    }
    let inset = note.shape == .hexagon ? corner / 2 : 0
    shapes.append(.text(note.text, origin: CGPoint(x: rect.minX + notePadding.width + inset, y: rect.minY + notePadding.height), style: .normal, color: .text))
    return shapes
  }

  func scene() -> UmlScene {
    var shapes: [UmlShape] = []
    let participants = diagram.participants
    let sizes = participants.map(boxSize)
    let x = centers(sizes)
    let headerHeight = sizes.map(\.height).max() ?? 0
    var width = (x.last.map { $0 + (sizes.last!.width / 2) } ?? 0) + margin
    var y = margin
    if let title, !title.isEmpty {
      let size = metrics.size(title, .title)
      width = max(width, size.width + margin * 2)
      y += size.height + unit
    }
    // box があれば、参加者の上に見出しの行を空ける。
    let groupTop = y
    let groupTitleHeight = diagram.boxes.isEmpty ? 0 : (diagram.boxes.map { metrics.size($0.title.isEmpty ? " " : $0.title, .bold).height }.max() ?? 0) + unit * 0.5
    y += groupTitleHeight
    let headerTop = y
    y += headerHeight + unit
    let lifelineTop = headerTop + headerHeight
    // 枠・活性区間・生命線は、あとから見つかる大きさで、先に描いたものの下に差し込む。
    let lifelineIndex = shapes.count

    /// 開いている枠。
    struct Frame {
      let kind: String
      let label: String
      let top: CGFloat
      let index: Int
      var elses: [(CGFloat, String)] = []
      var minX = CGFloat.infinity
      var maxX = -CGFloat.infinity
    }
    // 区切りは、図の幅が決まってから最後に描く（y と文）。
    var dividers: [(CGFloat, String)] = []
    var frames: [Frame] = []
    // 参加者ごとの、開いている活性区間（始まりの y と、差し込む位置）。
    var activations: [[(CGFloat, Int)]] = Array(repeating: [], count: participants.count)
    var lastMessageY: CGFloat?
    var lastMessage: Message?

    /// 参加者 [i] の生命線から、[toward] の向きに出る線の x（活性区間の棒があれば、その端）。
    func edge(_ i: Int, toward: CGFloat) -> CGFloat {
      let level = activations[i].count
      if level == 0 {
        return x[i]
      }
      let center = x[i] + CGFloat(level - 1) * barShift
      return toward >= center ? center + barWidth / 2 : center - barWidth / 2
    }
    func touch(_ minX: CGFloat, _ maxX: CGFloat) {
      for k in frames.indices {
        frames[k].minX = min(frames[k].minX, minX)
        frames[k].maxX = max(frames[k].maxX, maxX)
      }
    }

    for event in diagram.events {
      let previous = lastMessage
      lastMessage = nil
      switch event {
      case .message(let message):
        let label = metrics.size(message.text, .normal)
        y += label.height + unit * 0.25
        let lineY = y
        if message.from == message.to {
          let start = edge(message.from, toward: .infinity)
          let out = x[message.from] + selfWidth
          shapes.append(.text(message.text, origin: CGPoint(x: out + unit * 0.4, y: lineY - label.height * 0.5), style: .normal, color: .text))
          let back = CGPoint(x: start, y: lineY + selfHeight)
          shapes.append(.line([CGPoint(x: start, y: lineY), CGPoint(x: out, y: lineY), CGPoint(x: out, y: back.y), back], stroke: .line, dashed: message.dashed))
          shapes.append(.arrowHead(tip: back, from: CGPoint(x: out, y: back.y), head: message.open ? .open : .filled, color: .line))
          touch(x[message.from], out + unit * 0.4 + label.width)
          y += selfHeight + unit * 0.9
          width = max(width, out + unit * 0.4 + label.width + margin)
        } else {
          let right = message.to > message.from
          let start = CGPoint(x: edge(message.from, toward: x[message.to]), y: lineY)
          let end = CGPoint(x: edge(message.to, toward: x[message.from]), y: lineY)
          // 文は線の上に、出る側に寄せて置く。
          let textX = right ? start.x + unit * 0.6 : start.x - unit * 0.6 - label.width
          shapes.append(.text(message.text, origin: CGPoint(x: textX, y: lineY - label.height - unit * 0.15), style: .normal, color: .text))
          shapes.append(.line([start, end], stroke: .line, dashed: message.dashed))
          shapes.append(.arrowHead(tip: end, from: start, head: message.open ? .open : .filled, color: .line))
          touch(min(start.x, end.x), max(start.x, end.x))
          y += unit * 0.9
        }
        lastMessageY = lineY
        lastMessage = message
      case .divider(let text):
        y += unit * 0.6
        let size = metrics.size(text, .bold)
        width = max(width, size.width + unit * 1.2 + margin * 2)
        dividers.append((y, text))
        y += size.height + unit * 0.5 + unit * 0.6
      case let .fragmentStart(kind, label):
        y += unit * 0.4
        frames.append(Frame(kind: kind, label: label, top: y, index: shapes.count))
        y += metrics.size(kind, .bold).height + unit * 0.6
      case .fragmentElse(let label):
        guard !frames.isEmpty else { continue }
        y += unit * 0.2
        frames[frames.count - 1].elses.append((y, label))
        y += metrics.size(label.isEmpty ? " " : label, .small).height + unit * 0.6
      case .fragmentEnd:
        guard let frame = frames.popLast() else { continue }
        y += unit * 0.3
        let inset = unit * 0.9
        let tab = metrics.size(frame.kind, .bold)
        let guardText = frame.label.isEmpty ? "" : "[\(frame.label)]"
        let guardSize = metrics.size(guardText, .small)
        var minX = frame.minX.isFinite ? frame.minX : (x.first ?? margin)
        var maxX = frame.maxX.isFinite ? frame.maxX : (x.last ?? margin)
        minX -= inset
        maxX = max(maxX + inset, minX + tab.width + unit * 1.6 + guardSize.width + unit)
        let rect = CGRect(x: minX, y: frame.top, width: maxX - minX, height: y - frame.top)
        // 左上の見出し（角を1つ落とした五角形）。
        let tabWidth = tab.width + unit * 1.2
        let tabHeight = tab.height + unit * 0.3
        let pentagon = CGMutablePath()
        pentagon.move(to: CGPoint(x: minX, y: frame.top))
        pentagon.addLine(to: CGPoint(x: minX + tabWidth, y: frame.top))
        pentagon.addLine(to: CGPoint(x: minX + tabWidth, y: frame.top + tabHeight - unit * 0.5))
        pentagon.addLine(to: CGPoint(x: minX + tabWidth - unit * 0.5, y: frame.top + tabHeight))
        pentagon.addLine(to: CGPoint(x: minX, y: frame.top + tabHeight))
        pentagon.closeSubpath()
        var added: [UmlShape] = [
          .rect(rect, fill: nil, stroke: .fragmentStroke, width: 1.2),
          .path(pentagon, fill: .fragmentTab, stroke: .fragmentStroke),
          .text(frame.kind, origin: CGPoint(x: minX + unit * 0.5, y: frame.top + unit * 0.15), style: .bold, color: .text),
        ]
        if !guardText.isEmpty {
          added.append(.text(guardText, origin: CGPoint(x: minX + tabWidth + unit * 0.6, y: frame.top + unit * 0.2), style: .small, color: .text))
        }
        for (elseY, label) in frame.elses {
          added.append(.line([CGPoint(x: minX, y: elseY), CGPoint(x: maxX, y: elseY)], stroke: .fragmentStroke, dashed: true))
          if !label.isEmpty {
            added.append(.text("[\(label)]", origin: CGPoint(x: minX + unit * 0.6, y: elseY + unit * 0.2), style: .small, color: .text))
          }
        }
        shapes.insert(contentsOf: added, at: frame.index)
        // 外の枠は、この枠を囲むように広げる。
        touch(minX, maxX)
        width = max(width, maxX + margin)
        y += unit * 0.6
      case .activate(let i):
        // 直前のメッセージで呼ばれた参加者なら、そのメッセージの線から始める。
        let start = previous.map { $0.to == i || $0.from == i } == true ? (lastMessageY ?? y) : y - unit * 0.5
        activations[i].append((start, shapes.count))
        lastMessage = previous
      case .deactivate(let i):
        guard let (start, index) = activations[i].popLast() else { continue }
        let level = activations[i].count
        let center = x[i] + CGFloat(level) * barShift
        let end = max(start + unit, (previous != nil ? (lastMessageY ?? y) : y - unit * 0.3))
        shapes.insert(.rect(CGRect(x: center - barWidth / 2, y: start, width: barWidth, height: end - start), fill: .activationFill, stroke: .lifeline), at: index)
      case .delay(let text):
        y += unit * 0.4
        if !text.isEmpty {
          let size = metrics.size(text, .small)
          shapes.append(.text(text, origin: CGPoint(x: width / 2 - size.width / 2, y: y), style: .small, color: .muted))
          y += size.height
        }
        y += unit * 1.2
      case .spacer:
        y += unit * 1.5
      case .note(let note):
        y += unit * 0.3
        let (left, right) = noteSpan(note, x)
        let size = noteSize(note)
        shapes += noteShapes(note, CGRect(x: left, y: y, width: right - left, height: size.height))
        touch(left, right)
        width = max(width, right + margin)
        y += size.height + unit * 0.6
      }
    }
    // 閉じていない枠・活性区間は、最後で閉じる。
    for i in activations.indices {
      while let (start, index) = activations[i].popLast() {
        let center = x[i] + CGFloat(activations[i].count) * barShift
        shapes.insert(.rect(CGRect(x: center - barWidth / 2, y: start, width: barWidth, height: max(unit, y - start)), fill: .activationFill, stroke: .lifeline), at: index)
      }
    }
    y += unit * 0.4
    let footerTop = y
    // 生命線と、上下の箱。
    var heads: [UmlShape] = []
    for i in participants.indices {
      heads.append(.line([CGPoint(x: x[i], y: lifelineTop), CGPoint(x: x[i], y: footerTop)], stroke: .lifeline, dashed: true))
    }
    // 上下の箱は、クリックで選べる場所にもする。
    var anchors: [UmlAnchor] = []
    for (i, participant) in participants.enumerated() {
      for top in [headerTop + headerHeight - sizes[i].height, footerTop] {
        heads += participantShapes(participant, center: x[i], top: top, size: sizes[i])
        anchors.append(UmlAnchor(target: .participant(i), rect: CGRect(x: x[i] - sizes[i].width / 2, y: top, width: sizes[i].width, height: sizes[i].height)))
      }
    }
    shapes.insert(contentsOf: heads, at: lifelineIndex)
    // box は、入っている参加者の上の見出しから下の箱までを、いちばん後ろに塗る。
    var groups: [UmlShape] = []
    for (b, box) in diagram.boxes.enumerated() {
      let members = self.participants(inBox: b)
      guard !members.isEmpty else { continue }
      let title = metrics.size(box.title, .bold)
      let left = members.map { x[$0] - sizes[$0].width / 2 }.min()! - boxPadding.width
      let right = max(members.map { x[$0] + sizes[$0].width / 2 }.max()! + boxPadding.width, left + title.width + boxPadding.width * 2)
      let rect = CGRect(x: left, y: groupTop, width: right - left, height: footerTop + headerHeight + unit * 0.4 - groupTop)
      groups.append(.rect(rect, fill: .groupFill, stroke: .groupStroke, radius: 2))
      if !box.title.isEmpty {
        groups.append(.text(box.title, origin: CGPoint(x: rect.midX - title.width / 2, y: groupTop + unit * 0.25), style: .bold, color: .text, align: .center))
      }
      width = max(width, right + margin)
    }
    shapes.insert(contentsOf: groups, at: 0)
    // 区切りは、図の幅いっぱいの二重線と、真ん中の箱。
    for (top, text) in dividers {
      let size = metrics.size(text, .bold)
      let left = margin / 2
      let right = width - margin / 2
      let boxHeight = size.height + unit * 0.5
      let mid = top + boxHeight / 2
      shapes.append(.line([CGPoint(x: left, y: mid - 1.5), CGPoint(x: right, y: mid - 1.5)], stroke: .fragmentStroke))
      shapes.append(.line([CGPoint(x: left, y: mid + 1.5), CGPoint(x: right, y: mid + 1.5)], stroke: .fragmentStroke))
      let box = CGRect(x: (left + right) / 2 - size.width / 2 - unit * 0.6, y: top, width: size.width + unit * 1.2, height: boxHeight)
      shapes.append(.rect(box, fill: .dividerFill, stroke: .fragmentStroke, radius: 2))
      shapes.append(.text(text, origin: CGPoint(x: box.minX + unit * 0.6, y: top + unit * 0.25), style: .bold, color: .text))
    }
    var height = footerTop + headerHeight + margin
    if let title, !title.isEmpty {
      let size = metrics.size(title, .title)
      shapes.insert(.text(title, origin: CGPoint(x: width / 2 - size.width / 2, y: margin), style: .title, color: .title, align: .center), at: 0)
    }
    if participants.isEmpty {
      height = max(height, margin * 2)
    }
    return UmlScene(size: CGSize(width: ceil(width), height: ceil(height)), shapes: shapes, font: font, anchors: anchors)
  }

  /// 参加者の箱（種類ごとの形）。[top] は箱の上端。
  private func participantShapes(_ participant: Participant, center: CGFloat, top: CGFloat, size: CGSize) -> [UmlShape] {
    let label = metrics.size(participant.label, .normal)
    let rect = CGRect(x: center - size.width / 2, y: top, width: size.width, height: size.height)
    func centeredText(_ y: CGFloat) -> UmlShape {
      .text(participant.label, origin: CGPoint(x: center - label.width / 2, y: y), style: .normal, color: .text, align: .center)
    }
    switch participant.kind {
    case .actor:
      // 頭・胴・腕・脚。
      let h = actorHeight
      let head = h * 0.28
      let path = CGMutablePath()
      let neck = top + head
      path.move(to: CGPoint(x: center, y: neck))
      path.addLine(to: CGPoint(x: center, y: top + h * 0.62))
      path.move(to: CGPoint(x: center - h * 0.3, y: top + h * 0.4))
      path.addLine(to: CGPoint(x: center + h * 0.3, y: top + h * 0.4))
      path.move(to: CGPoint(x: center - h * 0.26, y: top + h))
      path.addLine(to: CGPoint(x: center, y: top + h * 0.62))
      path.addLine(to: CGPoint(x: center + h * 0.26, y: top + h))
      return [
        .ellipse(CGRect(x: center - head / 2, y: top, width: head, height: head), fill: .boxFill, stroke: .boxStroke),
        .path(path, fill: nil, stroke: .boxStroke),
        centeredText(top + h + unit * 0.3),
      ]
    case .database:
      // 円柱。上の楕円の分だけ文字を下げる。
      let cap = unit * 0.9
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
      return [.path(body, fill: .boxFill, stroke: .boxStroke), .path(rim, fill: nil, stroke: .boxStroke), centeredText(rect.minY + cap + boxPadding.height * 0.6)]
    case .queue:
      // 横向きの円柱。右の楕円の分だけ文字を左に寄せる。
      let cap = unit * 0.8
      let body = CGMutablePath()
      body.move(to: CGPoint(x: rect.minX + cap / 2, y: rect.minY))
      body.addLine(to: CGPoint(x: rect.maxX - cap / 2, y: rect.minY))
      body.addCurve(
        to: CGPoint(x: rect.maxX - cap / 2, y: rect.maxY), control1: CGPoint(x: rect.maxX + cap * 0.17, y: rect.minY),
        control2: CGPoint(x: rect.maxX + cap * 0.17, y: rect.maxY)
      )
      body.addLine(to: CGPoint(x: rect.minX + cap / 2, y: rect.maxY))
      body.addCurve(
        to: CGPoint(x: rect.minX + cap / 2, y: rect.minY), control1: CGPoint(x: rect.minX - cap * 0.17, y: rect.maxY),
        control2: CGPoint(x: rect.minX - cap * 0.17, y: rect.minY)
      )
      body.closeSubpath()
      let rim = CGMutablePath()
      rim.move(to: CGPoint(x: rect.maxX - cap / 2, y: rect.minY))
      rim.addCurve(
        to: CGPoint(x: rect.maxX - cap / 2, y: rect.maxY), control1: CGPoint(x: rect.maxX - cap * 1.17, y: rect.minY),
        control2: CGPoint(x: rect.maxX - cap * 1.17, y: rect.maxY)
      )
      return [
        .path(body, fill: .boxFill, stroke: .boxStroke), .path(rim, fill: nil, stroke: .boxStroke),
        .text(participant.label, origin: CGPoint(x: rect.minX + boxPadding.width, y: rect.minY + boxPadding.height), style: .normal, color: .text, align: .center),
      ]
    case .cloud:
      // 角を大きく丸めた箱。
      return [.rect(rect, fill: .boxFill, stroke: .boxStroke, radius: min(rect.height / 2, unit)), centeredText(rect.minY + (rect.height - label.height) / 2)]
    default:
      return [.rect(rect, fill: .boxFill, stroke: .boxStroke, radius: 3), centeredText(rect.minY + (rect.height - label.height) / 2)]
    }
  }
}

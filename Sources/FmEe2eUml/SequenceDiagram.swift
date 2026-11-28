import Foundation

/// シーケンス図。
public struct SequenceDiagram {
  public var participants: [Participant] = []
  public var events: [SequenceEvent] = []

  /// box … end box で囲んだ参加者のまとまり（[Participant.box] の位置）。
  public var boxes: [ParticipantBox] = []
}

/// 参加者（左から並べる順）。
public struct Participant: Equatable, Sendable {
  public init(id: String, label: String, kind: ParticipantKind, box: Int? = nil, link: String? = nil) {
    self.id = id
    self.label = label
    self.kind = kind
    self.box = box
    self.link = link
  }

  /// メッセージで使う名前（as の後ろ。なければ表示名と同じ）。
  public let id: String

  /// 箱に出す名前（改行を含むことがある）。
  public let label: String

  public let kind: ParticipantKind

  /// 入っている box（[SequenceDiagram.boxes] の位置）。入っていなければ nil。
  public let box: Int?

  /// [[パス]] で付けたリンク（リポジトリの一番上からのパス）。なければ nil。
  public var link: String?
}

/// box … end box のまとまり。
public struct ParticipantBox: Equatable, Sendable {
  /// 見出し。なければ空。
  public let title: String
}

/// ノート（note・hnote・rnote）。
public struct Note: Equatable, Sendable {
  public enum Position: Equatable, Sendable {
    /// 参加者の上（2人以上なら、その間をまたぐ）。
    case over([Int])
    case left(Int)
    case right(Int)
  }

  public enum Shape: Equatable, Sendable {
    /// 右上の角を折った紙（note）。
    case folded

    /// 六角形（hnote）。
    case hexagon

    /// 四角（rnote）。
    case rectangle
  }

  public let position: Position
  public let text: String
  public let shape: Shape
}

public enum ParticipantKind: String, Sendable, CaseIterable {
  case participant
  case actor
  case boundary
  case control
  case entity
  case database
  case collections
  case queue
  case cloud
}

/// メッセージ。[from]・[to] は [SequenceDiagram.participants] の位置。
public struct Message: Equatable, Sendable {
  public let from: Int
  public let to: Int
  public let text: String

  /// 破線（-->。戻りなど）。
  public let dashed: Bool

  /// 矢じりが線だけ（->>。非同期）。
  public let open: Bool
}

/// 上から順に描くもの。
public enum SequenceEvent: Equatable, Sendable {
  case message(Message)

  /// == 区切り ==
  case divider(String)

  /// alt・opt・loop などの枠の始まり。[kind] は alt などの語、[label] は条件。
  case fragmentStart(kind: String, label: String)

  /// alt の else。
  case fragmentElse(String)

  case fragmentEnd

  case activate(Int)
  case deactivate(Int)

  /// ...（時間の経過）。文があれば真ん中に出す。
  case delay(String)

  /// |||（間を空ける）。
  case spacer

  case note(Note)
}

/// ノートの始まり。note over A, B : 文 ／ note left of A ／ note right ／ note across など。: がなければ end note までが文。
private let notePattern = try! NSRegularExpression(
  pattern: #"^(note|hnote|rnote)\s+(over|left\s+of|right\s+of|left|right|across)\b\s*([^:]*?)\s*(?::(.*))?$"#
)

/// ノートのかたまりの終わり（end note・endnote・end hnote・endrnote など）。
private let noteEndPattern = try! NSRegularExpression(pattern: #"^end\s*[hr]?note$"#)

private let fragmentKeywords = ["alt", "opt", "loop", "par", "break", "critical", "group"]

/// 参加者の宣言。kind "表示名" as 名前 ／ kind 名前 as "表示名" ／ kind 名前。後ろの <<…>>・#色 は読み飛ばす。
private let participantPattern = try! NSRegularExpression(
  pattern: #"^(\w+)\s+("[^"]*"|[^\s"]+)(?:\s+as\s+("[^"]*"|[^\s"]+))?(?:\s+<<[^>]*>>)?(?:\s+#\S+)?\s*$"#
)

/// メッセージ。A -> B : 文 など。矢印は ->・-->・->>・-->>・<-・<--・<<-・<<--。B の後ろの ++・-- は活性化。
private let messagePattern = try! NSRegularExpression(
  pattern: #"^("[^"]+"|[^\s"<>-]+)\s*(<<?-{1,2}|-{1,2}>>?)\s*("[^"]+"|[^\s":+-]+)\s*(\+\+|--)?\s*(?::(.*))?$"#
)

/// [lines] をシーケンス図として読む。読めない行は飛ばして返す。
func parseSequence(_ lines: [UmlLine]) -> (SequenceDiagram, [UnsupportedLine]) {
  var diagram = SequenceDiagram()
  var unsupported: [UnsupportedLine] = []
  // 名前から参加者の位置。宣言せずにメッセージで使った名前は、その場で参加者にする。
  var index: [String: Int] = [:]
  // box … end box の中なら、その box の位置。中で初めて出た参加者を入れる。
  var currentBox: Int?
  func participant(_ id: String, _ label: String? = nil, _ kind: ParticipantKind = .participant) -> Int {
    if let found = index[id] {
      return found
    }
    diagram.participants.append(Participant(id: id, label: label ?? id, kind: kind, box: currentBox))
    index[id] = diagram.participants.count - 1
    return diagram.participants.count - 1
  }
  // 直前のメッセージ（note left・note right の相手）。
  var lastMessage: Message?
  // end note までのノートの、位置・形と、それまでに読んだ行。
  var openNote: (Note.Position, Note.Shape, [String])?
  // ref などの、end までの複数行のかたまりを読み飛ばしている。
  var skippingUntil: String?
  for line in lines {
    let text = line.text
    if let (position, shape, body) = openNote {
      if matches(noteEndPattern, text) {
        diagram.events.append(.note(Note(position: position, text: body.joined(separator: "\n"), shape: shape)))
        openNote = nil
      } else {
        openNote = (position, shape, body + [unescape(text)])
      }
      continue
    }
    if let end = skippingUntil {
      if text == end || text.hasPrefix(end + " ") {
        skippingUntil = nil
      }
      continue
    }
    if let (keyword, place, targets, body) = matchNote(text) {
      let ids = targets.split(separator: ",").map { unquote($0.trimmingCharacters(in: .whitespaces)) }.filter { !$0.isEmpty }
      let who = ids.map { participant($0) }
      let near = lastMessage.map { [$0.from, $0.to] } ?? []
      let position: Note.Position? =
        switch place {
        case "over": who.isEmpty ? nil : .over(who)
        case "across": diagram.participants.isEmpty ? nil : .over([0, diagram.participants.count - 1])
        case "left": (who.first ?? near.min()).map { .left($0) }
        case "right": (who.first ?? near.max()).map { .right($0) }
        default: nil
        }
      guard let position else {
        unsupported.append(UnsupportedLine(number: line.number, text: text))
        continue
      }
      let shape: Note.Shape = keyword == "hnote" ? .hexagon : keyword == "rnote" ? .rectangle : .folded
      if let body {
        diagram.events.append(.note(Note(position: position, text: unescape(body), shape: shape)))
      } else {
        openNote = (position, shape, [])
      }
      continue
    }
    if let rest = keywordRest(text, "box") {
      // box "見出し" #色 ／ box 見出し ／ box。色は使わない。
      let title = rest.replacingOccurrences(of: #"\s*#\S+$"#, with: "", options: .regularExpression)
      diagram.boxes.append(ParticipantBox(title: unescape(unquote(title))))
      currentBox = diagram.boxes.count - 1
      continue
    }
    if text == "end box" {
      currentBox = nil
      continue
    }
    if let (from, arrow, to, activation, label) = matchMessage(text) {
      let left = participant(from)
      let right = participant(to)
      let reversed = arrow.hasPrefix("<")
      let message = Message(
        from: reversed ? right : left, to: reversed ? left : right, text: unescape(label),
        dashed: arrow.contains("--"), open: arrow.contains(">>") || arrow.contains("<<")
      )
      diagram.events.append(.message(message))
      lastMessage = message
      if activation == "++" {
        diagram.events.append(.activate(message.to))
      } else if activation == "--" {
        diagram.events.append(.deactivate(message.from))
      }
      continue
    }
    let (declaration, link) = extractLink(text)
    if let (kind, name, alias) = matchParticipant(declaration) {
      // "表示名" as 名前 と、名前 as "表示名" の両方を読む。
      let (id, label): (String, String) =
        if let alias {
          name.hasPrefix("\"") ? (unquote(alias), unquote(name)) : (unquote(name), unquote(alias))
        } else {
          (unquote(name), unquote(name))
        }
      let i = participant(id, unescape(label), kind)
      if let link {
        diagram.participants[i].link = link
      }
      continue
    }
    if text.hasPrefix("==") && text.hasSuffix("==") && text.count >= 4 {
      diagram.events.append(.divider(unescape(text.trimmingCharacters(in: CharacterSet(charactersIn: "= ")))))
      continue
    }
    if text.hasPrefix("...") {
      diagram.events.append(.delay(unescape(text.trimmingCharacters(in: CharacterSet(charactersIn: ". ")))))
      continue
    }
    if text == "|||" {
      diagram.events.append(.spacer)
      continue
    }
    if let keyword = fragmentKeywords.first(where: { keywordRest(text, $0) != nil }) {
      diagram.events.append(.fragmentStart(kind: keyword, label: unescape(keywordRest(text, keyword)!)))
      continue
    }
    if let rest = keywordRest(text, "else") {
      diagram.events.append(.fragmentElse(unescape(rest)))
      continue
    }
    if text == "end" {
      diagram.events.append(.fragmentEnd)
      continue
    }
    if let rest = keywordRest(text, "activate"), let id = index[unquote(rest)] {
      diagram.events.append(.activate(id))
      continue
    }
    if let rest = keywordRest(text, "deactivate") ?? keywordRest(text, "destroy"), let id = index[unquote(rest)] {
      diagram.events.append(.deactivate(id))
      continue
    }
    // 対応していない複数行のかたまりは、終わりまで読み飛ばす。
    if keywordRest(text, "ref") != nil && !text.contains(":") {
      skippingUntil = "end ref"
    }
    unsupported.append(UnsupportedLine(number: line.number, text: text))
  }
  // 閉じていないノートも出す。
  if let (position, shape, body) = openNote {
    diagram.events.append(.note(Note(position: position, text: body.joined(separator: "\n"), shape: shape)))
  }
  return (diagram, unsupported)
}

private func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool {
  pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
}

/// ノートの1行目。(note・hnote・rnote, over などの位置, 相手の名前（, 区切り。#色は除く）, : の後ろの文（なければ nil）)。
private func matchNote(_ text: String) -> (String, String, String, String?)? {
  guard let g = groups(notePattern, text) else {
    return nil
  }
  let place = g[1]!.replacingOccurrences(of: #"\s+of$"#, with: "", options: .regularExpression)
  let targets = (g[2] ?? "").replacingOccurrences(of: #"\s*#\S+"#, with: "", options: .regularExpression)
  return (g[0]!, place, targets, g[3].map { $0.trimmingCharacters(in: .whitespaces) })
}

func groups(_ pattern: NSRegularExpression, _ text: String) -> [String?]? {
  let range = NSRange(text.startIndex..., in: text)
  guard let match = pattern.firstMatch(in: text, range: range) else {
    return nil
  }
  return (1..<match.numberOfRanges).map { i in Range(match.range(at: i), in: text).map { String(text[$0]) } }
}

private func matchMessage(_ text: String) -> (String, String, String, String?, String)? {
  guard let g = groups(messagePattern, text) else {
    return nil
  }
  return (unquote(g[0]!), g[1]!, unquote(g[2]!), g[3], (g[4] ?? "").trimmingCharacters(in: .whitespaces))
}

private func matchParticipant(_ text: String) -> (ParticipantKind, String, String?)? {
  guard let g = groups(participantPattern, text), let kind = ParticipantKind(rawValue: g[0]!) else {
    return nil
  }
  return (kind, g[1]!, g[2])
}

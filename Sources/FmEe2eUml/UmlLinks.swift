import Foundation

/// クラス名らしい語（Feed::Controller・UserProfile・Post::<Partner>::* の Post など）。
private let classNamePattern = try! NSRegularExpression(pattern: #"[A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z_][A-Za-z0-9_]*)*"#)

/// シーケンス図の参加者が表すクラスの名前の候補（表示名と、メッセージで使う名前から取り出す）。
///
/// 表示名を折り返して書いた名前（"Users::OmniauthCallbacks\nController"）は、改行の前後が英数字ならつなげて1つの名前にする。
/// "User / UserProfile" のように並べた名前は、それぞれを候補にする。
public func participantClassNames(_ participant: Participant) -> [String] {
  var label = participant.label
  label = label.replacingOccurrences(of: #"(?<=[A-Za-z0-9_:])\n(?=[A-Za-z0-9_])"#, with: "", options: .regularExpression)
  var names: [String] = []
  for text in [label, participant.id] {
    let range = NSRange(text.startIndex..., in: text)
    for match in classNamePattern.matches(in: text, range: range) {
      let name = String(text[Range(match.range, in: text)!])
      if !names.contains(name) {
        names.append(name)
      }
    }
  }
  return names
}

/// クラス図の箱を指す名前（表示名と、関係で使う名前）。
public func classNodeNames(_ node: ClassNode) -> [String] {
  node.name == node.id ? [node.name] : [node.name, node.id]
}

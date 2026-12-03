import Testing

@testable import FmEe2eCore

/// F の画像の小窓で、幅か高さを変えるともう片方が縦横比に合わせて変わること。
@MainActor
struct FormatDialogTests {
  /// 幅 [width]・高さ [height] の画像の小窓に [keys] を送り、Enter で決めた結果を返す。
  private func result(_ width: Int, _ height: Int, _ keys: [Key]) -> (Int, Int, Int)? {
    var picked: (Int, Int, Int)?
    let dialog = FormatDialog("Format", ["png", "webp"], width: width, height: height) { picked = $0 }
    for key in keys + [.named("enter")] {
      dialog.handleKey(key)
    }
    return picked
  }

  private func typed(_ text: String) -> [Key] { text.map { .char(String($0)) } }

  @Test func widthChangesHeight() {
    // 開いたときは幅が全部選ばれているので、打つと置き換わる。
    #expect(result(400, 200, typed("200")).map { [$0.0, $0.1, $0.2] } == [0, 200, 100])
  }

  @Test func heightChangesWidth() {
    #expect(result(400, 200, [.named("tab")] + typed("50") + [.named("down")]).map { [$0.0, $0.1, $0.2] } == [1, 100, 50])
  }

  @Test func nonDigitsAreIgnored() {
    #expect(result(400, 400, typed("3a0x0")).map { [$0.1, $0.2] } == [300, 300])
  }

  @Test func emptySizeDoesNotDecide() {
    #expect(result(400, 400, [.named("backspace")]) == nil)
  }

  @Test func untouchedKeepsSize() {
    #expect(result(640, 480, []).map { [$0.1, $0.2] } == [640, 480])
  }
}

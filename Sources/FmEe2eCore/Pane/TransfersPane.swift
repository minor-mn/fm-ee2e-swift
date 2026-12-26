import Foundation

final class TransfersBrowser {
  init(_ transfers: Transfers) { self.transfers = transfers }
  let transfers: Transfers

  var headerText: String {
    let items = transfers.jobs.flatMap(\.items)
    func count(_ test: (TransferState) -> Bool) -> Int { items.filter { test($0.state) }.count }
    return tr("transfers.summary", [
      "running": count { if case .running = $0 { true } else { false } },
      "waiting": count { if case .waiting = $0 { true } else { false } },
      "done": count { if case .done = $0 { true } else { false } },
      "failed": count { if case .failed = $0 { true } else { false } },
      "cancelled": count { if case .cancelled = $0 { true } else { false } },
    ])
  }

  func rows() -> [Entry] {
    transfers.jobs.flatMap { job in
      [Entry(name: job.title, isDir: false, data: job)] + job.items.map { Entry(name: $0.name, isDir: $0.isDir, size: $0.size, data: $0) }
    }
  }
}

protocol TransfersPane: Pane {
  var browser: TransfersBrowser { get }
  var needsRefresh: Bool { get set }
  func refresh()
}

extension TransfersPane {
  var transfers: Transfers { browser.transfers }

  func performRefresh() {
    needsRefresh = false
    let key = current.map(keyOf)
    entries = browser.rows()
    cursor = key.flatMap { k in entries.firstIndex { keyOf($0) == k } } ?? min(max(cursor, 0), max(entries.count - 1, 0))
  }

  func drawTransfersRow(_ screen: Screen, _ entry: Entry, _ x: Int, _ y: Int, _ width: Int, _ style: Style, marked: Bool) {
    screen.text(x, y, marked ? "*" : " ", style.copyWith(fg: Palette.marked, bold: true))
    if let job = entry.data as? TransferJob {
      let count = " \(job.doneCount)/\(job.items.count)"
      let failed = job.failedCount > 0 ? " " + tr("transfers.failed_count", ["count": job.failedCount]) : ""
      let titleWidth = max(0, width - 2 - textWidth(count + failed))
      let col = x + 2 + screen.text(x + 2, y, truncate(job.title, titleWidth), style.copyWith(fg: accent, bold: true))
      screen.text(col, y, count, style.copyWith(fg: Palette.muted))
      if !failed.isEmpty { screen.text(col + textWidth(count), y, failed, style.copyWith(fg: Palette.error)) }
      return
    }
    guard let item = entry.data as? TransferItem else { return }
    let (mark, color): (String, Rgb) = switch item.state {
    case .waiting: ("・", Palette.muted)
    case .running: ("▶", Palette.lime)
    case .done: ("✓", Palette.green)
    case .failed: ("✗", Palette.error)
    case .cancelled: ("－", Palette.muted)
    }
    let name = item.isDir ? "\(item.name)/" : item.name
    let nameColor = marked ? Palette.marked : item.isDir ? Palette.directory : fileColor
    var col = x + 4
    screen.text(x + 2, y, mark, style.copyWith(fg: color, bold: true))
    if case .failed(let reason) = item.state {
      let nameWidth = min(textWidth(name), max(0, (width - 4) / 2))
      col += screen.text(col, y, truncate(name, nameWidth), style.copyWith(fg: nameColor, bold: marked))
      screen.text(col + 1, y, truncate(reason.replacingOccurrences(of: "\n", with: " "), max(0, x + width - col - 1)), style.copyWith(fg: Palette.error))
      return
    }
    let nameWidth = max(0, width - 4 - 10)
    screen.text(col, y, truncate(name, nameWidth), style.copyWith(fg: nameColor, bold: marked))
    screen.text(col + nameWidth + 1, y, padLeft(item.isDir ? "<DIR>" : (item.size.map(formatBytes) ?? ""), 9), style.copyWith(fg: Palette.muted))
  }

  func bindTransfersKeys(_ map: inout KeyMap) {
    map.bind(.enter, command: BlockCommand { $0.workspace.leaveTransfers() })
    map.bind(.char("g"), command: TransferMenu(), highlight: "G")
    map.bind(.function(12), command: ClearTransfers())
  }
}

final class LeftTransfersPane: LeftPane, TransfersPane {
  let browser: TransfersBrowser
  var needsRefresh = false
  init(_ app: App, _ browser: TransfersBrowser) { self.browser = browser; super.init(app); refresh() }
  func refresh() { performRefresh() }
  override func buildKeyMap(_ map: inout KeyMap, in workspace: Workspace) {
    super.buildKeyMap(&map, in: workspace)
    bindTransfersKeys(&map)
  }
}

final class RightTransfersPane: RightPane, TransfersPane {
  let browser: TransfersBrowser
  var needsRefresh = false
  init(_ app: App, _ browser: TransfersBrowser) { self.browser = browser; super.init(app); refresh() }
  func refresh() { performRefresh() }
  override func buildKeyMap(_ map: inout KeyMap, in workspace: Workspace) {
    super.buildKeyMap(&map, in: workspace)
    bindTransfersKeys(&map)
  }
}

final class ClearTransfers: Command {
  override var label: String { "Clear" }
  override var needsReady: Bool { false }
  override func available(_ pane: Pane) -> Bool { (pane as? TransfersPane)?.transfers.hasClearable == true }
  override func run(_ c: CommandContext) async {
    guard let pane = c.pane as? TransfersPane else { return }
    pane.transfers.clearFinished()
    pane.marks.clear()
    pane.refresh()
  }
}

final class TransferMenu: Command {
  override var label: String { "Transfer" }
  override func run(_ c: CommandContext) async {
    guard let pane = c.pane as? TransfersPane else { return }
    let items = c.targets.flatMap { mark -> [TransferItem] in
      (mark.entry.data as? TransferJob)?.items ?? (mark.entry.data as? TransferItem).map { [$0] } ?? []
    }
    let retryable = items.filter(\.retryable)
    let cancellable = items.filter { !$0.state.finished }
    let running = pane.transfers.running?.job
    let options = (!cancellable.isEmpty ? ["cancel"] : []) + (running != nil ? ["cancel running"] : []) + (!retryable.isEmpty ? ["retry"] : [])
    guard !options.isEmpty,
      let choice = await c.app.askChoice(label, options, closeKey: { ($0.name == "f12" && !$0.shift) || $0.isLetter("g") }, closeAtEdges: true)
    else { return }
    switch options[choice] {
    case "cancel":
      let waiting = cancellable.filter { if case .waiting = $0.state { true } else { false } }
      for item in waiting + cancellable.filter({ i in !waiting.contains { $0 === i } }) { pane.transfers.cancel(item) }
    case "cancel running":
      if let running, !running.finished { pane.transfers.cancel(running) }
    case "retry":
      pane.transfers.retry(retryable)
    default: return
    }
    pane.marks.clear()
    pane.refresh()
  }
}

import Foundation

enum ConflictChoice { case overwrite, rename, skip }

struct ConflictDecision {
  init(_ choice: ConflictChoice, applyToAll: Bool = false) { self.choice = choice; self.applyToAll = applyToAll }
  let choice: ConflictChoice
  let applyToAll: Bool
}

typealias ConflictResolver = (String) async -> ConflictDecision?
struct PlanCancelled: Error {}

final class Conflicts {
  init(_ resolver: @escaping ConflictResolver) { self.resolver = resolver }
  let resolver: ConflictResolver
  private var all: ConflictChoice?

  func ask(_ path: String) async throws -> ConflictChoice {
    if let remembered = all { return remembered }
    guard let decision = await resolver(path) else { throw PlanCancelled() }
    if decision.applyToAll { all = decision.choice }
    return decision.choice
  }
}

/// 転送する1項目の状態。
enum TransferState {
  case waiting, running, done, failed(String), cancelled

  var finished: Bool {
    switch self {
    case .waiting, .running: false
    case .done, .failed, .cancelled: true
    }
  }
}

/// 転送する1項目。
final class TransferItem {
  init(_ name: String, isDir: Bool = false, size: Int? = nil, group: Int = 0, _ run: @escaping () async throws -> Void) {
    self.name = name; self.isDir = isDir; self.size = size; self.group = group; self.run = run
  }

  let name: String
  let isDir: Bool
  let size: Int?
  let group: Int
  let run: () async throws -> Void
  var state = TransferState.waiting
  fileprivate var order = 0

  var retryable: Bool {
    switch state {
    case .failed, .cancelled: true
    default: false
    }
  }
}

/// 1回の転送（G・F12 を1回押した分）。
final class TransferJob {
  init(_ title: String, _ items: [TransferItem], finish: @escaping (TransferJob) async -> Void = { _ in }) {
    self.title = title; self.items = items; self.finish = finish
  }

  let title: String
  let items: [TransferItem]
  let finish: (TransferJob) async -> Void

  var finished: Bool { items.allSatisfy(\.state.finished) }
  var doneCount: Int { items.filter { if case .done = $0.state { true } else { false } }.count }
  var failedCount: Int { items.filter { if case .failed = $0.state { true } else { false } }.count }

  func groupDone(_ group: Int) -> Bool {
    items.filter { $0.group == group }.allSatisfy { if case .done = $0.state { true } else { false } }
  }
}

/// 裏で動かす転送の順番待ちと履歴。
final class Transfers {
  private(set) var jobs: [TransferJob] = []
  private var current: (item: TransferItem, task: Task<Void, Error>)?
  private var finishedJobs: Set<ObjectIdentifier> = []
  private var nextOrder = 0
  var onChange: (() -> Void)?
  var onJobFinished: ((TransferJob) -> Void)?

  var busy: Bool { current != nil || jobs.contains { !$0.finished } }
  var hasClearable: Bool { jobs.contains { $0.finished && finishedJobs.contains(ObjectIdentifier($0)) } }

  var running: (job: TransferJob, item: TransferItem)? {
    guard let item = current?.item, let job = jobs.first(where: { $0.items.contains { $0 === item } }) else { return nil }
    return (job, item)
  }

  private func enqueue(_ item: TransferItem) {
    item.state = .waiting
    item.order = nextOrder
    nextOrder += 1
  }

  func add(_ job: TransferJob) {
    job.items.forEach(enqueue)
    jobs.append(job)
    onChange?()
    if job.items.isEmpty { Task { await finish(job) } }
    pump()
  }

  func cancel(_ item: TransferItem) {
    switch item.state {
    case .waiting:
      item.state = .cancelled
      if let job = jobs.first(where: { $0.items.contains { $0 === item } }), job.finished { Task { await finish(job) } }
    case .running: current?.task.cancel()
    default: return
    }
    onChange?()
  }

  func cancel(_ job: TransferJob) {
    for item in job.items { if case .waiting = item.state { item.state = .cancelled } }
    if let item = job.items.first(where: { if case .running = $0.state { true } else { false } }) {
      cancel(item)
    } else if job.finished {
      Task { await finish(job) }
    }
    onChange?()
  }

  func retry(_ items: [TransferItem]) {
    let targets = items.filter(\.retryable)
    guard !targets.isEmpty else { return }
    for item in targets {
      enqueue(item)
      if let job = jobs.first(where: { $0.items.contains { $0 === item } }) { finishedJobs.remove(ObjectIdentifier(job)) }
    }
    onChange?()
    pump()
  }

  func clearFinished() {
    jobs.removeAll { job in
      let id = ObjectIdentifier(job)
      guard job.finished && finishedJobs.contains(id) else { return false }
      finishedJobs.remove(id)
      return true
    }
    onChange?()
  }

  private func pump() {
    guard current == nil else { return }
    let waiting = jobs.flatMap { job in job.items.filter { if case .waiting = $0.state { true } else { false } }.map { (job, $0) } }
    guard let (job, item) = waiting.min(by: { $0.1.order < $1.1.order }) else { return }
    item.state = .running
    let task = Task { try await item.run() }
    current = (item, task)
    onChange?()
    Task {
      do { try await task.value; item.state = .done }
      catch { item.state = task.isCancelled ? .cancelled : .failed(errorMessage(error)) }
      current = nil
      if job.finished { await finish(job) }
      onChange?()
      pump()
    }
  }

  private func finish(_ job: TransferJob) async {
    guard finishedJobs.insert(ObjectIdentifier(job)).inserted else { return }
    await job.finish(job)
    onJobFinished?(job)
    onChange?()
  }
}

func uncancelled<T>(_ body: @escaping () async throws -> T) async throws -> T {
  try await Task { try await body() }.value
}

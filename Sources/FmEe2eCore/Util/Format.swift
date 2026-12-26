import Darwin
import Foundation

// ---- タイマー・待機・JSON5 ----

final class OneShotTimer {
  private var item: DispatchWorkItem?

  init(milliseconds: Int, _ action: @escaping () -> Void) {
    let item = DispatchWorkItem { MainActor.assumeIsolated { action() } }
    self.item = item
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(milliseconds), execute: item)
  }

  deinit { cancel() }
  var isActive: Bool { item.map { !$0.isCancelled } ?? false }
  func cancel() { item?.cancel(); item = nil }
}

final class PeriodicTimer {
  private let source: DispatchSourceTimer

  init(milliseconds: Int, _ action: @escaping () -> Void) {
    source = DispatchSource.makeTimerSource(queue: .main)
    source.schedule(deadline: .now() + .milliseconds(milliseconds), repeating: .milliseconds(milliseconds))
    source.setEventHandler { MainActor.assumeIsolated { action() } }
    source.resume()
  }

  deinit { source.cancel() }
  func cancel() { source.cancel() }
}

func delay(milliseconds: Int) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

func json5Text(_ value: Any) -> String { json5Text(value, indent: "") + "\n" }

private func json5Text(_ value: Any, indent: String) -> String {
  let inner = indent + "  "
  switch value {
  case let map as [String: Any]:
    if map.isEmpty { return "{}" }
    return "{\n" + map.keys.sorted().map { "\(inner)\(json5Key($0)): \(json5Text(map[$0]!, indent: inner)),\n" }.joined() + indent + "}"
  case let list as [Any]:
    if list.isEmpty { return "[]" }
    return "[\n" + list.map { "\(inner)\(json5Text($0, indent: inner)),\n" }.joined() + indent + "]"
  case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID():
    return number.boolValue ? "true" : "false"
  case is NSNull:
    return "null"
  default:
    let data = (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data("null".utf8)
    return String(decoding: data, as: UTF8.self)
  }
}

private func json5Key(_ key: String) -> String {
  key.range(of: #"^[A-Za-z_$][A-Za-z0-9_$]*$"#, options: .regularExpression) != nil ? key : json5Text(key, indent: "")
}

// ---- 日付・正規表現・容量フォーマット ----

private nonisolated let lsMonths = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

nonisolated func regexGroup(_ m: Regex<AnyRegexOutput>.Match, _ i: Int) -> String? { m.output[i].substring.map(String.init) }

nonisolated func localDateTime(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = .current
  return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
}

nonisolated func yearOf(_ date: Date) -> Int {
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = .current
  return calendar.component(.year, from: date)
}

/// ls -l / tar -tv の「Oct 28 06:50」または「Oct 28 2025」形式の日付を読む。
nonisolated func parseLsDate(_ month: String, _ day: String, _ timeOrYear: String, _ now: Date) -> Date? {
  let m = (lsMonths.firstIndex(of: month) ?? -1) + 1
  guard m > 0, let d = Int(day) else { return nil }
  if !timeOrYear.contains(":") { return Int(timeOrYear).map { localDateTime($0, m, d) } }
  let parts = timeOrYear.split(separator: ":").compactMap { Int($0) }
  guard parts.count >= 2 else { return nil }
  let year = yearOf(now)
  let date = localDateTime(year, m, d, parts[0], parts[1])
  return date > now.addingTimeInterval(86400) ? localDateTime(year - 1, m, d, parts[0], parts[1]) : date
}

nonisolated func formatBytes(_ bytes: Int) -> String {
  let units = ["B", "KB", "MB", "GB", "TB"]
  var value = Double(bytes), unit = 0
  while value >= 1024 && unit < units.count - 1 { value /= 1024; unit += 1 }
  return unit == 0 ? "\(bytes) B" : "\(String(format: value < 10 ? "%.1f" : "%.0f", value)) \(units[unit])"
}

private nonisolated func two(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }

nonisolated func formatDate(_ t: Date) -> String {
  let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: t)
  return "\(two(c.year! % 100))-\(two(c.month!))-\(two(c.day!)) \(two(c.hour!)):\(two(c.minute!))"
}

nonisolated struct DiskUsage: Sendable {
  init(total: Int? = nil, used: Int? = nil, free: Int? = nil, memory: MemoryUsage? = nil) {
    self.total = total; self.used = used; self.free = free; self.memory = memory
  }
  let total: Int?, used: Int?, free: Int?, memory: MemoryUsage?
}

nonisolated struct MemoryUsage: Sendable { let used: Int, total: Int }

nonisolated func parseMeminfo(_ output: String) -> MemoryUsage? {
  var values: [String: Int] = [:]
  for line in output.components(separatedBy: "\n") {
    let fields = line.split { $0 == " " || $0 == "\t" || $0 == ":" }
    if fields.count >= 2, let kib = Int(fields[1]) { values[String(fields[0])] = kib * 1024 }
  }
  guard let total = values["MemTotal"], let available = values["MemAvailable"], total > 0 else { return nil }
  return MemoryUsage(used: total - available, total: total)
}

func apparentSize(_ dir: String) async -> Int? {
  guard let run = try? await runProcess("/usr/bin/du", ["-A", "-sk", dir]),
    let field = run.stdout.split(whereSeparator: { $0 == " " || $0 == "\t" }).first, let kib = Int(field)
  else { return nil }
  return kib * 1024
}

nonisolated func parseDf(_ output: String) -> DiskUsage? {
  let lines = output.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
  guard lines.count >= 2 else { return nil }
  let fields = lines.last!.split { $0 == " " || $0 == "\t" }.map(String.init)
  guard fields.count >= 4 else { return nil }
  func kib(_ s: String) -> Int? { Int(s).map { $0 * 1024 } }
  return DiskUsage(total: kib(fields[1]), used: kib(fields[2]), free: kib(fields[3]))
}

nonisolated func evictLocalCopies(_ paths: [String]) async -> [String] {
  guard !paths.isEmpty else { return [] }
  return await withCheckedContinuation { continuation in
    DispatchQueue.global(qos: .utility).async {
      continuation.resume(returning: paths.filter { (try? FileManager.default.evictUbiquitousItem(at: URL(fileURLWithPath: $0))) == nil })
    }
  }
}

nonisolated func memoryUsage() -> MemoryUsage? {
  var stats = vm_statistics64()
  var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
  let result = withUnsafeMutablePointer(to: &stats) {
    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
  }
  guard result == KERN_SUCCESS else { return nil }
  let used = (Int(stats.internal_page_count) - Int(stats.purgeable_count) + Int(stats.wire_count) + Int(stats.compressor_page_count)) * Int(vm_kernel_page_size)
  return MemoryUsage(used: used, total: Int(ProcessInfo.processInfo.physicalMemory))
}

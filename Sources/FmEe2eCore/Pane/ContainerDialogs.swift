/// Apple Container の各種フォーム小窓（作成設定・Containerfile・イメージ検索・ネットワーク作成/詳細）。

private func trimField(_ field: InputField) -> String { field.value.trimmingCharacters(in: .whitespaces) }
private func splitWords(_ field: InputField) -> [String] { field.value.split(whereSeparator: \.isWhitespace).map(String.init) }

final class ContainerSettingsDialog: Modal {
  enum Choice {
    case apply(ContainerSettings)
    case chooseNetwork(ContainerSettings)
  }

  init(_ name: String, _ settings: ContainerSettings, baseImage: String? = nil, row: Int = 0, _ close: @escaping (Choice?) -> Void) {
    self.name = name
    self.close = close
    self.baseImage = baseImage
    self.row = row
    rosetta = settings.rosetta
    networks = settings.networks
    fields = [settings.image, settings.platform, settings.cpus, settings.memory, settings.ports.joined(separator: " ")].map { InputField(initial: $0) }
    mounts = settings.mounts.map { [InputField(initial: $0.source), InputField(initial: $0.target)] }
    readonly = settings.mounts.map { $0.options.split(separator: ",").contains("ro") }
    super.init(tr("container.settings.title", ["name": name]))
    keepEmptyMount()
  }

  let name: String
  let close: (Choice?) -> Void
  private let baseImage: String?
  private var offset: Int { baseImage == nil ? 0 : 1 }
  private let fields: [InputField]
  private var mounts: [[InputField]]
  private var readonly: [Bool]
  private var rosetta: Bool
  private let networks: [String]

  private(set) var row: Int
  private(set) var column = 0
  private static let fixedRows = 7
  private static let rosettaRow = 2
  static let networksRow = 6
  private var rowCount: Int { Self.fixedRows + mounts.count }

  private func field(_ row: Int, _ column: Int) -> InputField? {
    if row >= Self.fixedRows { return column < 2 ? mounts[row - Self.fixedRows][column] : nil }
    return switch row {
    case 0, 1: fields[row]
    case 3, 4, 5: fields[row - 1]
    default: nil
    }
  }

  override var focusedField: InputField? { field(row, column) }

  private func keepEmptyMount() {
    if mounts.last.map({ $0.contains { !$0.value.isEmpty } }) ?? true {
      mounts.append([InputField(), InputField()])
      readonly.append(false)
    }
  }

  var result: ContainerSettings {
    ContainerSettings(
      image: trimField(fields[0]), platform: trimField(fields[1]), rosetta: rosetta,
      cpus: trimField(fields[2]), memory: trimField(fields[3]), ports: splitWords(fields[4]), networks: networks,
      mounts: zip(mounts, readonly).map { ContainerMount(source: trimField($0.0[0]), target: trimField($0.0[1]), options: $0.1 ? "ro" : "") }
        .filter { !($0.source.isEmpty && $0.target.isEmpty) }
    )
  }

  override func preferredWidth(_ screen: Screen) -> Int { min(screen.width - 4, 110) }
  override func bodyHeight(_ innerWidth: Int) -> Int { 13 + offset + mounts.count }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ innerWidth: Int) {
    screen.text(x, y, truncate(name, innerWidth), background.copyWith(bold: true))
    var labels = ["image", "platform", "rosetta", "cpus", "memory", "ports", "networks", "mounts"].map { tr("container.info.\($0)") }
    if baseImage != nil { labels[0] = tr("container.settings.build_image") }
    let (labelWidth, valueWidth) = formColumns(labels + [tr("container.settings.base_image")], innerWidth: innerWidth)
    if let baseImage {
      drawFormLabel(screen, x, y + 2, labelWidth, tr("container.settings.base_image"), selected: false)
      screen.text(x + labelWidth, y + 2, truncate(baseImage, valueWidth), background)
    }
    for index in 0..<Self.fixedRows {
      let rowY = y + 2 + offset + index
      let selected = index == row
      drawFormLabel(screen, x, rowY, labelWidth, labels[index], selected: selected)
      if let field = field(index, 0) {
        field.draw(screen, x + labelWidth, rowY, valueWidth, focused: selected)
      } else if index == Self.networksRow {
        let text = networks.isEmpty ? "default" : networks.joined(separator: " ")
        screen.text(x + labelWidth, rowY, truncate(text, valueWidth), background.copyWith(bg: selected ? Palette.selected : nil, bold: selected))
      } else {
        drawCheckbox(screen, x + labelWidth, rowY, checked: rosetta, selected: selected)
      }
    }
    let optionWidth = min(8, valueWidth / 6)
    let hostWidth = max(0, (valueWidth - optionWidth - 2) * 3 / 5)
    let guestWidth = max(0, valueWidth - optionWidth - 2 - hostWidth)
    let cols = [(x + labelWidth, hostWidth), (x + labelWidth + hostWidth + 1, guestWidth), (x + labelWidth + hostWidth + guestWidth + 2, optionWidth)]
    let headerY = y + 2 + offset + Self.fixedRows + 1
    drawFormLabel(screen, x, headerY, labelWidth, labels[Self.fixedRows], selected: row >= Self.fixedRows)
    for (i, key) in ["mount_host", "mount_guest", "mount_readonly"].enumerated() where cols[i].1 > 0 {
      screen.text(cols[i].0, headerY, truncate(tr("container.settings.\(key)"), cols[i].1), background.copyWith(fg: Palette.muted))
    }
    for (index, fields) in mounts.enumerated() {
      let rowY = headerY + 1 + index
      for (col, field) in fields.enumerated() where cols[col].1 > 0 {
        field.draw(screen, cols[col].0, rowY, cols[col].1, focused: row == Self.fixedRows + index && column == col)
      }
      drawCheckbox(screen, cols[2].0, rowY, checked: readonly[index], selected: row == Self.fixedRows + index && column == 2)
    }
    screen.text(x, headerY + mounts.count + 2, truncate(tr("container.settings.note"), innerWidth), background.copyWith(fg: Palette.muted))
  }

  override var hints: [(String, String)] {
    [("↑↓", tr("dialogs.hint.move")), ("Tab", tr("container.settings.next_field")), ("Space", tr("dialogs.hint.toggle")),
      ("Enter", tr("dialogs.hint.apply")), ("Esc", tr("dialogs.cancel"))]
  }

  override func handleKey(_ key: Key) {
    switch key.name {
    case "escape": close(nil)
    case "enter": close(row == Self.networksRow ? .chooseNetwork(result) : .apply(result))
    case "up": row = cycled(row, by: -1, in: rowCount)
    case "down": row = cycled(row, by: 1, in: rowCount)
    case "tab":
      if row >= Self.fixedRows && column < 2 { column += 1 } else { column = 0; row = cycled(row, by: 1, in: rowCount) }
    case "backTab":
      if row >= Self.fixedRows && column > 0 { column -= 1 } else {
        row = cycled(row, by: -1, in: rowCount)
        column = row >= Self.fixedRows ? 2 : 0
      }
    case "char" where row == Self.rosettaRow && key.char == " ": rosetta.toggle()
    case "char" where row >= Self.fixedRows && column == 2 && key.char == " ": readonly[row - Self.fixedRows].toggle()
    default:
      _ = field(row, row >= Self.fixedRows ? column : 0)?.handleKey(key)
      keepEmptyMount()
    }
    if row < Self.fixedRows { column = 0 }
  }
}

final class ContainerfileDialog: Modal {
  enum Choice {
    case apply(ContainerfileSettings)
    case choosePlatform(ContainerfileSettings)
    case chooseImage(ContainerfileSettings)
  }

  init(_ path: String, _ settings: ContainerfileSettings, isNew: Bool, row: Int = 0, _ close: @escaping (Choice?) -> Void) {
    self.path = path
    self.isNew = isNew
    self.close = close
    self.row = row
    platform = settings.platform
    image = settings.image
    fields = [
      settings.packages.joined(separator: " "), settings.environment.joined(separator: " "),
      settings.timezone, settings.language, settings.charset, settings.workdir, settings.ports.joined(separator: " "),
    ].map { InputField(initial: $0) }
    switch settings.command {
    case .keepRunning: command = 0; customCommand = InputField()
    case .image: command = 1; customCommand = InputField()
    case .custom(let text): command = 2; customCommand = InputField(initial: text)
    }
    super.init("Containerfile")
    if skipped(self.row) { move(1) }
  }

  let path: String
  let isNew: Bool
  let close: (Choice?) -> Void
  private let platform: String
  private let image: String
  private let fields: [InputField]
  private let customCommand: InputField
  private var command: Int

  private(set) var row: Int
  static let platformRow = 0
  static let imageRow = 1
  private static let packagesRow = 2
  private static let commandRow = 9
  private static let customRow = 10
  private static let buttonRow = 11
  private static let rowCount = 12

  private func field(_ row: Int) -> InputField? {
    if (Self.packagesRow..<(Self.packagesRow + fields.count)).contains(row) { return fields[row - Self.packagesRow] }
    return row == Self.customRow ? customCommand : nil
  }

  override var focusedField: InputField? { field(row) }
  private var manager: PackageManager? { PackageManager.of(image) }

  private func skipped(_ row: Int) -> Bool {
    (row == Self.imageRow && platform.isEmpty) || (row == Self.customRow && command != 2) || (row == Self.packagesRow && manager == nil)
  }

  private func move(_ step: Int) {
    repeat { row = cycled(row, by: step, in: Self.rowCount) } while skipped(row)
  }

  var result: ContainerfileSettings {
    ContainerfileSettings(
      platform: platform, image: image, packages: splitWords(fields[0]), environment: splitWords(fields[1]),
      timezone: trimField(fields[2]), language: trimField(fields[3]), charset: trimField(fields[4]),
      workdir: trimField(fields[5]), ports: splitWords(fields[6]),
      command: [.keepRunning, .image, .custom(trimField(customCommand))][command]
    )
  }

  private var labels: [String] {
    [tr("container.containerfile.platform"), tr("container.containerfile.image"),
      manager.map { tr("container.containerfile.packages", ["manager": $0.rawValue]) } ?? tr("container.containerfile.packages_none"),
      tr("container.containerfile.environment"), tr("container.containerfile.timezone"), tr("container.containerfile.language"),
      tr("container.containerfile.charset"), tr("container.containerfile.workdir"), tr("container.containerfile.ports"),
      tr("container.containerfile.command"), tr("container.containerfile.custom_command")]
  }

  override func preferredWidth(_ screen: Screen) -> Int { min(screen.width - 4, 110) }
  override func bodyHeight(_ innerWidth: Int) -> Int { 15 }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ innerWidth: Int) {
    screen.text(x, y, truncate(path, innerWidth), background.copyWith(bold: true))
    let labels = labels
    let columns = formColumns(labels, innerWidth: innerWidth)
    let commandOptions = ["keep_running", "image_default", "custom"].map { tr("container.containerfile.\($0)") }
    for index in 0..<labels.count {
      let rowY = y + 2 + index
      let selected = index == row
      drawFormLabel(screen, x, rowY, columns.labelWidth, labels[index], selected: selected)
      if skipped(index) { continue }
      if let field = field(index) {
        field.draw(screen, x + columns.labelWidth, rowY, columns.valueWidth, focused: selected)
      } else if index == Self.platformRow || index == Self.imageRow {
        let value = index == Self.platformRow ? platform : image
        let text = value.isEmpty ? tr("container.containerfile.choose_image") : value
        screen.text(x + columns.labelWidth, rowY, truncate(text, columns.valueWidth), background.copyWith(
          fg: value.isEmpty ? Palette.muted : Palette.text, bg: selected ? Palette.selected : nil, bold: selected && !value.isEmpty))
      } else {
        drawFormChoices(screen, x + columns.labelWidth, rowY, columns.valueWidth, commandOptions, chosenIndex: command, selected: selected)
      }
    }
    drawButton(screen, x + columns.labelWidth, y + 2 + labels.count + 1, columns.valueWidth,
      tr(isNew ? "container.containerfile.create" : "container.containerfile.save"), selected: row == Self.buttonRow)
  }

  override var hints: [(String, String)] {
    [("↑↓", tr("dialogs.hint.move")), ("←→", tr("dialogs.hint.toggle")), ("Enter", tr("dialogs.hint.apply")), ("Esc", tr("dialogs.cancel"))]
  }

  override func handleKey(_ key: Key) {
    switch key.name {
    case "escape": close(nil)
    case "enter":
      close(row == Self.platformRow ? .choosePlatform(result) : row == Self.imageRow ? .chooseImage(result) : .apply(result))
    case "up", "backTab": move(-1)
    case "down", "tab": move(1)
    case "right" where row == Self.commandRow, "char" where row == Self.commandRow && key.char == " ":
      command = cycled(command, by: 1, in: 3)
    case "left" where row == Self.commandRow:
      command = cycled(command, by: -1, in: 3)
    default: _ = field(row)?.handleKey(key)
    }
  }
}

final class ImageSearchDialog: Modal {
  struct Query: Equatable {
    var image = ""
    var tag = ""
    var architecture = ImageSearchDialog.architectures[0]
  }

  static let architectures = ["arm64", "amd64"]

  init(_ query: Query, _ close: @escaping (Query?) -> Void) {
    self.close = close
    image = InputField(initial: query.image)
    tag = InputField(initial: query.tag)
    architecture = Self.architectures.firstIndex(of: query.architecture) ?? 0
    super.init(tr("container.images.pull"))
  }

  let close: (Query?) -> Void
  private let image: InputField
  private let tag: InputField
  private var architecture: Int
  private(set) var row = 0

  private func field(_ row: Int) -> InputField? { row == 0 ? image : row == 1 ? tag : nil }
  override var focusedField: InputField? { field(row) }
  var result: Query { Query(image: trimField(image), tag: trimField(tag), architecture: Self.architectures[architecture]) }

  override func preferredWidth(_ screen: Screen) -> Int { min(screen.width - 4, 80) }
  override func bodyHeight(_ innerWidth: Int) -> Int { 5 }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ innerWidth: Int) {
    let labels = ["image", "tag", "architecture"].map { tr("container.images.search_\($0)") }
    let columns = formColumns(labels, innerWidth: innerWidth)
    for (index, label) in labels.enumerated() {
      let rowY = y + index
      let selected = index == row
      if let field = field(index) {
        drawFormField(screen, x, rowY, columns, label, field, selected: selected)
      } else {
        drawFormLabel(screen, x, rowY, columns.labelWidth, label, selected: selected)
        drawFormChoices(screen, x + columns.labelWidth, rowY, columns.valueWidth, Self.architectures, chosenIndex: architecture, selected: selected)
      }
    }
    drawButton(screen, x + columns.labelWidth, y + labels.count + 1, columns.valueWidth, tr("container.images.search_button"), selected: row == 3)
  }

  override var hints: [(String, String)] {
    [("↑↓", tr("dialogs.hint.move")), ("←→", tr("dialogs.hint.toggle")), ("Enter", tr("dialogs.hint.apply")), ("Esc", tr("dialogs.cancel"))]
  }

  override func handleKey(_ key: Key) {
    switch key.name {
    case "escape": close(nil)
    case "enter": close(result)
    case "up", "backTab": row = cycled(row, by: -1, in: 4)
    case "down", "tab": row = cycled(row, by: 1, in: 4)
    case "right" where row == 2, "left" where row == 2, "char" where row == 2 && key.char == " ":
      architecture = cycled(architecture, by: 1, in: Self.architectures.count)
    default: _ = field(row)?.handleKey(key)
    }
  }
}

final class NetworkDialog: Modal {
  struct Values: Equatable {
    var name = ""
    var address = ""
    var netmask = ""
  }

  init(creating values: Values, _ close: @escaping (Values?) -> Void) {
    editable = true
    deletable = false
    containers = []
    self.close = close
    fields = [values.name, values.address, values.netmask].map { InputField(initial: $0) }
    super.init(tr("container.networks.create"))
  }

  init(showing values: Values, containers: [String], _ close: @escaping (Values?) -> Void) {
    editable = false
    self.containers = containers
    deletable = containers.isEmpty && values.name != "default"
    self.close = close
    fields = [values.name, values.address, values.netmask].map { InputField(initial: $0) }
    super.init(values.name)
  }

  let editable: Bool
  let deletable: Bool
  let containers: [String]
  let close: (Values?) -> Void
  private let fields: [InputField]
  private(set) var row = 0

  override var focusedField: InputField? { editable && row < fields.count ? fields[row] : nil }
  var result: Values { Values(name: trimField(fields[0]), address: trimField(fields[1]), netmask: trimField(fields[2])) }

  override func preferredWidth(_ screen: Screen) -> Int { min(screen.width - 4, 80) }
  override func bodyHeight(_ innerWidth: Int) -> Int { editable ? 5 : 3 + max(1, containers.count) + (deletable ? 2 : 0) }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ innerWidth: Int) {
    let labels = ["name", "address", "netmask", "containers"].map { tr("container.networks.\($0)") }
    let columns = formColumns(labels, innerWidth: innerWidth)
    for (index, field) in fields.enumerated() {
      if editable {
        drawFormField(screen, x, y + index, columns, labels[index], field, selected: index == row)
      } else {
        drawFormLabel(screen, x, y + index, columns.labelWidth, labels[index], selected: false)
        screen.text(x + columns.labelWidth, y + index, truncate(field.value, columns.valueWidth), background)
      }
    }
    if editable {
      drawButton(screen, x + columns.labelWidth, y + fields.count + 1, columns.valueWidth, tr("container.networks.create_button"), selected: row == 3)
      return
    }
    drawFormLabel(screen, x, y + fields.count, columns.labelWidth, labels[3], selected: false)
    let names = containers.isEmpty ? [tr("container.networks.no_containers")] : containers
    for (index, name) in names.enumerated() {
      screen.text(x + columns.labelWidth, y + fields.count + index, truncate(name, columns.valueWidth), background.copyWith(fg: containers.isEmpty ? Palette.muted : Palette.text))
    }
    if deletable {
      drawButton(screen, x + columns.labelWidth, y + fields.count + names.count + 1, columns.valueWidth, tr("container.networks.delete_button"), selected: true)
    }
  }

  override var hints: [(String, String)] {
    if editable { return [("↑↓", tr("dialogs.hint.move")), ("Enter", tr("dialogs.hint.apply")), ("Esc", tr("dialogs.cancel"))] }
    return [( "Enter", tr(deletable ? "container.networks.delete_button" : "dialogs.hint.close")), ("Esc", tr("dialogs.hint.close"))]
  }

  override func handleKey(_ key: Key) {
    guard editable else {
      if key.name == "escape" || (key.name == "enter" && !deletable) { close(nil) }
      else if key.name == "enter" && deletable { close(result) }
      return
    }
    switch key.name {
    case "escape": close(nil)
    case "enter": close(result)
    case "up", "backTab": row = cycled(row, by: -1, in: 4)
    case "down", "tab": row = cycled(row, by: 1, in: 4)
    default: if row < fields.count { _ = fields[row].handleKey(key) }
    }
  }

  static func prefixLength(_ netmask: String) -> Int? {
    if let length = Int(netmask) { return (0...32).contains(length) ? length : nil }
    let parts = netmask.split(separator: ".").compactMap { UInt32($0) }
    guard parts.count == 4, parts.allSatisfy({ $0 <= 255 }) else { return nil }
    let value = parts.reduce(UInt32(0)) { ($0 << 8) | $1 }
    let length = value.nonzeroBitCount
    return value == (length == 0 ? 0 : UInt32.max << (32 - length)) ? length : nil
  }

  static func netmask(_ length: Int) -> String {
    let value = length == 0 ? UInt32(0) : UInt32.max << (32 - length)
    return [24, 16, 8, 0].map { String((value >> UInt32($0)) & 255) }.joined(separator: ".")
  }
}

// ChargeMonitor — menu bar readout of how much power the Mac is pulling from its charger.
//
// Live wattage comes from the SMC's power sensors, which update about every second.
// Charger and battery details come from the AppleSmartBattery IORegistry entry (the
// same data `ioreg -rn AppleSmartBattery` prints), which only refreshes about once a
// minute. Neither needs special permissions.
// Run `ChargeMonitor --once` from a terminal to print a single reading.

import AppKit
import IOKit
import IOKit.ps
import os
import ServiceManagement

struct Reading {
    var connected = false
    var charging = false
    var fullyCharged = false

    // What the charger advertises / negotiated.
    var adapterName: String?
    var adapterWatts: Double?
    var adapterVolts: Double?
    var adapterAmps: Double?
    var offers: [(volts: Double, amps: Double, active: Bool)] = []

    // What is actually flowing in from the charger right now.
    var inWatts = 0.0
    var inVolts = 0.0
    var inAmps = 0.0

    var systemWatts = 0.0   // what the Mac itself is using
    var batteryWatts = 0.0  // + into the battery, − out of it
    var percent = 0
    var minutesToFull: Int?
    var minutesToEmpty: Int?
    var tempC = 0.0
    var cycles = 0
    var health: Double?
}

/// Reads sensors from the System Management Controller. The key names are undocumented;
/// these are the ones Apple Silicon Macs use, and any that are missing read as nil.
final class SMC {
    private var connection: io_connect_t = 0
    private var keyInfo: [UInt32: (size: UInt32, type: UInt32)] = [:]

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
    }

    deinit { IOServiceClose(connection) }

    /// Reads a key stored as a 4-byte float ("flt ").
    func float(_ name: String) -> Double? {
        guard let value = read(name), value.type == fourCC("flt "), value.bytes.count == 4 else { return nil }
        return Double(value.bytes.withUnsafeBytes { $0.loadUnaligned(as: Float.self) })
    }

    /// Reads a key stored as a 2-byte integer ("si16" or "ui16"), little-endian on Apple Silicon.
    func int16(_ name: String) -> Int? {
        guard let value = read(name), value.bytes.count == 2 else { return nil }
        let raw = UInt16(value.bytes[value.bytes.startIndex]) | UInt16(value.bytes[value.bytes.startIndex + 1]) << 8
        switch value.type {
        case fourCC("si16"): return Int(Int16(bitPattern: raw))
        case fourCC("ui16"): return Int(raw)
        default: return nil
        }
    }

    /// Every key this SMC has (a few thousand on Apple Silicon), at one driver call each.
    func keys() -> [String] {
        guard let count = read("#KEY"), count.bytes.count == 4 else { return [] }
        let total = count.bytes.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }  // big-endian, unlike the sensors
        return (0..<total).compactMap { index in
            call(key: 0, command: 8, index: index).map { reply in
                let key = reply.uint32(at: 0)
                return String(bytes: [24, 16, 8, 0].map { UInt8(key >> $0 & 0xff) }, encoding: .ascii) ?? ""
            }
        }
    }

    private func read(_ name: String) -> (type: UInt32, bytes: ArraySlice<UInt8>)? {
        let key = fourCC(name)
        if keyInfo[key] == nil {
            guard let reply = call(key: key, command: 9) else { return nil }
            keyInfo[key] = (reply.uint32(at: 28), reply.uint32(at: 32))
        }
        guard let info = keyInfo[key], info.size <= 32,
              let reply = call(key: key, command: 5, dataSize: info.size) else { return nil }
        return (info.type, reply[48..<48 + Int(info.size)])
    }

    private func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    /// Sends the driver's 80-byte SMCKeyData_t struct. Field offsets: key 0, data size 28,
    /// data type 32, result 40, command 42, key index 44, data bytes 48.
    private func call(key: UInt32, command: UInt8, dataSize: UInt32 = 0, index: UInt32 = 0) -> [UInt8]? {
        var input = [UInt8](repeating: 0, count: 80)
        withUnsafeBytes(of: key) { input.replaceSubrange(0..<4, with: $0) }
        withUnsafeBytes(of: dataSize) { input.replaceSubrange(28..<32, with: $0) }
        withUnsafeBytes(of: index) { input.replaceSubrange(44..<48, with: $0) }
        input[42] = command
        var output = [UInt8](repeating: 0, count: 80)
        var outputSize = output.count
        guard IOConnectCallStructMethod(connection, 2, input, input.count, &output, &outputSize) == KERN_SUCCESS,
              output[40] == 0 else { return nil }
        return output
    }
}

private extension Array where Element == UInt8 {
    func uint32(at offset: Int) -> UInt32 { self[offset..<offset + 4].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } }
}

/// CPU and GPU temperatures and fan speeds.
struct Thermals {
    var cpu: Double?
    var gpu: Double?
    var fans: [Double]  // rpm; 0 while a fan is stopped

    /// The order the thermals history stores them in; a missing temperature is NaN.
    var values: [Double] { [cpu ?? .nan, gpu ?? .nan] + fans }
}

/// Which SMC keys to read for `Thermals`. Temperature key names change between chip
/// generations; on Apple Silicon so far Tp/Te are the CPU cores and Tg the GPU (checked on an
/// M5 Pro by loading each in turn). Averaging 8 keys spread across each group tracks the full
/// average within a few tenths of a degree, at an eighth of the cost of reading them all.
struct ThermalSensors {
    let cpuKeys: [String]
    let gpuKeys: [String]
    let fanCount: Int

    /// Scans every SMC key, which takes about half a second.
    init(smc: SMC) {
        let keys = smc.keys()
        func spread(_ prefixes: [String]) -> [String] {
            let all = keys.filter { key in
                prefixes.contains { key.hasPrefix($0) } && (smc.float(key).map { $0 > 5 && $0 < 130 } ?? false)
            }
            let step = max(1, all.count / 8)
            return Array(stride(from: 0, to: all.count, by: step).map { all[$0] }.prefix(8))
        }
        cpuKeys = spread(["Tp", "Te"])
        gpuKeys = spread(["Tg"])
        fanCount = (0..<8).prefix { smc.float("F\($0)Ac") != nil }.count
    }

    var isEmpty: Bool { cpuKeys.isEmpty && gpuKeys.isEmpty && fanCount == 0 }

    /// MacBook Pros with two fans number the left one 0.
    var fanNames: [String] {
        switch fanCount {
        case 0: []
        case 1: ["Fan"]
        case 2: ["Left fan", "Right fan"]
        default: (1...fanCount).map { "Fan \($0)" }
        }
    }

    func read(_ smc: SMC) -> Thermals {
        func average(_ keys: [String]) -> Double? {
            let values = keys.compactMap { smc.float($0) }
            return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
        }
        return Thermals(cpu: average(cpuKeys), gpu: average(gpuKeys),
                        fans: (0..<fanCount).map { smc.float("F\($0)Ac") ?? 0 })
    }
}

func readBattery(smc: SMC?) -> Reading? {
    guard var r = readBatteryInfo() else { return nil }
    applyLiveSensors(&r, smc: smc)
    return r
}

/// Overwrites the wattage with the SMC's live sensors, when this Mac has them.
func applyLiveSensors(_ r: inout Reading, smc: SMC?) {
    guard let smc else { return }
    // Newer Macs (M5, macOS 27) no longer publish the battery temperature in the IORegistry.
    if r.tempC == 0, let celsius = smc.float("TB0T") { r.tempC = celsius }

    guard let input = smc.float("PDTR"), let system = smc.float("PSTR") else { return }
    r.inWatts = input
    r.inVolts = smc.float("VD0R") ?? 0
    r.inAmps = smc.float("ID0R") ?? 0
    if input > 1 { r.connected = true }

    // While plugged in, PSTR trails PDTR by about a second, so input − system swings by
    // several watts even when the battery is idle. The battery's own current sensor doesn't
    // lag, so use it to split the input between the battery and the Mac.
    if r.connected, let milliamps = smc.int16("B0AC"), let millivolts = smc.int16("B0AV") {
        r.batteryWatts = Double(milliamps * millivolts) / 1_000_000
        r.systemWatts = max(0, input - r.batteryWatts)
    } else {
        r.systemWatts = system
        r.batteryWatts = input - system
    }
}

/// Charger and battery details from the IORegistry. Its wattage figures can be a minute
/// stale, so `applyLiveSensors` replaces them where possible.
func readBatteryInfo() -> Reading? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    guard service != IO_OBJECT_NULL else { return nil }
    defer { IOObjectRelease(service) }

    var unmanaged: Unmanaged<CFMutableDictionary>?
    guard IORegistryEntryCreateCFProperties(service, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
          let props = unmanaged?.takeRetainedValue() as? [String: Any] else { return nil }

    // IOKit stores signed values (e.g. a negative Amperage) as 64-bit bit patterns.
    func int(_ dict: [String: Any]?, _ key: String) -> Int? {
        (dict?[key] as? NSNumber).map { Int($0.int64Value) }
    }
    func milli(_ dict: [String: Any]?, _ key: String) -> Double? {
        int(dict, key).map { Double($0) / 1000 }
    }
    func minutes(_ key: String) -> Int? {
        int(props, key).flatMap { $0 > 0 && $0 < 24 * 60 ? $0 : nil }
    }

    var r = Reading()
    r.connected = props["ExternalConnected"] as? Bool ?? false
    r.charging = props["IsCharging"] as? Bool ?? false
    r.fullyCharged = props["FullyCharged"] as? Bool ?? false
    r.percent = int(props, "CurrentCapacity") ?? 0

    if let telemetry = props["PowerTelemetryData"] as? [String: Any] {
        r.inWatts = milli(telemetry, "SystemPowerIn") ?? 0
        r.inVolts = milli(telemetry, "SystemVoltageIn") ?? 0
        r.inAmps = milli(telemetry, "SystemCurrentIn") ?? 0
    }
    r.batteryWatts = (milli(props, "Voltage") ?? 0) * (milli(props, "Amperage") ?? 0)
    r.systemWatts = max(0, r.inWatts - r.batteryWatts)

    if r.connected, let adapter = props["AdapterDetails"] as? [String: Any] {
        r.adapterName = adapter["Name"] as? String ?? adapter["Description"] as? String
        r.adapterWatts = int(adapter, "Watts").map(Double.init)
        r.adapterVolts = milli(adapter, "AdapterVoltage")
        r.adapterAmps = milli(adapter, "Current")
        if let menu = adapter["UsbHvcMenu"] as? [[String: Any]] {
            let inUse = int(adapter, "UsbHvcHvcIndex")
            r.offers = menu.enumerated().compactMap { position, offer in
                // Unused slots read 65535 (0xFFFF) for both values.
                guard let v = int(offer, "MaxVoltage"), let a = int(offer, "MaxCurrent"),
                      v > 0, a > 0, v < 0xFFFF, a < 0xFFFF else { return nil }
                return (Double(v) / 1000, Double(a) / 1000, (int(offer, "Index") ?? position) == inUse)
            }
        }
    }

    r.minutesToFull = minutes("AvgTimeToFull")
    r.minutesToEmpty = minutes("AvgTimeToEmpty")
    r.tempC = Double(int(props, "Temperature") ?? 0) / 100  // absent on newer Macs; see applyLiveSensors
    r.cycles = int(props, "CycleCount") ?? 0
    // Matches "Maximum Capacity" in System Settings > Battery, which tops out at 100% on a new
    // battery. Newer Macs keep these two inside the BatteryData dictionary.
    let batteryData = props["BatteryData"] as? [String: Any]
    if let nominal = int(props, "NominalChargeCapacity") ?? int(batteryData, "NominalChargeCapacity"),
       let design = int(props, "DesignCapacity") ?? int(batteryData, "DesignCapacity"), design > 0 {
        r.health = min(100, Double(nominal) / Double(design) * 100)
    }
    return r
}

// MARK: - Formatting

func watts(_ w: Double) -> String { String(format: "%.1f W", w) }
func signedWatts(_ w: Double) -> String { String(format: "%@%.1f W", w < 0 ? "−" : "+", abs(w)) }
func duration(_ m: Int) -> String { m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m" }
func num(_ x: Double) -> String { String(format: "%g", (x * 100).rounded() / 100) }

enum GraphKind {
    case power, temperature, fans
}

struct Row {
    var label: String
    var value: String
    var graph: GraphKind?  // hovering the row pops out this graph
    var details: [Row] = []  // or this list
    var checked = false
}

struct Section {
    var title: String
    var rows: [Row]
}

func sections(_ r: Reading, peak: Double?, thermals: Thermals?) -> [Section] {
    var charger: [Row] = []
    if r.connected {
        var rated = r.adapterWatts.map { "\(Int($0)) W" } ?? "—"
        if let v = r.adapterVolts, let a = r.adapterAmps { rated += "  (\(num(v)) V × \(num(a)) A)" }
        charger.append(Row(label: r.adapterName ?? "Charger", value: rated))
        if !r.offers.isEmpty {
            // Summarize here; hovering lists every voltage the charger offers, with the one in use checked.
            let volts = r.offers.map(\.volts)
            let most = r.offers.map { $0.volts * $0.amps }.max() ?? 0
            let range = volts.min() == volts.max() ? "\(num(volts[0])) V" : "\(num(volts.min()!))–\(num(volts.max()!)) V"
            let details = r.offers.map { o in
                Row(label: "\(num(o.volts)) V × \(num(o.amps)) A", value: "\(num((o.volts * o.amps).rounded())) W", checked: o.active)
            }
            charger.append(Row(label: "Offers", value: "\(range), up to \(num(most.rounded())) W", details: details))
        }
        charger.append(Row(label: "Pulling now", value: watts(r.inWatts), graph: .power))
        charger.append(Row(label: "", value: String(format: "%.2f V × %.2f A", r.inVolts, r.inAmps)))
        if let peak { charger.append(Row(label: "Peak since plugged in", value: watts(peak))) }
        if let rated = r.adapterWatts, rated > 0 {
            charger.append(Row(label: "Of charger's rating", value: String(format: "%.0f%%", r.inWatts / rated * 100)))
        }
    } else {
        charger.append(Row(label: "Not connected", value: ""))
    }

    var flow: [Row] = [Row(label: "Mac using", value: watts(r.systemWatts), graph: .power)]
    let battery: String
    // The 1 W dead band absorbs charging losses, which show up as battery power.
    if r.batteryWatts > 1 {
        battery = "\(signedWatts(r.batteryWatts)) charging"
    } else if r.batteryWatts < -1 {
        battery = r.connected ? "\(signedWatts(r.batteryWatts)) charger can't keep up" : "\(signedWatts(r.batteryWatts)) discharging"
    } else {
        battery = r.fullyCharged ? "full" : "not charging"
    }
    flow.append(Row(label: "Battery", value: battery))

    var status = "\(r.percent)%"
    if r.connected, r.charging, r.batteryWatts > 1, let m = r.minutesToFull { status += " · full in \(duration(m))" }
    if !r.connected, let m = r.minutesToEmpty { status += " · \(duration(m)) left" }
    var batteryRows = [Row(label: "Charge", value: status)]
    if let h = r.health { batteryRows.append(Row(label: "Health", value: String(format: "%.0f%% · %d cycle%@", h, r.cycles, r.cycles == 1 ? "" : "s"))) }
    if r.tempC > 0 { batteryRows.append(Row(label: "Temperature", value: String(format: "%.1f °C", r.tempC))) }

    var all = [Section(title: "Charger", rows: charger),
               Section(title: "Power flow", rows: flow),
               Section(title: "Battery", rows: batteryRows)]

    if let thermals {
        var rows: [Row] = []
        // One row for the temperatures and one for the fans; each pops out a graph with every line.
        let temperatures = [("CPU", thermals.cpu), ("GPU", thermals.gpu)].compactMap { name, value in value.map { (name, $0) } }
        if !temperatures.isEmpty {
            rows.append(Row(label: temperatures.map(\.0).joined(separator: " / "),
                            value: temperatures.map { String(format: "%.1f", $0.1) }.joined(separator: " / ") + " °C",
                            graph: .temperature))
        }
        if !thermals.fans.isEmpty {
            let rpm = NumberFormatter()
            rpm.numberStyle = .decimal
            rpm.maximumFractionDigits = 0
            let speeds = thermals.fans.allSatisfy { $0 < 1 } ? "off"
                : thermals.fans.map { $0 < 1 ? "off" : rpm.string(from: $0 as NSNumber) ?? "" }.joined(separator: " / ") + " rpm"
            rows.append(Row(label: thermals.fans.count == 1 ? "Fan" : "Fans", value: speeds, graph: .fans))
        }
        if !rows.isEmpty { all.append(Section(title: "Thermals", rows: rows)) }
    }
    return all
}

func plainText(_ secs: [Section]) -> String {
    secs.map { s in
        ([s.title] + s.rows.flatMap { row in
            let line = row.label.isEmpty ? "  \(row.value)" : row.value.isEmpty ? "  \(row.label)" : "  \(row.label): \(row.value)"
            return [line] + row.details.map { "    \($0.label): \($0.value)\($0.checked ? " (in use)" : "")" }
        }).joined(separator: "\n")
    }.joined(separator: "\n")
}

// MARK: - Menu bar app

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var infoItems: [NSMenuItem] = []
    private var infoLabels: [String] = []
    private var graphs: [(kind: GraphKind, view: HistoryGraphView)] = []
    private let powerHistory = History(fileName: "history.csv", seriesCount: 2)
    private var thermalSensors: ThermalSensors?
    private var thermalHistory: History?
    private var thermals: Thermals?
    private var thermalsTime = Date.distantPast
    private let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
    private var latest: [Section] = []
    private var peak: Double?
    private var adapterKey: String?
    private let smc = SMC()
    private var batteryInfo: Reading?
    private var batteryInfoTime = Date.distantPast
    private var symbol = ""
    private var title = ""
    private var flow = BatteryFlow.idle
    private var menuIsOpen = false

    // Diagnostics for the menu sometimes closing itself right after a click (see `log show
    // --predicate 'subsystem == "local.chargemonitor"'`).
    private let log = Logger(subsystem: "local.chargemonitor", category: "menu")
    private var lastTick: Date?
    private var lastStatusUpdate = Date.distantPast
    private var menuOpenedAt: Date?
    private var rebuildCount = 0
    private var reopenAttempts = 0

    /// Which way power is moving through the battery; it colors the menu bar text.
    private enum BatteryFlow {
        case charging, idle, discharging

        var color: NSColor {
            switch self {
            case .charging: .systemBlue
            // Deeper than systemPurple, but kept light enough to read on a dark menu bar.
            case .idle: .adaptive(light: 0x6d28d9, dark: 0x8b5cf6)
            case .discharging: .systemRed
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // New menu bar items land at the left end of the icons, which on a crowded notched
        // MacBook is hidden behind the notch. Start near the clock instead; if you ⌘-drag
        // it somewhere else, macOS saves that spot over this default.
        UserDefaults.standard.register(defaults: ["NSStatusItem Preferred Position ChargeMonitor": 220])
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "ChargeMonitor"
        statusItem.button?.imagePosition = .imageLeading
        statusItem.button?.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)

        menu.autoenablesItems = false
        menu.delegate = self
        menu.addItem(.separator())
        let copy = NSMenuItem(title: "Copy Readings", action: #selector(copyReadings), keyEquivalent: "c")
        for item in [copy, loginItem] {
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit ChargeMonitor", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu

        refresh()
        // .common mode keeps the numbers updating while the menu is open. The tolerance lets
        // macOS batch this wakeup with others.
        let timer = Timer(timeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = Date()
                if let last = self.lastTick, now.timeIntervalSince(last) > 1.6 {
                    self.log.notice("timer late: \(Int(now.timeIntervalSince(last) * 1000), privacy: .public) ms since last tick")
                }
                self.lastTick = now
                self.refresh()
            }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)

        // Re-read the battery details as soon as macOS reports a power change (charger
        // plugged in or out, charge level ticking over) instead of polling them every second.
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ context in
            let delegate = Unmanaged<AppDelegate>.fromOpaque(context!).takeUnretainedValue()
            MainActor.assumeIsolated { delegate.refresh(rereadBattery: true) }
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }

        // Finding the temperature and fan keys means scanning every SMC key, so do it in the
        // background over its own connection.
        DispatchQueue.global(qos: .utility).async {
            guard let scanner = SMC() else { return }
            let sensors = ThermalSensors(smc: scanner)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard !sensors.isEmpty else { return }
                    self.thermalSensors = sensors
                    self.thermalHistory = History(fileName: "thermals.csv", seriesCount: 2 + sensors.fanCount)
                }
            }
        }
    }

    /// Opening the app again (from Apps, Spotlight or Finder) pops its menu open.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        statusItem.button?.performClick(nil)
        return false
    }

    func menuWillOpen(_ menu: NSMenu) {
        let now = Date()
        menuOpenedAt = now
        let sinceTick = lastTick.map { now.timeIntervalSince($0) * 1000 } ?? -1
        let sinceStatus = now.timeIntervalSince(lastStatusUpdate) * 1000
        menuIsOpen = true
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        let rebuildsBefore = rebuildCount
        refresh(rereadBattery: true)
        log.notice("""
            open: last tick \(Int(sinceTick), privacy: .public) ms ago, last menu bar update \(Int(sinceStatus), privacy: .public) ms ago, \
            rows rebuilt: \(self.rebuildCount > rebuildsBefore, privacy: .public), mouse buttons: \(NSEvent.pressedMouseButtons, privacy: .public), \
            event: \(NSApp.currentEvent.map { "\($0.type.rawValue)" } ?? "none", privacy: .public)
            """)
    }

    func menuDidClose(_ menu: NSMenu) {
        let openFor = menuOpenedAt.map { Date().timeIntervalSince($0) * 1000 } ?? -1
        log.notice("""
            close after \(Int(openFor), privacy: .public) ms, mouse buttons: \(NSEvent.pressedMouseButtons, privacy: .public), \
            event: \(NSApp.currentEvent.map { "\($0.type.rawValue) at \(Int($0.locationInWindow.x)),\(Int($0.locationInWindow.y)) window \($0.windowNumber)" } ?? "none", privacy: .public)
            """)
        menuIsOpen = false
        refresh()  // catch the menu bar text up after it was frozen while the menu was open

        // macOS closes a menu when another app takes the foreground, and Steam's helper process
        // does exactly that whenever focus leaves Steam, a few dozen milliseconds after a click
        // opens this menu. So if the menu closed within half a second and not because of a click
        // or key press, open it again, a few times at most per click.
        let userEvents: [NSEvent.EventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                               .otherMouseDown, .otherMouseUp, .keyDown]
        let closedByUser = NSApp.currentEvent.map { userEvents.contains($0.type) } ?? false
        if openFor >= 0, openFor < 500, !closedByUser, reopenAttempts < 5 {
            reopenAttempts += 1
            log.notice("reopening after another app took the foreground (attempt \(self.reopenAttempts, privacy: .public))")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                MainActor.assumeIsolated { self.statusItem.button?.performClick(nil) }
            }
        } else {
            reopenAttempts = 0
        }
    }

    private func refresh(rereadBattery: Bool = false) {
        // The IORegistry details only change about once a minute, so between power-change
        // notifications they're re-read every 30 seconds; the SMC wattage is read every time.
        if rereadBattery || batteryInfo == nil || Date().timeIntervalSince(batteryInfoTime) > 30 {
            batteryInfo = readBatteryInfo()
            batteryInfoTime = Date()
        }
        guard var r = batteryInfo else {
            statusItem.button?.title = "No battery"
            return
        }
        applyLiveSensors(&r, smc: smc)

        let key = r.connected ? "\(r.adapterName ?? "")|\(r.adapterWatts ?? 0)" : nil
        if key != adapterKey { peak = nil; adapterKey = key }
        if r.connected { peak = max(peak ?? 0, r.inWatts) }

        if !menuIsOpen { updateStatusItem(r) }
        powerHistory.record([r.inWatts, r.systemWatts])

        // Temperatures and fans change slowly and cost more to read (about 2 ms), so they're
        // read every 2 seconds, or every second while the menu is open.
        if let sensors = thermalSensors, let smc, menuIsOpen || Date().timeIntervalSince(thermalsTime) > 1.7 {
            let reading = sensors.read(smc)
            thermals = reading
            thermalsTime = Date()
            thermalHistory?.record(reading.values)
        }

        // The menu's rows and graphs only need updating while someone can see them.
        guard menuIsOpen else { return }
        for graph in graphs {
            if graph.kind == .power {
                graph.view.reference = r.connected ? r.adapterWatts.map { ($0, "\(Int($0)) W charger") } : nil
            }
            if graph.view.window != nil { graph.view.needsDisplay = true }
        }
        latest = sections(r, peak: peak, thermals: thermals)
        updateInfoItems()
    }

    /// Updates the menu bar icon and wattage. This is skipped while the menu is open: on
    /// macOS 27, redrawing the item while a click is opening its menu makes the system
    /// dismiss the menu, and the open menu shows the live numbers anyway.
    private func updateStatusItem(_ r: Reading) {
        // Only touch the menu bar item when what it shows changes; each update redraws it.
        let symbol = r.connected ? "bolt.fill"
            : ["battery.0percent", "battery.25percent", "battery.50percent", "battery.75percent", "battery.100percent"][min(4, (r.percent + 12) / 25)]
        if symbol != self.symbol {
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: r.connected ? "Charger power" : "Battery power")
            image?.isTemplate = true
            statusItem.button?.image = image
            self.symbol = symbol
        }
        // Purple within ±2 W of idle (a top-off trickle at full charge counts as idle). Leaving
        // purple takes more than ±3 W, so the color doesn't flicker around the edge.
        let flow: BatteryFlow
        if !r.connected || r.batteryWatts < -3 {
            flow = .discharging
        } else if r.batteryWatts > 3 {
            flow = .charging
        } else if abs(r.batteryWatts) < 2 {
            flow = .idle
        } else {
            flow = self.flow
        }
        let title = " " + watts(r.connected ? r.inWatts : r.systemWatts)
        if title != self.title || flow != self.flow {
            statusItem.button?.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
                .foregroundColor: flow.color,
            ])
            self.title = title
            self.flow = flow
            lastStatusUpdate = Date()
        }
    }

    /// Rewrites the info rows in place so the menu (and any open graph) can stay open while
    /// values change; the items are only rebuilt when the set of rows changes.
    private func updateInfoItems() {
        // A row's pop-out list is part of the key, so the menu is rebuilt if that list changes.
        let labels = latest.flatMap { [$0.title] + $0.rows.map { row in
            ([row.label] + row.details.map { "\($0.label)\t\($0.value)\t\($0.checked)" }).joined(separator: "\n")
        } }
        if labels == infoLabels {
            let rows = latest.flatMap { [nil] + $0.rows.map(Optional.some) }
            for (item, row) in zip(infoItems, rows) {
                if let row { item.attributedTitle = attributedTitle(row) }
            }
            return
        }
        infoItems.forEach(menu.removeItem)
        graphs.removeAll()
        infoItems = latest.flatMap { [NSMenuItem.sectionHeader(title: $0.title)] + $0.rows.map(infoItem) }
        for (i, item) in infoItems.enumerated() { menu.insertItem(item, at: i) }
        infoLabels = labels
        rebuildCount += 1
    }

    private func infoItem(_ row: Row) -> NSMenuItem {
        let item = NSMenuItem(title: row.label, action: nil, keyEquivalent: "")
        item.attributedTitle = attributedTitle(row)
        item.isEnabled = true  // enabled (with no action) so the text isn't greyed out
        if let kind = row.graph, let graph = graphView(kind) {
            graphs.append((kind, graph))
            let graphItem = NSMenuItem()
            graphItem.view = graph
            item.submenu = NSMenu()
            item.submenu?.addItem(graphItem)
        } else if !row.details.isEmpty {
            item.submenu = NSMenu()
            for detail in row.details {
                let detailItem = NSMenuItem(title: detail.label, action: nil, keyEquivalent: "")
                detailItem.attributedTitle = attributedTitle(detail, valueColumn: 150)
                detailItem.isEnabled = true
                detailItem.state = detail.checked ? .on : .off
                item.submenu?.addItem(detailItem)
            }
        }
        return item
    }

    private func graphView(_ kind: GraphKind) -> HistoryGraphView? {
        switch kind {
        case .power:
            HistoryGraphView(history: powerHistory, style: .power)
        case .temperature:
            thermalHistory.map { HistoryGraphView(history: $0, style: .temperature) }
        case .fans:
            thermalHistory.map { HistoryGraphView(history: $0, style: .fans(named: thermalSensors?.fanNames ?? [])) }
        }
    }

    private func attributedTitle(_ row: Row, valueColumn: CGFloat = 300) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: valueColumn)]
        let font = NSFont.menuFont(ofSize: 0)
        let text = NSMutableAttributedString(string: row.label + "\t", attributes: [
            .font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style,
        ])
        text.append(NSAttributedString(string: row.value, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .medium),
            .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
        ]))
        return text
    }

    @objc private func copyReadings() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(plainText(latest), forType: .string)
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSSound.beep()
        }
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }
}

if CommandLine.arguments.contains("--once") {
    let smc = SMC()
    guard let r = readBattery(smc: smc) else {
        print("No battery found")
        exit(1)
    }
    let sensors = smc.map(ThermalSensors.init)
    let thermals = smc.flatMap { smc in sensors.map { $0.read(smc) } }
    print(plainText(sections(r, peak: nil, thermals: thermals)))
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}

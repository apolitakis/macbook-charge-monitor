import AppKit

enum GraphRange: Int, CaseIterable {
    case tenMinutes, hour, day, week

    var title: String { ["10 Min", "1 Hour", "24 Hours", "7 Days"][rawValue] }
    var span: TimeInterval { [600, 3600, 86_400, 7 * 86_400][rawValue] }
    /// Spacing between time labels on the x axis.
    var tick: TimeInterval { [120, 600, 4 * 3600, 86_400][rawValue] }
    /// DateFormatter templates for the axis labels and the hover readout.
    var tickFormat: String { ["j:mm", "j:mm", "j", "EEE"][rawValue] }
    var hoverFormat: String { ["j:mm:ss", "j:mm:ss", "j:mm", "EEE j:mm"][rawValue] }
}

/// One line on a graph: which value of each History sample it plots, and how.
struct GraphSeries {
    var name: String
    var index: Int
    var color: NSColor
    var filled = false  // shade the area under the line
}

/// Everything that differs between the power, temperature and fan graphs.
struct GraphStyle {
    var series: [GraphSeries]
    var unit: String
    var decimals: Int
    /// The y axis always reaches at least this high, so a quiet stretch doesn't fill the plot.
    var minTop: Double
    /// Drawn instead of the first two series where they coincide (power: the battery is idle).
    var overlap: GraphSeries?

    // Series colors are the dataviz reference palette's categorical slots in fixed order, with
    // separate dark-mode steps. Violet (slot 7) marks the power graph's overlap.
    static let palette = [NSColor.adaptive(light: 0x2a78d6, dark: 0x3987e5),  // blue
                          NSColor.adaptive(light: 0xeb6834, dark: 0xd95926),  // orange
                          NSColor.adaptive(light: 0x1baf7a, dark: 0x199e70),  // aqua
                          NSColor.adaptive(light: 0xeda100, dark: 0xc98500)]  // yellow
    static let violet = NSColor.adaptive(light: 0x6250d6, dark: 0x9085e9)

    static let power = GraphStyle(
        series: [GraphSeries(name: "From charger", index: 0, color: palette[0], filled: true),
                 GraphSeries(name: "Mac using", index: 1, color: palette[1])],
        unit: "W", decimals: 1, minTop: 10,
        overlap: GraphSeries(name: "Both (battery idle)", index: 0, color: violet))

    static let temperature = GraphStyle(
        series: [GraphSeries(name: "CPU", index: 0, color: palette[0]),
                 GraphSeries(name: "GPU", index: 1, color: palette[1])],
        unit: "°C", decimals: 1, minTop: 60)

    /// Fan speeds start at index 2 of the thermals history, after the CPU and GPU temperatures.
    static func fans(named names: [String]) -> GraphStyle {
        GraphStyle(series: names.enumerated().map { GraphSeries(name: $1, index: 2 + $0, color: palette[$0 % palette.count]) },
                   unit: "rpm", decimals: 0, minTop: 3000)
    }

    func format(_ value: Double) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = decimals
        formatter.maximumFractionDigits = decimals
        return "\(formatter.string(from: value as NSNumber) ?? "\(value)") \(unit)"
    }
}

/// A pop-out graph of a History over time, shown as a submenu.
final class HistoryGraphView: NSView {
    /// A dashed reference line, such as the connected charger's rating.
    var reference: (value: Double, label: String)?

    private let history: History
    private let style: GraphStyle
    private let picker: NSSegmentedControl
    private let plotTop: CGFloat
    private var hoverX: CGFloat?

    /// Shared by every graph and remembered across launches.
    private static var range: GraphRange {
        get { GraphRange(rawValue: UserDefaults.standard.object(forKey: "GraphRange") as? Int ?? GraphRange.hour.rawValue) ?? .hour }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "GraphRange") }
    }

    init(history: History, style: GraphStyle) {
        self.history = history
        self.style = style
        let legendRows = style.series.count + (style.overlap == nil ? 0 : 1)
        plotTop = 64 + CGFloat(legendRows) * 20 + 8
        picker = NSSegmentedControl(labels: GraphRange.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 540, height: plotTop + 158 + 30))
        picker.controlSize = .small
        picker.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        picker.target = self
        picker.action = #selector(pickRange)
        picker.sizeToFit()
        picker.setFrameOrigin(NSPoint(x: 16, y: 12))
        addSubview(picker)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    @objc private func pickRange() {
        Self.range = GraphRange(rawValue: picker.selectedSegment) ?? .hour
        needsDisplay = true
    }

    override func viewWillDraw() {
        picker.selectedSegment = Self.range.rawValue
        super.viewWillDraw()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        hoverX = convert(event.locationInWindow, from: nil).x
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hoverX = nil
        needsDisplay = true
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let range = Self.range
        let now = Date().timeIntervalSince1970
        let start = now - range.span
        let plot = NSRect(x: 52, y: plotTop, width: bounds.width - 52 - 24, height: bounds.height - plotTop - 30)
        let series = style.series

        // Average the samples into one bin per 1.5 points of width; empty bins become gaps.
        // Bins span at least 3 seconds so a late timer tick doesn't break the line.
        let binCount = min(Int(plot.width / 1.5), Int(range.span / 3))
        let binSpan = range.span / Double(binCount)
        var sums = [[Double]](repeating: [Double](repeating: 0, count: binCount), count: series.count)
        var counts = sums
        var totals = [Double](repeating: 0, count: series.count), covered = totals
        var peaks = [Double](repeating: 0, count: series.count)
        for s in history.samples(since: start) {
            let lo = max(0, Int((s.time - start) / binSpan))
            let hi = min(binCount - 1, Int((s.time + s.duration - start) / binSpan - 0.001))
            guard lo <= hi else { continue }
            for (k, line) in series.enumerated() where line.index < s.values.count && s.values[line.index].isFinite {
                let value = s.values[line.index]
                for i in lo...hi {
                    sums[k][i] += value
                    counts[k][i] += 1
                }
                totals[k] += value * s.duration
                covered[k] += s.duration
                peaks[k] = max(peaks[k], value)
            }
        }
        let bins: [[Double?]] = series.indices.map { k in
            (0..<binCount).map { counts[k][$0] > 0 ? sums[k][$0] / counts[k][$0] : nil }
        }

        let top = (peaks + [reference?.value ?? 0, style.minTop]).max()! * 1.05
        let step = niceStep(top / 4)
        let yMax = step * (top / step).rounded(.up)
        func y(_ value: Double) -> CGFloat { plot.maxY - CGFloat(value / yMax) * plot.height }
        func x(_ bin: Int) -> CGFloat { plot.minX + (CGFloat(bin) + 0.5) * plot.width / CGFloat(binCount) }

        let small = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)

        // Grid and y-axis labels. Short units ride along on the axis; "rpm" would crowd it.
        let axisFormatter = NumberFormatter()
        axisFormatter.numberStyle = .decimal
        axisFormatter.maximumFractionDigits = 1
        let axisUnit = style.unit.count <= 2 ? " \(style.unit)" : ""
        for value in stride(from: 0, through: yMax + 0.001, by: step) {
            let gy = y(value).rounded() + 0.5
            hairline(from: NSPoint(x: plot.minX, y: gy), to: NSPoint(x: plot.maxX, y: gy), color: .separatorColor)
            text((axisFormatter.string(from: value as NSNumber) ?? "") + axisUnit, at: NSPoint(x: plot.minX - 8, y: gy),
                 font: small, color: .secondaryLabelColor, anchor: (1, 0.5))
        }

        // X-axis labels at round local times.
        let tickFormatter = DateFormatter()
        tickFormatter.setLocalizedDateFormatFromTemplate(range.tickFormat)
        let tz = TimeInterval(TimeZone.current.secondsFromGMT())
        var tick = ((start + tz) / range.tick).rounded(.up) * range.tick - tz
        while tick < now {
            let tx = (plot.minX + CGFloat((tick - start) / range.span) * plot.width).rounded() + 0.5
            if tx > plot.minX + 16 && tx < plot.maxX - 16 {
                hairline(from: NSPoint(x: tx, y: plot.minY), to: NSPoint(x: tx, y: plot.maxY), color: .separatorColor)
                text(tickFormatter.string(from: Date(timeIntervalSince1970: tick)), at: NSPoint(x: tx, y: plot.maxY + 6),
                     font: small, color: .secondaryLabelColor, anchor: (0.5, 0))
            }
            tick += range.tick
        }

        // Reference line, e.g. the charger's rating, for judging how close it's running to its limit.
        if let reference, reference.value > 0 {
            let ry = y(reference.value).rounded() + 0.5
            let dash = NSBezierPath()
            dash.move(to: NSPoint(x: plot.minX, y: ry))
            dash.line(to: NSPoint(x: plot.maxX, y: ry))
            dash.lineWidth = 1
            dash.setLineDash([4, 3], count: 2, phase: 0)
            NSColor.tertiaryLabelColor.setStroke()
            dash.stroke()
            text(reference.label, at: NSPoint(x: plot.maxX, y: ry - 2), font: small, color: .secondaryLabelColor, anchor: (1, 1))
        }

        // Where the first two lines would sit on top of each other (closer than their width),
        // styles with an overlap series draw one line in its color instead of one hiding the other.
        let overlaps: [Bool] = (0..<binCount).map { i in
            guard style.overlap != nil, series.count >= 2, let a = bins[0][i], let b = bins[1][i] else { return false }
            return abs(y(a) - y(b)) < 2
        }
        func shared(_ segment: Int) -> Bool { overlaps[segment] && overlaps[segment + 1] }

        /// Polylines through consecutive bins, split at gaps and at segments `keep` rejects
        /// (segment i joins bin i to bin i + 1).
        func runs(_ values: [Double?], keep: (Int) -> Bool = { _ in true }) -> [[NSPoint]] {
            var result: [[NSPoint]] = [], current: [NSPoint] = []
            for (i, value) in values.enumerated() {
                guard let value else {
                    if !current.isEmpty { result.append(current) }
                    current = []
                    continue
                }
                if !current.isEmpty && !keep(i - 1) {
                    result.append(current)
                    current = []
                }
                current.append(NSPoint(x: x(i), y: y(value)))
            }
            if !current.isEmpty { result.append(current) }
            return result
        }

        for (k, line) in series.enumerated() where line.filled {
            for run in runs(bins[k]) {
                let area = NSBezierPath()
                area.move(to: NSPoint(x: run[0].x, y: plot.maxY))
                run.forEach { area.line(to: $0) }
                area.line(to: NSPoint(x: run[run.count - 1].x, y: plot.maxY))
                area.close()
                line.color.withAlphaComponent(0.2).setFill()
                area.fill()
            }
        }
        for (k, line) in series.enumerated() {
            runs(bins[k], keep: { k > 1 || !shared($0) }).forEach { stroke($0, color: line.color) }
        }
        if let overlap = style.overlap {
            let middle: [Double?] = (0..<binCount).map { i in overlaps[i] ? (bins[0][i]! + bins[1][i]!) / 2 : nil }
            runs(middle, keep: shared).forEach { stroke($0, color: overlap.color) }
        }

        if bins.allSatisfy({ $0.allSatisfy { $0 == nil } }) {
            text("Collecting data…", at: NSPoint(x: plot.midX, y: plot.midY), font: .systemFont(ofSize: 12),
                 color: .secondaryLabelColor, anchor: (0.5, 0.5))
        }

        // Crosshair: snap to the bin under the pointer and mark each series.
        var hovered: (time: TimeInterval, bin: Int)?
        if let hx = hoverX, hx >= plot.minX, hx <= plot.maxX {
            let i = min(binCount - 1, max(0, Int((hx - plot.minX) / plot.width * CGFloat(binCount))))
            hovered = (start + (Double(i) + 0.5) * binSpan, i)
            let cx = x(i).rounded() + 0.5
            hairline(from: NSPoint(x: cx, y: plot.minY), to: NSPoint(x: cx, y: plot.maxY), color: .labelColor.withAlphaComponent(0.4))
            var dots = series.indices.compactMap { k in bins[k][i].map { ($0, series[k].color) } }
            if overlaps[i], let overlap = style.overlap {
                dots = [((bins[0][i]! + bins[1][i]!) / 2, overlap.color)] + dots.dropFirst(2)
            }
            for (value, color) in dots {
                let center = NSPoint(x: x(i), y: y(value))
                NSColor.windowBackgroundColor.setFill()
                NSBezierPath(ovalIn: NSRect(x: center.x - 6, y: center.y - 6, width: 12, height: 12)).fill()
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)).fill()
            }
        }

        // Legend: current (or hovered) value, then average and peak over the range.
        let columns: [CGFloat] = [bounds.width - 224, bounds.width - 124, bounds.width - 24]
        let header: String
        if let hovered {
            let f = DateFormatter()
            f.setLocalizedDateFormatFromTemplate(range.hoverFormat)
            header = f.string(from: Date(timeIntervalSince1970: hovered.time))
        } else {
            header = "Now"
        }
        for (title, column) in zip([header, "Average", "Peak"], columns) {
            text(title, at: NSPoint(x: column, y: 46), font: small, color: .secondaryLabelColor, anchor: (1, 0))
        }

        let body = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        var legend: [(line: GraphSeries, values: [Double?])] = series.enumerated().map { k, line in
            let latest = history.latest.flatMap { line.index < $0.values.count ? $0.values[line.index] : nil }
            let shown = hovered.map { bins[k][$0.bin] } ?? latest
            return (line, [shown.flatMap { $0.isFinite ? $0 : nil },
                           covered[k] > 0 ? totals[k] / covered[k] : nil, covered[k] > 0 ? peaks[k] : nil])
        }
        if let overlap = style.overlap { legend.append((overlap, [])) }
        for (row, entry) in legend.enumerated() {
            let rowY: CGFloat = 64 + CGFloat(row) * 20
            let swatch = NSRect(x: 18, y: rowY + 3, width: 14, height: 10)
            if entry.line.filled {
                entry.line.color.withAlphaComponent(0.2).setFill()
                swatch.fill()
            }
            entry.line.color.setFill()
            NSRect(x: swatch.minX, y: swatch.minY, width: swatch.width, height: 2).fill()
            text(entry.line.name, at: NSPoint(x: 40, y: rowY), font: .systemFont(ofSize: 12), color: .labelColor, anchor: (0, 0))
            for (value, column) in zip(entry.values, columns) {
                text(value.map(style.format) ?? "—", at: NSPoint(x: column, y: rowY), font: body, color: .labelColor, anchor: (1, 0))
            }
        }
    }

    private func stroke(_ points: [NSPoint], color: NSColor) {
        guard points.count > 1 else { return }
        let path = NSBezierPath()
        path.move(to: points[0])
        points.dropFirst().forEach { path.line(to: $0) }
        path.lineWidth = 2
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        color.setStroke()
        path.stroke()
    }

    private func hairline(from a: NSPoint, to b: NSPoint, color: NSColor) {
        let path = NSBezierPath()
        path.move(to: a)
        path.line(to: b)
        path.lineWidth = 1
        color.setStroke()
        path.stroke()
    }

    /// Draws text so that `anchor` (fractions of its width and height) lands on `point`.
    private func text(_ string: String, at point: NSPoint, font: NSFont, color: NSColor, anchor: (x: CGFloat, y: CGFloat)) {
        let s = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
        let size = s.size()
        s.draw(at: NSPoint(x: point.x - size.width * anchor.x, y: point.y - size.height * anchor.y))
    }

    /// A round axis step (1, 2, 2.5 or 5 × a power of ten) at least as big as `raw`.
    private func niceStep(_ raw: Double) -> Double {
        let magnitude = pow(10, floor(log10(raw)))
        for m in [1, 2, 2.5, 5] where m * magnitude >= raw { return m * magnitude }
        return 10 * magnitude
    }
}

extension NSColor {
    static func adaptive(light: Int, dark: Int) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(hex: dark) : NSColor(hex: light)
        }
    }

    convenience init(hex: Int) {
        self.init(srgbRed: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255,
                  blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }
}

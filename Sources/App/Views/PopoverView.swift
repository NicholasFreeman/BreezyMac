//
//  PopoverView.swift
//  BreezyMac — App
//
//  The status-bar popover: a compact mode switcher, toggleable live text
//  indicators, and two STACKED live charts sharing one synchronized time axis —
//  temperatures (°C) on top, fan speed (RPM) below. Deliberately not a single
//  dual-y-axis chart: two measures of different scale read as two charts.
//
//  Data comes from AppState.history (a rolling buffer that accrues while the UI
//  is visible); a fixed window keeps the point count — and render cost — trivial.
//
//  The charts are drawn with a plain `Canvas` rather than Swift Charts. Swift
//  Charts (macOS 26) was far more expensive per rebuild and pinned a CPU core via
//  a self-sizing layout loop; a fixed-size Canvas renders this tiny series at
//  ~0% CPU and cannot drive that loop.
//
//  Known, ACCEPTED residual: on macOS 26 SwiftUI's Observation machinery still
//  accrues ~1 registrar/sec while this view is on screen and re-renders on each
//  ~1 Hz telemetry tick — Canvas and Charts alike. It is a framework behavior,
//  not something this view controls, and it is harmless here: it runs ONLY while
//  the transient popover is actually open and is fully reclaimed when it closes
//  (StatusBarController tears the host down in `popoverDidClose`). It is NOT the
//  unbounded, 24/7 accumulation that caused the ~72 h UI slowdown — that is fixed
//  by the host teardown plus keeping the hidden control tick off @Published state
//  (see FanController). Verified on-device: ~130 registrars after ~2 min open,
//  back to ~0 on close.
//

import SwiftUI

/// Okabe–Ito colorblind-safe categorical palette. Each series has a FIXED color
/// keyed to its identity, so toggling one series never repaints the others.
enum PopoverPalette {
    static let cpu     = Color(red: 0.835, green: 0.369, blue: 0.0)   // vermillion
    static let gpu     = Color(red: 0.0,   green: 0.447, blue: 0.698) // blue
    static let battery = Color(red: 0.0,   green: 0.620, blue: 0.451) // bluish green

    private static let fanRamp: [Color] = [
        Color(red: 0.337, green: 0.706, blue: 0.914), // sky blue
        Color(red: 0.800, green: 0.475, blue: 0.655), // reddish purple
        Color(red: 0.902, green: 0.624, blue: 0.0),   // orange
    ]
    static func fan(_ index: Int) -> Color { fanRamp[index % fanRamp.count] }
}

struct PopoverView: View {
    @EnvironmentObject var state: AppState
    let onOpenConfiguration: () -> Void
    let onQuit: () -> Void

    /// Fixed rolling window shown on the charts (a few minutes keeps it legible
    /// and cheap to render).
    private let windowSeconds: TimeInterval = 5 * 60

    var body: some View {
        VStack(alignment: .center, spacing: 12) {
            header
            modePicker
            if anyIndicatorOn { indicatorRow }
            LiveCharts(samples: windowed,
                       settings: state.popoverSettings,
                       fans: state.telemetry.fans,
                       window: windowSeconds)
            Divider()
            footer
        }
        .padding(14)
        // Fixed width, height-only fit. Do NOT restore a both-axis `.fixedSize()`
        // here (it was the cause of a severe CPU/energy regression): with the
        // hosting controller's `.preferredContentSize` sizing and an animated
        // popover, auto-measuring the WIDTH never converges. SwiftUI measures an
        // ideal width → sets `preferredContentSize` → the popover animates its
        // frame to it → the `.segmented` mode Picker reports a *different* ideal
        // width for the new proposal → `preferredContentSize` changes again →
        // animate → repeat, every display frame (~60–120 Hz). That pinned a core
        // continuously (the slow popover open + the "idle" energy drain). Pinning
        // the width removes the oscillating axis; the height still hugs the content
        // (`.fixedSize(vertical:)`), so the popover is neither off-screen nor
        // gapped. 360pt fits the widest localized mode row (pt-BR/de/fr).
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Header

    private var header: some View {
        HStack {
            Text("BreezyMac").font(.headline)
            Spacer()
            Image(systemName: state.powerSource == .ac ? "bolt.fill" : "battery.100")
                .foregroundStyle(.secondary)
                .help(state.powerSource.displayName)
        }
    }

    private var modePicker: some View {
        Picker("", selection: $state.mode) {
            ForEach(OperatingMode.allCases, id: \.self) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    // MARK: Indicators

    private var anyIndicatorOn: Bool {
        let s = state.popoverSettings
        return s.showCPUIndicator || s.showGPUIndicator || s.showFanIndicator
    }

    private var indicatorRow: some View {
        let s = state.popoverSettings
        let t = state.telemetry
        return HStack(spacing: 16) {
            if s.showCPUIndicator {
                tempIndicator(String(localized: "sensor.cpu", defaultValue: "CPU"), t.cpuTemp)
            }
            if s.showGPUIndicator {
                tempIndicator(String(localized: "sensor.gpu", defaultValue: "GPU"), t.gpuTemp)
            }
            if s.showFanIndicator, let fan = t.fans.first {
                HStack(spacing: 4) {
                    Image(systemName: "fanblades").foregroundStyle(.secondary)
                    Text("\(fan.actualRPM)").monospacedDigit()
                    Text("RPM").foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
    }

    private func tempIndicator(_ label: String, _ value: Double?) -> some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(.secondary)
            if let v = value {
                Text(String(format: "%.0f°", v)).monospacedDigit()
                    .foregroundStyle(Theme.temperatureColor(v))
            } else {
                Text("—").foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Button(String(localized: "menu.openConfiguration", defaultValue: "Open Configuration…")) {
                onOpenConfiguration()
            }
            Spacer()
            Button(String(localized: "menu.quit", defaultValue: "Quit BreezyMac")) {
                onQuit()
            }
        }
        .font(.callout)
    }

    // MARK: Windowing

    /// The tail of history within the fixed display window.
    private var windowed: [TelemetrySample] {
        guard let last = state.history.last else { return [] }
        let cutoff = last.time.addingTimeInterval(-windowSeconds)
        return state.history.filter { $0.time >= cutoff }
    }
}

// MARK: - Charts

/// One line to draw: a stable identity, a fixed color, and its (time, value)
/// points in chronological order.
private struct LineSeries: Identifiable {
    let id: String
    let color: Color
    let points: [(date: Date, value: Double)]
}

/// The two stacked charts. Both use the same x-scale domain, so the time axis is
/// synchronized; only the lower chart draws x-axis labels (they read as shared).
private struct LiveCharts: View {
    let samples: [TelemetrySample]
    let settings: PopoverSettings
    let fans: [FanReading]
    let window: TimeInterval

    var body: some View {
        VStack(spacing: 6) {
            if showTempChart {
                MiniLineChart(series: tempSeries,
                              xDomain: xDomain,
                              yDomain: tempYDomain,
                              yTicks: tempYTicks,
                              yLabel: { "\(Int($0))°" },
                              xTicks: [],
                              xLabel: { _ in "" },
                              height: 118)
                    .overlay { if !hasData(tempSeries) { placeholder } }
            }
            if settings.showFans {
                MiniLineChart(series: fanSeries,
                              xDomain: xDomain,
                              yDomain: fanYDomain,
                              yTicks: fanYTicks,
                              yLabel: { $0 >= 1000 ? String(format: "%.0fk", $0 / 1000)
                                                   : String(format: "%.0f", $0) },
                              xTicks: xTicks,
                              xLabel: xAxisLabel,
                              height: 108)
                    .overlay { if !hasData(fanSeries) { placeholder } }
            }
        }
    }

    private func hasData(_ series: [LineSeries]) -> Bool {
        series.contains { !$0.points.isEmpty }
    }

    /// The upper chart is shown only when at least one temperature line is on.
    private var showTempChart: Bool {
        settings.showCPUTemp || settings.showGPUTemp || settings.showBatteryTemp
    }

    // Localized series names (also legend keys).
    private var cpuName: String { String(localized: "sensor.cpu", defaultValue: "CPU") }
    private var gpuName: String { String(localized: "sensor.gpu", defaultValue: "GPU") }
    private var batteryName: String { String(localized: "sensor.battery", defaultValue: "Battery") }
    private func fanName(_ i: Int) -> String {
        String(localized: "popover.fan", defaultValue: "Fan \(i + 1)")
    }

    // MARK: Shared time axis

    /// The right edge of both charts — "now". Discrete (last sample time) so the
    /// axis steps with each refresh rather than sliding continuously.
    private var axisEnd: Date { samples.last?.time ?? Date() }

    private var xDomain: ClosedRange<Date> {
        axisEnd.addingTimeInterval(-window)...axisEnd
    }

    /// Fixed tick positions at one-minute steps back from `axisEnd`. Because both
    /// the domain and these ticks are anchored to `axisEnd`, the labels stay put
    /// ("now" at the right, "5m" at the left) while the data scrolls underneath.
    private var xTicks: [Date] {
        stride(from: 0.0, through: window, by: 60).map { axisEnd.addingTimeInterval(-$0) }
    }

    private func xAxisLabel(_ d: Date) -> String {
        let m = Int((axisEnd.timeIntervalSince(d) / 60).rounded())
        return m == 0 ? String(localized: "popover.now", defaultValue: "now") : "\(m)m"
    }

    // MARK: Temperatures

    private var tempSeries: [LineSeries] {
        var out: [LineSeries] = []
        if settings.showCPUTemp {
            out.append(LineSeries(id: cpuName, color: PopoverPalette.cpu,
                                  points: samples.compactMap { s in s.cpuTemp.map { (date: s.time, value: $0) } }))
        }
        if settings.showGPUTemp {
            out.append(LineSeries(id: gpuName, color: PopoverPalette.gpu,
                                  points: samples.compactMap { s in s.gpuTemp.map { (date: s.time, value: $0) } }))
        }
        if settings.showBatteryTemp {
            out.append(LineSeries(id: batteryName, color: PopoverPalette.battery,
                                  points: samples.compactMap { s in s.batteryTemp.map { (date: s.time, value: $0) } }))
        }
        return out
    }

    private var tempYDomain: ClosedRange<Double> {
        let maxV = tempSeries.flatMap { $0.points.map { $0.value } }.max() ?? 80
        let top = min(110, max(80, (maxV / 5).rounded(.up) * 5 + 5))
        return 20...top
    }

    private var tempYTicks: [Double] { niceTicks(20, tempYDomain.upperBound, 4) }

    // MARK: Fans

    private var fanCount: Int { max(fans.count, samples.last?.fanRPMs.count ?? 0) }

    private var fanSeries: [LineSeries] {
        guard settings.showFans else { return [] }
        var out: [LineSeries] = []
        for i in 0..<fanCount {
            out.append(LineSeries(id: fanName(i), color: PopoverPalette.fan(i),
                                  points: samples.compactMap { s in
                                      i < s.fanRPMs.count ? (date: s.time, value: Double(s.fanRPMs[i])) : nil
                                  }))
        }
        return out
    }

    private var fanYDomain: ClosedRange<Double> {
        let boundMax = Double(fans.map(\.maxRPM).max() ?? 0)
        let observed = fanSeries.flatMap { $0.points.map { $0.value } }.max() ?? 0
        let top = max(boundMax, observed, 1000)
        return 0...(top * 1.05)
    }

    private var fanYTicks: [Double] { niceTicks(0, fanYDomain.upperBound, 4) }

    private var placeholder: some View {
        Text(String(localized: "popover.collecting", defaultValue: "Collecting data…"))
            .font(.caption).foregroundStyle(.secondary)
    }
}

// MARK: - Canvas line chart

/// A minimal multi-series line chart drawn in a `Canvas`: top legend, left y
/// labels/gridlines, optional bottom x labels. No Swift Charts, no Observation.
private struct MiniLineChart: View {
    let series: [LineSeries]
    let xDomain: ClosedRange<Date>
    let yDomain: ClosedRange<Double>
    let yTicks: [Double]
    let yLabel: (Double) -> String
    let xTicks: [Date]            // empty => no x-axis label row
    let xLabel: (Date) -> String
    let height: CGFloat

    private let leftPad: CGFloat = 30
    private let rightPad: CGFloat = 6
    private let topPad: CGFloat = 4
    private var bottomPad: CGFloat { xTicks.isEmpty ? 4 : 16 }

    private let gridColor = Color(nsColor: .separatorColor)
    private let labelColor = Color(nsColor: .secondaryLabelColor)

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            legend
            canvas.frame(height: height)
        }
    }

    private var legend: some View {
        HStack(spacing: 10) {
            ForEach(series) { s in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 1).fill(s.color).frame(width: 10, height: 3)
                    Text(s.id).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var canvas: some View {
        Canvas { ctx, size in
            let plot = CGRect(x: leftPad, y: topPad,
                              width: max(0, size.width - leftPad - rightPad),
                              height: max(0, size.height - topPad - bottomPad))
            guard plot.width > 1, plot.height > 1 else { return }

            let x0 = xDomain.lowerBound.timeIntervalSinceReferenceDate
            let xSpan = max(0.001, xDomain.upperBound.timeIntervalSinceReferenceDate - x0)
            let y0 = yDomain.lowerBound
            let ySpan = max(0.001, yDomain.upperBound - y0)

            func px(_ d: Date) -> CGFloat {
                plot.minX + CGFloat((d.timeIntervalSinceReferenceDate - x0) / xSpan) * plot.width
            }
            func py(_ v: Double) -> CGFloat {
                plot.maxY - CGFloat((v - y0) / ySpan) * plot.height
            }

            // Y gridlines + leading labels.
            for t in yTicks where t >= y0 && t <= yDomain.upperBound {
                let y = py(t)
                var line = Path()
                line.move(to: CGPoint(x: plot.minX, y: y))
                line.addLine(to: CGPoint(x: plot.maxX, y: y))
                ctx.stroke(line, with: .color(gridColor), lineWidth: 0.5)
                var text = ctx.resolve(Text(yLabel(t)).font(.system(size: 9)))
                text.shading = .color(labelColor)
                ctx.draw(text, at: CGPoint(x: plot.minX - 4, y: y), anchor: .trailing)
            }

            // X gridlines + bottom labels (lower chart only).
            for t in xTicks where t >= xDomain.lowerBound && t <= xDomain.upperBound {
                let x = px(t)
                var line = Path()
                line.move(to: CGPoint(x: x, y: plot.minY))
                line.addLine(to: CGPoint(x: x, y: plot.maxY))
                ctx.stroke(line, with: .color(gridColor.opacity(0.6)), lineWidth: 0.5)
                var text = ctx.resolve(Text(xLabel(t)).font(.system(size: 9)))
                text.shading = .color(labelColor)
                ctx.draw(text, at: CGPoint(x: x, y: plot.maxY + 3), anchor: .top)
            }

            // Series polylines.
            for s in series where !s.points.isEmpty {
                var path = Path()
                var started = false
                for p in s.points {
                    let pt = CGPoint(x: px(p.date), y: py(p.value))
                    if started { path.addLine(to: pt) } else { path.move(to: pt); started = true }
                }
                ctx.stroke(path, with: .color(s.color),
                           style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

// MARK: - Axis helpers

/// "Nice" evenly-spaced tick values (1/2/5 × 10ⁿ) spanning [lo, hi], aiming for
/// roughly `count` ticks — used for the y gridlines/labels.
private func niceTicks(_ lo: Double, _ hi: Double, _ count: Int) -> [Double] {
    guard hi > lo, count > 1 else { return [lo] }
    let raw = (hi - lo) / Double(count - 1)
    let mag = pow(10, floor(log10(raw)))
    let norm = raw / mag
    let step = (norm < 1.5 ? 1.0 : norm < 3 ? 2.0 : norm < 7 ? 5.0 : 10.0) * mag
    var ticks: [Double] = []
    var v = (lo / step).rounded(.down) * step
    if v < lo { v += step }
    while v <= hi + step * 0.0001 {
        ticks.append(v)
        v += step
    }
    return ticks
}

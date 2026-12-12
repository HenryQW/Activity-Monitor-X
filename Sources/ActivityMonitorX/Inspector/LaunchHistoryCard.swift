import AMXCore
import Charts
import SwiftUI

/// The app's process runs in the range (or span) as bars, one lane per process name for the 5 first names; a running
/// process's bar ends at the range's end, and runs of a lane that overlap share one bar. Show More lists the starts and
/// quits, newest first, 100 more a click. A click on a bar or a row selects its time on the chart.
struct LaunchHistoryCard: View {
    @Environment(HistoryModel.self) private var history
    @Environment(Selection.self) private var selection
    let app: AppKey
    let processes: [ProcessRank]
    let color: Color
    /// Rows a Show More click adds: a grouped Form lays out every row it holds (1.4 s at 980 rows).
    static let page = 100
    /// The app whose list is shown, and its row count; another app starts with the bars only.
    private let _shown = State<(key: String, count: Int)?>(initialValue: nil)
    /// The run under the pointer, and the pointer's place in the chart.
    private let _hover = State<(run: Run, point: CGPoint)?>(initialValue: nil)

    struct Run: Equatable {
        let name: String
        let start: Double
        let end: Double
        /// The runs this bar holds.
        var count = 1
    }

    var body: some View {
        let from = history.span?.lowerBound ?? history.start, to = history.span?.upperBound ?? history.end
        let lanes = AppRank.byName(processes).prefix(5).map { $0[0].name }
        let runs = Self.runs(processes, lanes: Set(lanes), from: from, to: to, bucket: history.loadedBucket)
        let launches = history.launches(of: app)
        let format = history.range.timeFormat
        CardSection("Launch History", summary: Text("^[\(runs.reduce(0) { $0 + $1.count }) run](inflect: true)")) {
            Chart {
                // Each lane's name above its bars, so the bars keep the pane's full width.
                ForEach(lanes, id: \.self) { name in
                    RuleMark(y: .value("Process", name))
                        .foregroundStyle(.clear)
                        .annotation(position: .top, alignment: .leading, spacing: Layout.gap) {
                            Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .accessibilityHidden(true)
                }
                ForEach(runs.indices, id: \.self) { i in
                    BarMark(xStart: .value("Start", Date(seconds: runs[i].start)), xEnd: .value("End", Date(seconds: runs[i].end)),
                            y: .value("Process", runs[i].name), height: .fixed(8))
                        .foregroundStyle(color)
                        .accessibilityLabel(runs[i].name)
                        .accessibilityValue(span(runs[i], format))
                }
            }
            .chartXScale(domain: Date(seconds: from)...Date(seconds: to))
            .chartYScale(domain: lanes)
            .chartXAxis {
                let (unit, count) = InspectorView.xStride(seconds: to - from)
                AxisMarks(values: .stride(by: unit, count: count)) { _ in
                    AxisGridLine()
                    AxisTick()
                    AxisValueLabel(format: AppTime.axisFormat(seconds: to - from))
                }
            }
            .chartYAxis(.hidden)
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            guard case .active(let location) = phase, let run = run(at: location, in: proxy, geo: geo, runs: runs) else {
                                _hover.wrappedValue = nil
                                return
                            }
                            // Set once per run: a rebuild per mouse move is not needed.
                            if _hover.wrappedValue?.run != run { _hover.wrappedValue = (run, location) }
                        }
                        .onTapGesture { location in
                            if let run = run(at: location, in: proxy, geo: geo, runs: runs) { select(run) }
                        }
                    // One accessibility button per bar: a click is not the only way to select a run.
                    if let plot = proxy.plotFrame.map({ geo[$0] }) {
                        ForEach(runs.indices, id: \.self) { i in
                            let run = runs[i]
                            if let x0 = proxy.position(forX: Date(seconds: run.start)), let x1 = proxy.position(forX: Date(seconds: run.end)),
                               let y = proxy.position(forY: run.name) {
                                Color.clear.frame(width: max(x1 - x0, 1), height: 8)
                                    .position(x: plot.minX + (x0 + x1) / 2, y: plot.minY + y)
                                    .accessibilityElement()
                                    .accessibilityLabel("Select \(run.name) \(run.count > 1 ? "runs" : "run")")
                                    .accessibilityValue(span(run, format))
                                    .accessibilityAddTraits(.isButton)
                                    .accessibilityAction { select(run) }
                            }
                        }
                    }
                }
            }
            .frame(height: CGFloat(lanes.count) * 36 + 24)
            .previewBeside(_hover.wrappedValue?.point) {
                if let run = _hover.wrappedValue?.run { card(run, format) }
            }
            .help("Each bar is one run of a process, or the runs that overlap. Click a bar to select its time on the chart.")
            if launches.isEmpty {
                Text("No process started or quit in this range").foregroundStyle(.secondary)
            } else {
                let shown = _shown.wrappedValue.flatMap { $0.key == app.key ? $0.count : nil } ?? 0
                LaunchRows(launches: launches.prefix(shown), format: format)
                if shown < launches.count {
                    let left = launches.count - shown, more = min(Self.page, left)
                    Button("Show \(more.formatted()) More (\(left.formatted()) left)") { _shown.wrappedValue = (app.key, shown + more) }
                        .buttonStyle(.link)
                        .help("Show the next \(more.formatted()) process starts and quits, newest first")
                }
            }
        }
    }

    /// Each process of a lane from its start (or `from`) to its last record, or to `to` while it runs; at least one chart
    /// bucket wide, so a short run shows. Runs of a lane that overlap or touch share one bar, so a lane has at most one
    /// bar a bucket.
    static func runs(_ processes: [ProcessRank], lanes: Set<String>, from: Double, to: Double, bucket: Double) -> [Run] {
        let runs = processes.filter { lanes.contains($0.name) }.map { p in
            let start = min(max(p.startTime, from), to)
            let end = max(p.exited ? min(p.lastSeen, to) : to, start)
            return Run(name: p.name, start: start, end: min(to, max(end, start + bucket)))
        }
        var merged: [Run] = [], last: [String: Int] = [:]
        for run in runs.sorted(by: { $0.start < $1.start }) {
            if let i = last[run.name], run.start <= merged[i].end {
                merged[i] = Run(name: run.name, start: merged[i].start, end: max(merged[i].end, run.end), count: merged[i].count + 1)
            } else {
                last[run.name] = merged.count
                merged.append(run)
            }
        }
        return merged
    }

    /// The newest run under the point.
    private func run(at location: CGPoint, in proxy: ChartProxy, geo: GeometryProxy, runs: [Run]) -> Run? {
        guard let plot = proxy.plotFrame.map({ geo[$0] }),
              let date = proxy.value(atX: location.x - plot.minX, as: Date.self),
              let name = proxy.value(atY: location.y - plot.minY, as: String.self) else { return nil }
        let t = date.timeIntervalSince1970
        return runs.last { $0.name == name && $0.start <= t && t <= $0.end }
    }

    private func span(_ run: Run, _ format: Date.FormatStyle) -> String {
        "\(Self.runCount(run))\(Date(seconds: run.start).formatted(format)) to \(Date(seconds: run.end).formatted(format)), \(Self.length(run))"
    }

    /// "12 runs, " for a bar that holds more than one run.
    private static func runCount(_ run: Run) -> String {
        run.count > 1 ? "\(run.count.formatted()) runs, " : ""
    }

    private static func length(_ run: Run) -> String {
        Duration.seconds(run.end - run.start).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
    }

    private func card(_ run: Run, _ format: Date.FormatStyle) -> some View {
        PreviewCard(size: .compact, title: run.name, top: Self.runCount(run) + Self.length(run),
                    sections: [.init(rows: [.init(label: "Start", value: Date(seconds: run.start).formatted(format)),
                                            .init(label: "End", value: Date(seconds: run.end).formatted(format))])])
    }

    private func select(_ run: Run) {
        history.span = run.start...run.end
        selection.showChart = true
    }

}

/// Launch History's start and quit rows, newest first; a click on a row selects its time on the chart.
struct LaunchRows: View {
    @Environment(HistoryModel.self) private var history
    @Environment(Selection.self) private var selection
    let launches: ArraySlice<LaunchEvent>
    let format: Date.FormatStyle

    var body: some View {
        ForEach(launches) { event in
            Button {
                history.selectTime(around: event.ts)
                selection.showChart = true
            } label: {
                LabeledContent("\(event.isQuit ? "Quit" : "Started") \(event.name) (\(String(event.pid)))",
                               value: Date(timeIntervalSince1970: event.ts).formatted(format))
                    .monospacedDigit()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Select this time on the chart")
        }
    }
}

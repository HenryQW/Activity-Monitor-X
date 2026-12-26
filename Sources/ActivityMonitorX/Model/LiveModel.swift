import AMXCore
import Foundation
import Observation
import os

@Observable @MainActor
final class LiveModel {
    private(set) var stacked: [SeriesPoint] = []
    private(set) var ranking: [AppRank] = []
    private(set) var sparklines: [AppKey: [Double]] = [:]
    private(set) var state: LoadState = .loading
    /// While polls fail after Live had data: the time of the last snapshot, whose data stays on screen. Without data the
    /// outage is `.failed`.
    private(set) var lostAt: Double?

    private static let log = Logger(subsystem: AMX.bundleID, category: "live")
    private let history: HistoryModel
    private let selection: Selection
    let client: DaemonClient
    /// This visit's tracks, from its snapshots and the raw history before them.
    private var live = LiveTracks(metric: .cpu)
    /// The time before which the backfill holds 1-minute averages (D103).
    private(set) var minutesBefore: Double?
    /// `live` scoped to the group, as last built.
    private var tracks: [ProcessTrack] = []
    /// Indices of `tracks` the quiet filter moved into Other.
    private var hidden: Set<Int> = []
    /// The last hovered bucket's Other breakdown; cleared with each rebuild.
    @ObservationIgnored private var otherCache: OtherCache?
    private(set) var end = 0.0
    /// Start of recorded time in the 5 min window: averages cover it only; the chart keeps the full 5 min.
    private var start = 0.0
    /// The `end` of the last ranking: the table gets a new one every 6 s, the chart every `step`.
    private var rankedAt = -Double.infinity
    private var generation = 0
    private var failures = 0
    /// The `run()` that owns the data; nil when Live is paused or the window is closed. A reply belongs to the visit that
    /// asked for it: one that lands later would leave a gap in the next visit's data.
    @ObservationIgnored private var visit: UUID?
    /// Internal so a test can hold a reply, and poll without a window.
    @ObservationIgnored var fetch: @MainActor () async throws -> LiveSnapshot?
    @ObservationIgnored var windowShown: @MainActor () -> Bool = { MainWindowRef.windowShown }

    init(history: HistoryModel, selection: Selection, client: DaemonClient = DaemonClient()) {
        self.history = history
        self.selection = selection
        self.client = client
        fetch = { try await client.live() }
    }

    /// Seconds between two draws. The fetches stay at 1 s: the helper keeps only its latest snapshot, which covers 1 s, and
    /// the averages and peaks need each one.
    static let step = 2.0

    /// Runs while the range is Live and a window is open; polls once a second while a window shows on screen and the screen
    /// shows app data or Energy's app inspector (a System screen reads its own data and must not wake amxd every second). Each
    /// visit to Live, and each return to the screen, starts afresh, so the backfill covers the time away.
    func run() async {
        let visit = UUID()
        self.visit = visit
        while history.range == .live && !Task.isCancelled {
            let appData = !selection.isSystem || selection.sidebar == .energy && selection.inspectorShown && selection.app != nil
            let polling = appData && windowShown()
            if polling {
                await poll()
            } else if live.latest != nil || live.metric != history.metric || state != .loading || lostAt != nil {
                live = LiveTracks(metric: history.metric)
                (state, lostAt) = (.loading, nil)
            }
            // Off the screen, the return to it polls within 1 s.
            try? await Task.sleep(for: .seconds(1))
        }
        // A later visit starts from its own data, not this visit's. A visit that started while this one finished its last
        // poll owns the data now.
        guard visit == self.visit else { return }
        self.visit = nil
        live = LiveTracks(metric: history.metric)
        (state, lostAt) = (.loading, nil)
        // A build in flight does not land either.
        (generation, rankedAt) = (generation + 1, -.infinity)
        // Still Live: the window closed, and nothing fades from what was drawn.
        guard history.range == .live else { return }
        (tracks, hidden, otherCache) = ([], [], nil)
        (stacked, ranking, sparklines) = ([], [], [:])
    }

    /// Hides data of the old metric or filter and rebuilds at once; a new metric first loads its backfill.
    func settingsChanged() {
        state = .loading
        rankedAt = -.infinity
        Task {
            if live.metric != history.metric { await loadBackfill() }
            await rebuild()
        }
    }

    /// Without the history database Live still works; it then opens with only its own snapshots. After 5 min in Live
    /// the raw history ends before the window, so it is not read.
    private func loadBackfill() async {
        guard let first = live.start, let latest = live.latest else { return }
        let metric = history.metric
        let raw = latest + 1 - 300 >= first ? nil
            : try? await history.rawTracks(metric: metric, from: first - HistoryRange.hour.seconds, to: first)
        // A metric change or a new visit during the read loads its own backfill.
        guard metric == history.metric, first == live.start, let latest = live.latest else { return }
        live.reset(metric: metric, raw: raw?.tracks ?? [], from: latest + 1 - 300)
        minutesBefore = raw?.minutesBefore
    }

    /// Fetches a snapshot now instead of waiting for the next tick (after a Quit).
    func refresh() async { await poll(drawNow: true) }

    private func poll(drawNow: Bool = false) async {
        guard let visit else { return }
        do {
            guard let snapshot = try await fetch(), visit == self.visit else { return }
            Self.log.debug("live poll: \(snapshot.processes.count) processes")
            (failures, lostAt) = (0, nil)
            await take(snapshot, drawNow: drawNow)
        } catch {
            guard visit == self.visit else { return }
            // One missed poll keeps the last data; a lasting outage says so over the last data, or shows the error without it.
            failures += 1
            if failures == 3 { Self.log.error("live poll: \(error.localizedDescription, privacy: .public)") }
            if failures >= 3 {
                if live.latest == nil { state = .failed(error.localizedDescription) } else if lostAt == nil { lostAt = live.latest }
            }
        }
    }

    func take(_ snapshot: LiveSnapshot, drawNow: Bool = false) async {
        // The daemon repeats its latest snapshot for up to 3 s.
        guard snapshot.ts > (live.latest ?? -.infinity) else {
            if drawNow { await rebuild() }
            return
        }
        let (visit, first) = (visit, live.latest == nil)
        if first { live = LiveTracks(metric: history.metric) }
        live.append(snapshot)
        live.trim(before: snapshot.ts + 1 - 300)
        if first { await loadBackfill() }
        guard visit == self.visit else { return }
        // Half a second less than the step: the snapshots come a little off the second.
        guard drawNow || state != .ready || snapshot.ts + 1 - end >= Self.step - 0.5 else { return }
        await rebuild()
    }

    /// Builds off the main actor; a newer rebuild supersedes an older one still running. Waits while a new metric's
    /// backfill loads.
    private func rebuild() async {
        guard let last = live.latest, live.metric == history.metric else { return }
        generation += 1
        let end = last + 1
        let withRanking = end - rankedAt >= 5
        let (generation, all, metric, scope, hideQuiet, always) =
            (generation, live.tracks, live.metric, history.scope, history.hidesQuiet, Set(history.appColors.keys))
        let built = await Task.detached {
            let tracks = scope.map { GroupScores.members(all, of: $0) } ?? all
            let from = AppSeries.recordedStart(all, from: end - 300)
            let hidden = hideQuiet ? QuietFilter.hidden(tracks, metric: metric, from: from, to: end) : []
            return (tracks: tracks, hidden: hidden, start: from,
                    stacked: AppSeries.stacked(tracks, from: end - 300, to: end, bucket: 1, always: always, otherOnly: hidden),
                    ranking: withRanking ? AppSeries.ranking(tracks, from: from, to: end, bucket: 1, excluding: hidden, exitedBefore: last) : [],
                    sparklines: withRanking ? AppSeries.sparklines(tracks, from: from, to: end, excluding: hidden) : [:])
        }.value
        guard generation == self.generation else { return }
        (self.end, start, tracks, hidden, stacked) = (end, built.start, built.tracks, built.hidden, built.stacked)
        otherCache = nil
        if withRanking { (rankedAt, ranking, sparklines) = (end, built.ranking, built.sparklines) }
        state = .ready
    }

    /// One app's rank for the last 5 min, unfiltered (see `HistoryModel.rank(of:)`).
    func rank(of app: AppKey) -> AppRank? {
        AppSeries.ranking(tracks.filter { $0.app.key == app.key }, from: start, to: end, bucket: 1,
                          exitedBefore: end - 1).first
    }

    /// The hover bubble's largest processes inside Other, for the 1 s bucket that starts at `bucket`.
    func otherProcesses(bucket: Double, named: Set<AppKey>) -> [(name: String, value: Double)] {
        if let cache = otherCache, cache.bucket == bucket, cache.named == named { return cache.rows }
        let rows = AppSeries.otherProcesses(tracks, named: named, otherOnly: hidden, from: bucket, to: min(bucket + 1, end))
        otherCache = OtherCache(bucket: bucket, named: named, rows: rows)
        return rows
    }

    /// One app's single series for the last 5 min.
    func series(of app: AppKey) -> [SeriesPoint] {
        AppSeries.stacked(tracks.filter { $0.app.key == app.key }, from: end - 300, to: end, bucket: 1)
    }
}

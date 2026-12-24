import Charts
import PitWallShared
import SwiftUI

/// Compact picker popover listing each standalone graph window option.
@MainActor
public struct GraphPickerPopoverView: View {
    private let session: SessionSummary?
    private let isLive: Bool
    private let onSelect: (RaceGraphKind) -> Void

    public init(session: SessionSummary? = nil, isLive: Bool = false, onSelect: @escaping (RaceGraphKind) -> Void) {
        self.session = session
        self.isLive = isLive
        self.onSelect = onSelect
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("OPEN GRAPH")
                .font(.race(9.5))
                .tracking(0.8)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 2)

            ForEach(RaceGraphKind.available(for: session, isLive: isLive)) { kind in
                Button {
                    onSelect(kind)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: kind.symbolName)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(PitWallPalette.replayBlue)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(kind.title)
                                .font(.race(13))
                                .foregroundStyle(.primary)
                            Text(subtitle(for: kind))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
            }
        }
        .padding(10)
        .frame(width: 256)
    }

    private func subtitle(for kind: RaceGraphKind) -> String {
        switch kind {
        case .circleOfDoom: "Auto pit-window rejoin radar"
        case .raceTrace: "Cumulative gap vs pace or driver"
        case .positions: "Lap-by-lap race order"
        case .strategy: "Stint bars & tyre lap pace"
        case .telemetry: "Live speed, throttle & brake"
        }
    }
}

/// Standalone, tightly padded, freely resizable visionOS graph window for a single `RaceGraphKind`.
@MainActor
public struct RaceGraphWindowView<Store: TelemetryStore>: View {
    private let store: Store
    private let kind: RaceGraphKind

    @Environment(\.dismissWindow) private var dismissWindow
    @State private var traceBaseline: RaceTraceBaseline = .referencePace
    @State private var selectedChartDrivers: Set<Int> = []
    @State private var hasInitializedChartDrivers: Bool = false
    @State private var lastSessionKey: Int?
    @State private var compareDriverNumber: Int?
    @State private var telemetryWindowSeconds: TimeInterval = 45.0
    @State private var hidePaceOutliers: Bool = true
    @State private var strategySubMode: TyreStrategySubMode = .stints

    public init(store: Store, kind: RaceGraphKind) {
        self.store = store
        self.kind = kind
    }

    private var orderedDrivers: [DriverInfo] {
        let positions = store.timingSnapshot.positions
        if positions.isEmpty {
            return store.drivers.sorted { $0.driverNumber < $1.driverNumber }
        }
        var seen = Set<Int>()
        var result: [DriverInfo] = []
        for entry in positions.sorted(by: { $0.position < $1.position }) {
            if let driver = store.driver(for: entry.driverNumber), seen.insert(driver.driverNumber).inserted {
                result.append(driver)
            }
        }
        for driver in store.drivers.sorted(by: { $0.driverNumber < $1.driverNumber }) {
            if seen.insert(driver.driverNumber).inserted {
                result.append(driver)
            }
        }
        return result
    }

    private var focusDriverNumber: Int? {
        store.selectedDriverNumber
            ?? store.timingSnapshot.positions.first?.driverNumber
            ?? store.drivers.first?.driverNumber
    }

    private var activeCompareDriverNumber: Int? {
        if let compareDriverNumber, compareDriverNumber != focusDriverNumber, store.driver(for: compareDriverNumber) != nil {
            return compareDriverNumber
        }
        return orderedDrivers.first(where: { $0.driverNumber != focusDriverNumber })?.driverNumber
    }

    public static func minimumSize(for kind: RaceGraphKind) -> CGSize {
        switch kind {
        case .circleOfDoom: CGSize(width: 240, height: 240)
        case .raceTrace: CGSize(width: 300, height: 190)
        case .positions: CGSize(width: 280, height: 190)
        case .strategy: CGSize(width: 290, height: 210)
        case .telemetry: CGSize(width: 300, height: 220)
        }
    }

    public static func defaultSize(for kind: RaceGraphKind) -> CGSize {
        switch kind {
        case .circleOfDoom: CGSize(width: 360, height: 360)
        case .raceTrace: CGSize(width: 600, height: 320)
        case .positions: CGSize(width: 520, height: 320)
        case .strategy: CGSize(width: 560, height: 390)
        case .telemetry: CGSize(width: 560, height: 340)
        }
    }

    public var body: some View {
        if RaceGraphKind.available(for: store.selectedSession, isLive: store.syncClock.playbackMode.isLive).contains(kind) {
            graphContent
        } else {
            Color.clear.onAppear {
                dismissWindow(id: PitWallConstants.graphsWindowID, value: kind)
            }
        }
    }

    private var graphContent: some View {
        let minSize = Self.minimumSize(for: kind)
        return Group {
            switch kind {
            case .circleOfDoom:
                CircleOfDoomPanel(
                    store: store,
                    focusDriverNumber: focusDriverNumber,
                    orderedDrivers: orderedDrivers
                )
            case .raceTrace:
                RaceTracePanel(
                    store: store,
                    baseline: $traceBaseline,
                    selectedDrivers: $selectedChartDrivers,
                    orderedDrivers: orderedDrivers,
                    focusDriverNumber: focusDriverNumber
                )
            case .positions:
                PositionTracePanel(
                    store: store,
                    selectedDrivers: $selectedChartDrivers,
                    orderedDrivers: orderedDrivers
                )
            case .strategy:
                TyreStrategyPanel(
                    store: store,
                    subMode: $strategySubMode,
                    hideOutliers: $hidePaceOutliers,
                    selectedDrivers: $selectedChartDrivers,
                    orderedDrivers: orderedDrivers
                )
            case .telemetry:
                TelemetryTracePanel(
                    store: store,
                    focusDriverNumber: focusDriverNumber,
                    compareDriverNumber: activeCompareDriverNumber,
                    onSelectCompareDriver: { compareDriverNumber = $0 },
                    windowSeconds: $telemetryWindowSeconds,
                    orderedDrivers: orderedDrivers
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frame(minWidth: minSize.width, minHeight: minSize.height)
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .onAppear { syncDefaultsForSession() }
        .onChange(of: store.selectedSession?.sessionKey) { _, _ in syncDefaultsForSession() }
        .onChange(of: store.timingSnapshot.positions.map(\.driverNumber)) { _, _ in
            if !hasInitializedChartDrivers {
                seedDefaultTopDrivers()
            }
        }
    }

    private func syncDefaultsForSession() {
        let key = store.selectedSession?.sessionKey
        if key != lastSessionKey {
            lastSessionKey = key
            hasInitializedChartDrivers = false
            seedDefaultTopDrivers()
        } else if !hasInitializedChartDrivers {
            seedDefaultTopDrivers()
        }
    }

    private func seedDefaultTopDrivers() {
        let top = orderedDrivers.prefix(5).map(\.driverNumber)
        guard !top.isEmpty else { return }
        var set = Set(top)
        if let focus = focusDriverNumber {
            set.insert(focus)
        }
        selectedChartDrivers = set
        hasInitializedChartDrivers = true
    }
}

// MARK: - Shared Compact Driver Filter Strip

@MainActor
private struct GraphDriverFilterBar: View {
    let orderedDrivers: [DriverInfo]
    @Binding var selectedDrivers: Set<Int>
    let focusDriverNumber: Int?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                quickButton("T5") {
                    selectedDrivers = Set(orderedDrivers.prefix(5).map(\.driverNumber))
                }
                quickButton("T10") {
                    selectedDrivers = Set(orderedDrivers.prefix(10).map(\.driverNumber))
                }
                quickButton("ALL") {
                    selectedDrivers = Set(orderedDrivers.map(\.driverNumber))
                }
                quickButton("1") {
                    selectedDrivers = focusDriverNumber.map { [$0] } ?? []
                }

                Divider()
                    .frame(height: 16)
                    .overlay(Color.white.opacity(0.14))
                    .padding(.horizontal, 2)

                ForEach(orderedDrivers) { driver in
                    let isSelected = selectedDrivers.contains(driver.driverNumber)
                    let color = Color(pitWallRGB: driver.teamColorRGB)
                    Button {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            if isSelected {
                                selectedDrivers.remove(driver.driverNumber)
                            } else {
                                selectedDrivers.insert(driver.driverNumber)
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(color)
                                .frame(width: 6, height: 6)
                            Text(driver.acronym)
                                .font(.race(9.5))
                        }
                        .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.48))
                        .padding(.horizontal, 7)
                        .frame(height: 24)
                        .background(
                            Capsule()
                                .fill(isSelected ? color.opacity(0.24) : Color.white.opacity(0.04))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(isSelected ? color.opacity(0.75) : Color.white.opacity(0.10), lineWidth: isSelected ? 0.9 : 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                }
            }
        }
    }

    private func quickButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.race(9))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(PitWallPalette.cardFillStrong, in: Capsule())
                .overlay(Capsule().strokeBorder(PitWallPalette.cardStroke, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }
}

// MARK: - 1. Circle of Doom (Smooth 60fps Auto-Pit-Loss Radar)

/// Non-observable anchor extrapolating replay time between store clock ticks for jitter-free Canvas rendering.
@MainActor
private final class CircleOfDoomClockAnchor {
    private var lastPlaybackTime: Date?
    private var lastWallTime: TimeInterval = 0
    private var lastMode: PlaybackMode?
    private var lastRate: Double = 1.0

    func resolveTimestamp(clock: SyncClockState, now: Date) -> Date {
        switch clock.playbackMode {
        case .live:
            reset()
            return clock.effectiveTimestamp(referenceNow: now)
        case .replay:
            guard clock.isPlaying else {
                reset()
                return clock.effectiveTimestamp()
            }
            let wallNow = now.timeIntervalSinceReferenceDate
            if lastPlaybackTime != clock.currentPlaybackTime
                || lastMode != clock.playbackMode
                || lastRate != clock.playbackRate
            {
                lastPlaybackTime = clock.currentPlaybackTime
                lastWallTime = wallNow
                lastMode = clock.playbackMode
                lastRate = clock.playbackRate
            }
            // Allow smooth coasting between slower store/video ticks without overshooting on stalls.
            let elapsed = min(max(wallNow - lastWallTime, 0), 1.25)
            let smoothPlayback = clock.currentPlaybackTime.addingTimeInterval(elapsed * clock.playbackRate)
            let delayed = smoothPlayback.addingTimeInterval(clock.delayOffsetSeconds)
            if clock.sessionEndTime > clock.sessionStartTime {
                return min(max(delayed, clock.sessionStartTime), clock.sessionEndTime)
            }
            return delayed
        }
    }

    private func reset() {
        lastPlaybackTime = nil
        lastWallTime = 0
        lastMode = nil
    }
}

@MainActor
private struct CircleOfDoomPanel<Store: TelemetryStore>: View {
    let store: Store
    let focusDriverNumber: Int?
    let orderedDrivers: [DriverInfo]

    @State private var clockAnchor = CircleOfDoomClockAnchor()

    private var shouldAnimate: Bool {
        store.syncClock.playbackMode.isLive || store.syncClock.isPlaying
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !shouldAnimate)) { timeline in
            let renderTime = clockAnchor.resolveTimestamp(clock: store.syncClock, now: timeline.date)
            let autoPitLoss = store.estimatedPitLossSeconds
            let data = store.circleOfDoomData(
                focusDriverNumber: focusDriverNumber,
                pitLossSeconds: autoPitLoss,
                at: renderTime
            )
            radarContent(data: data)
        }
    }

    private func radarContent(data: CircleOfDoomData) -> some View {
        let focusCar = data.cars.first(where: \.isFocusCar)
        let focusDriver = data.focusDriverNumber.flatMap { store.driver(for: $0) }
        let hasTraffic = !data.trafficCars.isEmpty
        let activeCars = data.cars.filter { !$0.isRetired }

        return GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let compact = side < 310
            let center = CGPoint(x: geo.size.width * 0.5, y: geo.size.height * 0.5)
            let labelMargin: CGFloat = compact ? 30 : 40
            let radius = max(56, side * 0.5 - labelMargin)
            let scale = min(max(side / 360.0, 0.62), 1.35)

            ZStack {
                // Single-pass Canvas rendering track ring, arcs, rejoin marker, car dots, and labels at 60fps
                Canvas { context, _ in
                    let trackWidth = max(6, 11 * scale)
                    let trackRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                    context.stroke(Path(ellipseIn: trackRect), with: .color(.white.opacity(0.15)), lineWidth: trackWidth)
                    context.stroke(Path(ellipseIn: trackRect), with: .color(.white.opacity(0.30)), lineWidth: 1.0)

                    for i in 0..<12 {
                        let angle = angleForFraction(Double(i) / 12.0)
                        let inner = point(center: center, radius: radius - trackWidth * 0.72, angle: angle)
                        let outer = point(center: center, radius: radius + trackWidth * 0.72, angle: angle)
                        var tick = Path()
                        tick.move(to: inner)
                        tick.addLine(to: outer)
                        context.stroke(tick, with: .color(.white.opacity(i == 0 ? 0.92 : 0.16)), lineWidth: i == 0 ? 2.5 : 0.9)
                    }

                    let bandColor = hasTraffic ? PitWallPalette.drsAvailableAmber : PitWallPalette.drsOpenGreen

                    if let rejoinFrac = data.predictedRejoinFraction {
                        let spanFrac = min(0.95, data.pitLossSeconds / max(data.estimatedLapSeconds, 1.0))
                        let startAngle = angleForFraction(rejoinFrac)
                        let endAngle = Angle(radians: startAngle.radians + spanFrac * 2.0 * .pi)
                        var pitArc = Path()
                        pitArc.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
                        context.stroke(
                            pitArc,
                            with: .color(PitWallPalette.pitCyan.opacity(0.58)),
                            style: StrokeStyle(lineWidth: max(5, 8 * scale), lineCap: .round, dash: [6 * scale, 5 * scale])
                        )

                        let bandHalfFrac = data.trafficWindowSeconds / max(data.estimatedLapSeconds, 1.0)
                        let bandStart = angleForFraction(rejoinFrac - bandHalfFrac)
                        let bandEnd = Angle(radians: bandStart.radians + bandHalfFrac * 4.0 * .pi)
                        var trafficArc = Path()
                        trafficArc.addArc(center: center, radius: radius, startAngle: bandStart, endAngle: bandEnd, clockwise: false)
                        context.stroke(
                            trafficArc,
                            with: .color(bandColor.opacity(0.75)),
                            style: StrokeStyle(lineWidth: max(10, 15 * scale), lineCap: .butt)
                        )

                        // Rejoin ring pin
                        let pinPt = point(center: center, radius: radius, angle: angleForFraction(rejoinFrac))
                        let pinSize = max(12, 18 * scale)
                        let pinRect = CGRect(x: pinPt.x - pinSize * 0.5, y: pinPt.y - pinSize * 0.5, width: pinSize, height: pinSize)
                        context.stroke(Path(ellipseIn: pinRect), with: .color(bandColor), lineWidth: 2.0)
                    }

                    // Draw non-focus cars first, then focus car cleanly on top
                    let drawOrder = activeCars.enumerated().sorted { lhs, rhs in
                        if lhs.element.isFocusCar != rhs.element.isFocusCar {
                            return !lhs.element.isFocusCar
                        }
                        return lhs.offset < rhs.offset
                    }

                    for (idx, car) in drawOrder {
                        let angle = angleForFraction(car.lapFraction)
                        let dotPt = point(center: center, radius: radius, angle: angle)
                        let driver = store.driver(for: car.driverNumber)
                        let teamColor = driver.map { Color(pitWallRGB: $0.teamColorRGB) } ?? .white
                        let dotSize = car.isFocusCar
                            ? max(11, 15 * scale)
                            : (car.inRejoinTraffic ? max(9, 12 * scale) : max(7, 9.5 * scale))
                        let dotRect = CGRect(
                            x: dotPt.x - dotSize * 0.5,
                            y: dotPt.y - dotSize * 0.5,
                            width: dotSize,
                            height: dotSize
                        )

                        context.fill(Path(ellipseIn: dotRect), with: .color(teamColor))
                        context.stroke(
                            Path(ellipseIn: dotRect),
                            with: .color(car.isFocusCar ? .white : (car.inRejoinTraffic ? PitWallPalette.drsAvailableAmber : .black.opacity(0.55))),
                            lineWidth: car.isFocusCar ? 2.0 : (car.inRejoinTraffic ? 1.6 : 0.8)
                        )

                        if !compact || car.isFocusCar || car.inRejoinTraffic {
                            let labelOffset: CGFloat = car.isFocusCar ? (21 * scale) : (idx.isMultiple(of: 2) ? (19 * scale) : (-19 * scale))
                            let labelPt = point(center: center, radius: radius + labelOffset, angle: angle)
                            let acronym = driver?.acronym ?? "#\(car.driverNumber)"
                            let fontSize = max(7.5, (car.isFocusCar ? 10 : 8) * scale)
                            let textColor: Color = car.isFocusCar
                                ? .white
                                : (car.inRejoinTraffic ? PitWallPalette.drsAvailableAmber : .white.opacity(0.84))
                            let resolved = context.resolve(
                                Text(acronym)
                                    .font(.race(fontSize))
                                    .foregroundStyle(textColor)
                            )
                            let textSize = resolved.measure(in: CGSize(width: 80, height: 24))
                            let pillRect = CGRect(
                                x: labelPt.x - textSize.width * 0.5 - 4,
                                y: labelPt.y - textSize.height * 0.5 - 1.5,
                                width: textSize.width + 8,
                                height: textSize.height + 3
                            )
                            context.fill(
                                Path(roundedRect: pillRect, cornerRadius: pillRect.height * 0.5),
                                with: .color(car.isFocusCar ? teamColor.opacity(0.88) : .black.opacity(0.50))
                            )
                            context.draw(resolved, at: labelPt, anchor: .center)
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture().onEnded { value in
                        let tapPt = value.location
                        let hitRadius = max(20, 24 * scale)
                        let hitRadiusSq = hitRadius * hitRadius
                        var closestDriver: Int?
                        var bestDistSq = hitRadiusSq
                        for car in activeCars {
                            let dotPt = point(center: center, radius: radius, angle: angleForFraction(car.lapFraction))
                            let dx = tapPt.x - dotPt.x
                            let dy = tapPt.y - dotPt.y
                            let d2 = dx * dx + dy * dy
                            if d2 < bestDistSq {
                                bestDistSq = d2
                                closestDriver = car.driverNumber
                            }
                        }
                        if let closestDriver {
                            store.selectDriver(closestDriver)
                        }
                    }
                )

                // Center readout
                VStack(spacing: max(2, 3 * scale)) {
                    Text(String(format: "−%.1fs", data.pitLossSeconds))
                        .font(.race(max(18, 28 * scale), .display))
                        .monospacedDigit()
                        .foregroundStyle(PitWallPalette.pitCyan)

                    if let focusCar, let focusDriver {
                        let teamColor = Color(pitWallRGB: focusDriver.teamColorRGB)
                        Text("\(focusDriver.acronym) P\(focusCar.position)→P\(data.predictedRejoinPosition ?? focusCar.position)")
                            .font(.race(max(9.5, 12.5 * scale)))
                            .monospacedDigit()
                            .foregroundStyle(teamColor)
                    }

                    Text(hasTraffic ? "TRAFFIC \(data.trafficCars.count)" : "CLEAN AIR")
                        .font(.race(max(8, 9.5 * scale)))
                        .tracking(0.5)
                        .foregroundStyle(hasTraffic ? PitWallPalette.drsAvailableAmber : PitWallPalette.drsOpenGreen)
                        .padding(.horizontal, max(6, 8 * scale))
                        .padding(.vertical, max(2, 3 * scale))
                        .background(
                            (hasTraffic ? PitWallPalette.drsAvailableAmber : PitWallPalette.drsOpenGreen).opacity(0.18),
                            in: Capsule()
                        )
                }
                .position(center)
                .allowsHitTesting(false)

                // Subtle top-left focus selector menu
                HStack {
                    Menu {
                        ForEach(orderedDrivers) { driver in
                            Button("\(driver.acronym) (#\(driver.driverNumber))") {
                                store.selectDriver(driver.driverNumber)
                            }
                        }
                    } label: {
                        Image(systemName: "scope")
                            .font(.system(size: max(10, 12 * scale), weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .background(Color.white.opacity(0.08), in: Circle())
                    }
                    .menuStyle(.borderlessButton)
                    .help("Change Focus Car")
                    Spacer()
                }
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(4)
    }

    private func angleForFraction(_ fraction: Double) -> Angle {
        Angle(radians: fraction * 2.0 * .pi - .pi * 0.5)
    }

    private func point(center: CGPoint, radius: CGFloat, angle: Angle) -> CGPoint {
        CGPoint(
            x: center.x + cos(angle.radians) * radius,
            y: center.y + sin(angle.radians) * radius
        )
    }
}

// MARK: - 2. Race Trace (Cumulative Gap Delta)

@MainActor
private struct RaceTracePanel<Store: TelemetryStore>: View {
    let store: Store
    @Binding var baseline: RaceTraceBaseline
    @Binding var selectedDrivers: Set<Int>
    let orderedDrivers: [DriverInfo]
    let focusDriverNumber: Int?

    var body: some View {
        let data = store.raceTraceData(baseline: baseline, referenceDriverNumber: focusDriverNumber)
        let activeSeries = orderedDrivers.filter { selectedDrivers.contains($0.driverNumber) && data.pointsByDriver[$0.driverNumber] != nil }

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(baseline == .referencePace ? "RACE TRACE · PACE" : "TRACE · VS \(referenceLabel(data.referenceDriverNumber))")
                    .font(.race(11.5))
                    .tracking(0.5)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Picker("Baseline", selection: $baseline) {
                    ForEach(RaceTraceBaseline.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 156)
                .controlSize(.small)
            }

            GraphDriverFilterBar(
                orderedDrivers: orderedDrivers,
                selectedDrivers: $selectedDrivers,
                focusDriverNumber: focusDriverNumber
            )

            if activeSeries.isEmpty || data.pointsByDriver.isEmpty {
                ContentUnavailableView("No Race Trace", systemImage: "chart.xyaxis.line")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Chart {
                    ForEach(data.neutralizations) { band in
                        RectangleMark(
                            xStart: .value("Start", Double(band.startLap) - 0.5),
                            xEnd: .value("End", Double(band.endLap) + 0.5)
                        )
                        .foregroundStyle(band.flag.color.opacity(0.14))
                    }

                    RuleMark(y: .value("Baseline", 0))
                        .foregroundStyle(.white.opacity(0.28))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))

                    RuleMark(x: .value("Current Lap", data.currentLap))
                        .foregroundStyle(PitWallPalette.replayBlue.opacity(0.75))
                        .lineStyle(StrokeStyle(lineWidth: 1.4, dash: [3, 3]))

                    ForEach(activeSeries) { driver in
                        let pts = data.pointsByDriver[driver.driverNumber] ?? []
                        let color = Color(pitWallRGB: driver.teamColorRGB)
                        ForEach(pts) { pt in
                            LineMark(
                                x: .value("Lap", pt.lapNumber),
                                y: .value("Delta (s)", pt.deltaSeconds),
                                series: .value("Driver", driver.acronym)
                            )
                            .foregroundStyle(color)
                            .lineStyle(StrokeStyle(lineWidth: driver.driverNumber == focusDriverNumber ? 2.8 : 1.8))

                            if pt.isPitLap {
                                PointMark(
                                    x: .value("Lap", pt.lapNumber),
                                    y: .value("Delta (s)", pt.deltaSeconds)
                                )
                                .symbol(.diamond)
                                .symbolSize(48)
                                .foregroundStyle(color)
                            } else if pts.count <= 4 {
                                PointMark(
                                    x: .value("Lap", pt.lapNumber),
                                    y: .value("Delta (s)", pt.deltaSeconds)
                                )
                                .symbolSize(34)
                                .foregroundStyle(color)
                            }
                        }
                    }
                }
                .chartXScale(domain: Double(data.minLap)...Double(max(data.minLap + 1, data.maxLap)))
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 6)) { _ in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.4)).foregroundStyle(.white.opacity(0.10))
                        AxisValueLabel().foregroundStyle(.secondary)
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { val in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.4)).foregroundStyle(.white.opacity(0.10))
                        AxisValueLabel {
                            if let d = val.as(Double.self) {
                                Text(String(format: "%+.0fs", d))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .padding(10)
    }

    private func referenceLabel(_ number: Int?) -> String {
        guard let number, let driver = store.driver(for: number) else { return "REF" }
        return driver.acronym
    }
}

// MARK: - 3. Lap-by-Lap Position Chart

@MainActor
private struct PositionTracePanel<Store: TelemetryStore>: View {
    let store: Store
    @Binding var selectedDrivers: Set<Int>
    let orderedDrivers: [DriverInfo]

    var body: some View {
        let data = store.positionTraceData()
        let activeSeries = orderedDrivers.filter { selectedDrivers.contains($0.driverNumber) && data.pointsByDriver[$0.driverNumber] != nil }

        GeometryReader { geo in
            let showSidebar = geo.size.width >= 430

            VStack(alignment: .leading, spacing: 6) {
                Text("POSITIONS")
                    .font(.race(11.5))
                    .tracking(0.5)

                GraphDriverFilterBar(
                    orderedDrivers: orderedDrivers,
                    selectedDrivers: $selectedDrivers,
                    focusDriverNumber: store.selectedDriverNumber
                )

                if activeSeries.isEmpty || data.pointsByDriver.isEmpty {
                    ContentUnavailableView("No Positions", systemImage: "chart.line.uptrend.xyaxis")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    HStack(spacing: 8) {
                        Chart {
                            RuleMark(x: .value("Current Lap", data.currentLap))
                                .foregroundStyle(PitWallPalette.replayBlue.opacity(0.75))
                                .lineStyle(StrokeStyle(lineWidth: 1.4, dash: [3, 3]))

                            ForEach(activeSeries) { driver in
                                let pts = data.pointsByDriver[driver.driverNumber] ?? []
                                let color = Color(pitWallRGB: driver.teamColorRGB)
                                ForEach(pts) { pt in
                                    LineMark(
                                        x: .value("Lap", pt.lapNumber),
                                        y: .value("Pos", -pt.position),
                                        series: .value("Driver", driver.acronym)
                                    )
                                    .foregroundStyle(color)
                                    .lineStyle(StrokeStyle(lineWidth: driver.driverNumber == store.selectedDriverNumber ? 2.8 : 1.9))
                                    .interpolationMethod(.monotone)

                                    if pts.count <= 4 {
                                        PointMark(
                                            x: .value("Lap", pt.lapNumber),
                                            y: .value("Pos", -pt.position)
                                        )
                                        .symbolSize(38)
                                        .foregroundStyle(color)
                                    }
                                }
                            }
                        }
                        .chartXScale(domain: Double(data.minLap)...Double(max(data.minLap + 1, data.maxLap)))
                        .chartYScale(domain: -Double(max(data.totalDrivers, 10)) ... -1.0)
                        .chartYAxis {
                            AxisMarks(values: .stride(by: geo.size.height < 260 ? 5 : 2)) { val in
                                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.4)).foregroundStyle(.white.opacity(0.10))
                                AxisValueLabel {
                                    if let negPos = val.as(Double.self) {
                                        Text("P\(Int((-negPos).rounded()))")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .chartXAxis {
                            AxisMarks(values: .automatic(desiredCount: 6)) { _ in
                                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.4)).foregroundStyle(.white.opacity(0.10))
                                AxisValueLabel().foregroundStyle(.secondary)
                            }
                        }

                        if showSidebar {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(activeSeries) { driver in
                                        let pts = data.pointsByDriver[driver.driverNumber] ?? []
                                        let delta = (pts.first?.position ?? 0) - (pts.last?.position ?? 0)
                                        HStack(spacing: 6) {
                                            RoundedRectangle(cornerRadius: 1.5)
                                                .fill(Color(pitWallRGB: driver.teamColorRGB))
                                                .frame(width: 3, height: 14)
                                            Text(driver.acronym)
                                                .font(.race(10.5))
                                            Spacer()
                                            Text(delta == 0 ? "—" : String(format: "%+d", delta))
                                                .font(.race(10.5))
                                                .monospacedDigit()
                                                .foregroundStyle(delta > 0 ? PitWallPalette.drsOpenGreen : (delta < 0 ? PitWallPalette.liveRed : .secondary))
                                        }
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .background(PitWallPalette.cardFillStrong, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    }
                                }
                            }
                            .frame(width: 108)
                        }
                    }
                }
            }
            .padding(10)
        }
    }
}

// MARK: - 4. Tyre Strategy Gantt & Lap Pace

@MainActor
private struct TyreStrategyPanel<Store: TelemetryStore>: View {
    let store: Store
    @Binding var subMode: TyreStrategySubMode
    @Binding var hideOutliers: Bool
    @Binding var selectedDrivers: Set<Int>
    let orderedDrivers: [DriverInfo]

    var body: some View {
        let data = store.tyreStrategyData()

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(subMode == .stints ? "TYRES · \(data.totalLaps)L" : "LAP PACE")
                    .font(.race(11.5))
                    .tracking(0.5)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if subMode == .pace {
                    Toggle("Clean", isOn: $hideOutliers)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.caption2.weight(.semibold))
                        .fixedSize()
                }

                Picker("View", selection: $subMode) {
                    ForEach(TyreStrategySubMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 140)
                .controlSize(.small)
            }

            if subMode == .stints {
                stintGanttView(data: data)
            } else {
                lapPaceView(data: data)
            }
        }
        .padding(10)
    }

    private func stintGanttView(data: TyreStrategyData) -> some View {
        ScrollView {
            VStack(spacing: 3) {
                ForEach(orderedDrivers) { driver in
                    let bars = data.stintsByDriver[driver.driverNumber] ?? []
                    let pitLaps = data.pitLapsByDriver[driver.driverNumber] ?? []
                    let teamColor = Color(pitWallRGB: driver.teamColorRGB)

                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(teamColor)
                                .frame(width: 3, height: 14)
                            Text(driver.acronym)
                                .font(.race(10.5))
                        }
                        .frame(width: 44, alignment: .leading)

                        GeometryReader { geo in
                            let totalSpan = CGFloat(max(1, data.totalLaps))
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.white.opacity(0.05))
                                    .frame(height: 15)

                                ForEach(bars) { bar in
                                    let startX = CGFloat(bar.lapStart - 1) / totalSpan * geo.size.width
                                    let width = max(8, CGFloat(bar.lengthLaps) / totalSpan * geo.size.width - 1.5)
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(bar.compound.color.opacity(0.88))
                                        .frame(width: width, height: 15)
                                        .overlay(
                                            Text(width > 34 ? "\(bar.compound.shortCode)\(bar.lengthLaps)" : (width > 12 ? bar.compound.shortCode : ""))
                                                .font(.race(8.5))
                                                .foregroundStyle(bar.compound == .hard || bar.compound == .medium ? Color.black.opacity(0.85) : Color.white)
                                        )
                                        .offset(x: startX)
                                }

                                ForEach(pitLaps, id: \.self) { pitLap in
                                    let px = CGFloat(pitLap - 1) / totalSpan * geo.size.width
                                    Rectangle()
                                        .fill(Color.white)
                                        .frame(width: 5.5, height: 5.5)
                                        .rotationEffect(.degrees(45))
                                        .position(x: min(max(3, px), geo.size.width - 3), y: geo.size.height * 0.5)
                                }

                                let playX = CGFloat(data.currentLap - 1) / totalSpan * geo.size.width
                                Rectangle()
                                    .fill(PitWallPalette.replayBlue)
                                    .frame(width: 1.4, height: 19)
                                    .position(x: min(max(1, playX), geo.size.width - 1), y: geo.size.height * 0.5)
                            }
                        }
                        .frame(height: 18)
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        driver.driverNumber == store.selectedDriverNumber ? teamColor.opacity(0.14) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                }
            }
        }
    }

    private func lapPaceView(data: TyreStrategyData) -> some View {
        let activeSeries = orderedDrivers.filter { selectedDrivers.contains($0.driverNumber) && data.lapPaceByDriver[$0.driverNumber] != nil }

        return VStack(alignment: .leading, spacing: 6) {
            GraphDriverFilterBar(
                orderedDrivers: orderedDrivers,
                selectedDrivers: $selectedDrivers,
                focusDriverNumber: store.selectedDriverNumber
            )

            if activeSeries.isEmpty {
                ContentUnavailableView("No Lap Pace", systemImage: "timer")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let allPlotted = activeSeries.flatMap { driver in
                    (data.lapPaceByDriver[driver.driverNumber] ?? []).filter { !hideOutliers || !$0.isOutlier }
                }
                let minDur = (allPlotted.map(\.lapDuration).min() ?? 80) - 0.5
                let maxDur = (allPlotted.map(\.lapDuration).max() ?? 100) + 0.5

                Chart {
                    ForEach(activeSeries) { driver in
                        let pts = (data.lapPaceByDriver[driver.driverNumber] ?? [])
                            .filter { !hideOutliers || !$0.isOutlier }
                        let color = Color(pitWallRGB: driver.teamColorRGB)
                        ForEach(pts) { pt in
                            LineMark(
                                x: .value("Lap", pt.lapNumber),
                                y: .value("Lap Time", pt.lapDuration),
                                series: .value("Driver", driver.acronym)
                            )
                            .foregroundStyle(color.opacity(0.65))
                            .lineStyle(StrokeStyle(lineWidth: 1.8))

                            PointMark(
                                x: .value("Lap", pt.lapNumber),
                                y: .value("Lap Time", pt.lapDuration)
                            )
                            .foregroundStyle(pt.compound.color)
                            .symbolSize(38)
                        }
                    }
                }
                .chartYScale(domain: minDur...max(minDur + 1.0, maxDur))
                .chartYAxis {
                    AxisMarks(position: .leading) { val in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.4)).foregroundStyle(.white.opacity(0.10))
                        AxisValueLabel {
                            if let sec = val.as(Double.self) {
                                Text(TimingFormatter.formatLapTime(sec))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 6)) { _ in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.4)).foregroundStyle(.white.opacity(0.10))
                        AxisValueLabel().foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

private enum TyreStrategySubMode: String, CaseIterable, Identifiable {
    case stints = "Stints"
    case pace = "Pace"
    var id: String { rawValue }
}

// MARK: - 5. Live Telemetry Trace

@MainActor
private struct TelemetryTracePanel<Store: TelemetryStore>: View {
    @Environment(\.telemetryUnits) private var units
    let store: Store
    let focusDriverNumber: Int?
    let compareDriverNumber: Int?
    let onSelectCompareDriver: (Int) -> Void
    @Binding var windowSeconds: TimeInterval
    let orderedDrivers: [DriverInfo]

    var body: some View {
        let primaryDriver = focusDriverNumber.flatMap { store.driver(for: $0) }
        let compareDriver = compareDriverNumber.flatMap { store.driver(for: $0) }
        let primarySamples = focusDriverNumber.map { store.telemetryTrace(for: $0, windowSeconds: windowSeconds, maxPoints: 140) } ?? []
        let compareSamples = compareDriverNumber.map { store.telemetryTrace(for: $0, windowSeconds: windowSeconds, maxPoints: 140) } ?? []

        let primaryColor = primaryDriver.map { Color(pitWallRGB: $0.teamColorRGB) } ?? PitWallPalette.replayBlue
        let compareColor = compareDriver.map { Color(pitWallRGB: $0.teamColorRGB) } ?? Color.white.opacity(0.65)
        let speedDelta: Int? = {
            guard let p = primarySamples.last, let c = compareSamples.last else { return nil }
            return units.roundedSpeed(kmh: p.speed - c.speed)
        }()

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 1.5).fill(primaryColor).frame(width: 3, height: 14)
                    Text(primaryDriver?.acronym ?? "—").font(.race(11))
                }
                Text("vs").font(.caption2).foregroundStyle(.secondary)
                Menu {
                    ForEach(orderedDrivers.filter { $0.driverNumber != focusDriverNumber }) { driver in
                        Button("\(driver.acronym) (#\(driver.driverNumber))") {
                            onSelectCompareDriver(driver.driverNumber)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 1.5).fill(compareColor).frame(width: 3, height: 14)
                        Text(compareDriver?.acronym ?? "—").font(.race(11))
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(PitWallPalette.cardFillStrong, in: Capsule())
                }
                .menuStyle(.borderlessButton)

                if let speedDelta {
                    Text(String(format: "%+d", speedDelta))
                        .font(.race(10.5))
                        .monospacedDigit()
                        .foregroundStyle(speedDelta >= 0 ? PitWallPalette.drsOpenGreen : PitWallPalette.liveRed)
                }

                Spacer(minLength: 4)

                Picker("Window", selection: $windowSeconds) {
                    Text("20s").tag(20.0)
                    Text("45s").tag(45.0)
                    Text("90s").tag(90.0)
                }
                .pickerStyle(.segmented)
                .frame(width: 126)
                .controlSize(.small)
            }

            if primarySamples.isEmpty && compareSamples.isEmpty {
                ContentUnavailableView("Buffering Telemetry", systemImage: "waveform.path.ecg")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 6) {
                    Chart {
                        ForEach(compareSamples) { s in
                            LineMark(x: .value("T", s.offsetSeconds), y: .value("Speed (\(units.speedSymbol))", units.speed(kmh: s.speed)), series: .value("D", "C"))
                                .foregroundStyle(compareColor.opacity(0.75))
                                .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                        }
                        ForEach(primarySamples) { s in
                            LineMark(x: .value("T", s.offsetSeconds), y: .value("Speed (\(units.speedSymbol))", units.speed(kmh: s.speed)), series: .value("D", "P"))
                                .foregroundStyle(primaryColor)
                                .lineStyle(StrokeStyle(lineWidth: 2.2))
                        }
                    }
                    .chartXScale(domain: -windowSeconds...0.0)
                    .chartYScale(domain: 0...units.speed(kmh: 360))
                    .chartYAxisLabel(units.speedSymbol, position: .leading)
                    .chartXAxis(.hidden)
                    .chartYAxis {
                        AxisMarks(position: .leading, values: units == .metric ? [0.0, 150, 300] : [0.0, 100, 200]) { _ in
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.4)).foregroundStyle(.white.opacity(0.10))
                            AxisValueLabel().foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxHeight: .infinity)

                    HStack(spacing: 6) {
                        Chart {
                            ForEach(primarySamples) { s in
                                AreaMark(x: .value("T", s.offsetSeconds), y: .value("Thr", s.throttle))
                                    .foregroundStyle(PitWallPalette.throttleGreen.opacity(0.18))
                                LineMark(x: .value("T", s.offsetSeconds), y: .value("Thr", s.throttle))
                                    .foregroundStyle(PitWallPalette.throttleGreen)
                                    .lineStyle(StrokeStyle(lineWidth: 1.6))
                            }
                        }
                        .chartXScale(domain: -windowSeconds...0.0)
                        .chartYScale(domain: 0...100)
                        .chartXAxis(.hidden)
                        .chartYAxis {
                            AxisMarks(position: .leading, values: [0, 100]) { _ in
                                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.4)).foregroundStyle(.white.opacity(0.08))
                                AxisValueLabel().foregroundStyle(.secondary)
                            }
                        }

                        Chart {
                            ForEach(primarySamples) { s in
                                AreaMark(x: .value("T", s.offsetSeconds), y: .value("Brk", s.brake))
                                    .foregroundStyle(PitWallPalette.brakeRed.opacity(0.20))
                                LineMark(x: .value("T", s.offsetSeconds), y: .value("Brk", s.brake))
                                    .foregroundStyle(PitWallPalette.brakeRed)
                                    .lineStyle(StrokeStyle(lineWidth: 1.6))
                            }
                        }
                        .chartXScale(domain: -windowSeconds...0.0)
                        .chartYScale(domain: 0...100)
                        .chartXAxis(.hidden)
                        .chartYAxis {
                            AxisMarks(position: .leading, values: [0, 100]) { _ in
                                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.4)).foregroundStyle(.white.opacity(0.08))
                                AxisValueLabel().foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxHeight: .infinity)
                }
            }
        }
        .padding(10)
    }
}

import PitWallShared
import SwiftUI

private enum TimingGapMode: String, CaseIterable, Identifiable {
    case gap = "GAP"
    case interval = "INT"
    case best = "BEST"

    var id: String { rawValue }
}

@MainActor
public struct TimingTowerView<Store: TelemetryStore>: View {
    private let store: Store
    private let openOnboardAcronyms: Set<String>
    private let onOpenInspector: ((Int) -> Void)?
    private let onOpenOnboard: ((DriverInfo) -> Void)?

    @State private var raceMode: TimingGapMode = .gap
    @State private var qualifyingMode: TimingGapMode = .best
    private var isQualifying: Bool { store.selectedSession?.isQualifying == true }
    private var gapMode: TimingGapMode { isQualifying ? qualifyingMode : raceMode }

    public init(
        store: Store,
        openOnboardAcronyms: Set<String> = [],
        onOpenInspector: ((Int) -> Void)? = nil,
        onOpenOnboard: ((DriverInfo) -> Void)? = nil
    ) {
        self.store = store
        self.openOnboardAcronyms = Set(openOnboardAcronyms.map { $0.uppercased() })
        self.onOpenInspector = onOpenInspector
        self.onOpenOnboard = onOpenOnboard
    }

    private var orderedEntries: [DriverTimingEntry] {
        store.timingSnapshot.positions.sorted { lhs, rhs in
            if lhs.position != rhs.position {
                return lhs.position < rhs.position
            }
            return lhs.driverNumber < rhs.driverNumber
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 18)
                .padding(.top, 16)
                .padding(.bottom, 12)

            if let errorMessage = store.errorMessage, !errorMessage.isEmpty {
                inlineStatusBanner(text: errorMessage, color: PitWallPalette.liveRed, symbol: "exclamationmark.triangle.fill")
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            } else if store.isLoading {
                inlineStatusBanner(
                    text: store.statusMessage ?? "Loading session telemetry…",
                    color: PitWallPalette.replayBlue,
                    symbol: nil
                )
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            columnHeaderBar
                .padding(.leading, 20)
                .padding(.trailing, 12)
                .padding(.vertical, 6)

            Divider()
                .overlay(Color.white.opacity(0.10))

            if orderedEntries.isEmpty {
                emptyState
            } else {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 5) {
                        let fastest = store.timingSnapshot.fastestLapDriver
                        ForEach(orderedEntries) { entry in
                            let rowDriver = store.driver(for: entry.driverNumber)
                            let isOnboardOpen = rowDriver.map { openOnboardAcronyms.contains($0.acronym.uppercased()) } ?? false
                            TimingTowerRow(
                                entry: entry,
                                driver: rowDriver,
                                fastest: fastest == entry.driverNumber,
                                investigating: store.timingSnapshot.stewards.investigations.contains(entry.driverNumber),
                                penalized: store.timingSnapshot.stewards.penalties.contains(entry.driverNumber),
                                tire: store.timingSnapshot.tireCompound[entry.driverNumber],
                                miniSectors: store.timingSnapshot.miniSectors[entry.driverNumber] ?? [],
                                numericInterval: store.timingSnapshot.intervals[entry.driverNumber] ?? nil,
                                gapMode: gapMode,
                                isSelected: store.selectedDriverNumber == entry.driverNumber,
                                isOnboardOpen: isOnboardOpen,
                                onSelect: {
                                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                        store.selectDriver(entry.driverNumber)
                                    }
                                    onOpenInspector?(entry.driverNumber)
                                },
                                onOpenOnboard: onOpenOnboard
                            )
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .animation(
                        .spring(response: 0.42, dampingFraction: 0.82),
                        value: orderedEntries.map(\.driverNumber)
                    )
                }
                .scrollIndicators(.visible)
            }

            Divider()
                .overlay(Color.white.opacity(0.10))

            footerLegend
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
        }
        .frame(minWidth: 520, idealWidth: 590, minHeight: 440, idealHeight: 780)
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    // MARK: - Header

    private var headerSection: some View {
        let snapshot = store.timingSnapshot
        let flag = snapshot.flagStatus

        return VStack(spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(circuitTitle.uppercased())
                            .font(.race(17))
                            .tracking(0.8)
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        sessionModeBadge
                    }

                    if let sessionSubtitle {
                        Text(sessionSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if isQualifying {
                    Text(snapshot.qualifyingPhase ?? "QUALIFYING").font(.race(15))
                } else {
                    lapCounterPill(lap: snapshot.lapNumber, total: snapshot.totalLaps)
                }
            }

            HStack(spacing: 8) {
                flagStatusPill(flag)

                Spacer()

                HStack(spacing: 5) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption2.weight(.semibold))
                    Text(TimingFormatter.formatDelay(store.syncClock.delayOffsetSeconds))
                        .font(.caption.weight(.bold))
                        .monospacedDigit()
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(PitWallPalette.cardFill, in: Capsule())
                .overlay(Capsule().strokeBorder(PitWallPalette.cardStroke, lineWidth: 0.75))
            }
        }
    }

    private var circuitTitle: String {
        if let name = store.circuit?.name, !name.isEmpty {
            return name
        }
        if let short = store.selectedSession?.circuitShortName, !short.isEmpty {
            return short
        }
        return "Pit Wall Timing"
    }

    @Environment(\.telemetryUnits) private var units

    private var sessionSubtitle: String? {
        guard let session = store.selectedSession else { return nil }
        let title = "\(session.year) \(session.countryName) · \(session.sessionName)"
        guard let km = store.circuit?.estimatedLapKilometers else { return title }
        let length = units.distance(kilometers: km).formatted(.number.precision(.fractionLength(1)))
        return "\(title) · ≈\(length) \(units.distanceSymbol) per lap"
    }

    private var sessionModeBadge: some View {
        let isLive = store.syncClock.playbackMode.isLive
        let isDemo = store.selectedSession?.isDemo == true

        let inactive = isLive && store.errorMessage != nil
        let label: String = isLive ? (inactive ? "CHECK FEED" : "LIVE") : (isDemo ? "DEMO" : "REPLAY")
        let tint: Color = isLive ? PitWallPalette.liveRed : (isDemo ? PitWallPalette.demoIndigo : PitWallPalette.replayBlue)

        return HStack(spacing: 4) {
            if isLive {
                PitWallPulseDot(color: tint, diameter: 6, isActive: !inactive)
            } else {
                Image(systemName: isDemo ? "sparkles" : "play.circle.fill")
                    .font(.system(size: 10, weight: .bold))
            }
            Text(label)
                .font(.race(10))
                .tracking(0.8)
        }
        .foregroundStyle(isLive ? tint : Color.white.opacity(0.95))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.22), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(0.5), lineWidth: 0.8))
    }

    private func lapCounterPill(lap: Int, total: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("LAP")
                .font(.race(10))
                .tracking(0.8)
                .foregroundStyle(.secondary)
            if lap > 0 && total > 0 {
                Text("\(lap)")
                    .font(.race(18))
                    .monospacedDigit()
                Text("/ \(total)")
                    .font(.race(13, .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else if lap > 0 {
                Text("\(lap)")
                    .font(.race(18))
                    .monospacedDigit()
            } else {
                Text("—")
                    .font(.race(18))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(PitWallPalette.cardFillStrong, in: Capsule())
        .overlay(Capsule().strokeBorder(PitWallPalette.cardStroke, lineWidth: 0.8))
    }

    private func flagStatusPill(_ flag: TrackFlagStatus) -> some View {
        HStack(spacing: 6) {
            if flag.isCritical {
                PitWallPulseDot(color: flag.color, diameter: 7, isActive: true)
            } else {
                Image(systemName: flag.symbolName)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(flag.color)
            }
            Text(flag.label)
                .font(.race(11))
                .tracking(0.8)
                .foregroundStyle(flag == .chequered ? Color.primary : flag.color)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(flag.accentTint, in: Capsule())
        .overlay(Capsule().strokeBorder(flag.color.opacity(0.48), lineWidth: 0.9))
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: flag)
    }

    private func inlineStatusBanner(text: String, color: Color, symbol: String?) -> some View {
        HStack(spacing: 8) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(color)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary.opacity(0.9))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(color.opacity(0.35), lineWidth: 0.8)
        )
    }

    // MARK: - Column Header

    private var columnHeaderBar: some View {
        HStack(spacing: 4) {
            Text("P")
                .frame(width: 26, alignment: .center)

            Text("DRIVER")
                .frame(width: 132, alignment: .leading)

            gapToggle

            Spacer(minLength: 4)

            Text("TYRE")
                .frame(width: 56, alignment: .center)

            HStack(spacing: 5) {
                Text("S1").frame(width: 40)
                Text("S2").frame(width: 40)
                Text("S3").frame(width: 40)
            }
            .frame(width: 130, alignment: .center)

            Image(systemName: "video")
                .frame(width: 44, alignment: .center)
                .padding(.leading, 4)
        }
        .font(.race(10))
        .tracking(0.6)
        .foregroundStyle(.secondary)
        .frame(minHeight: 44)
    }

    private var gapToggle: some View {
        HStack(spacing: 2) {
            ForEach(isQualifying ? [TimingGapMode.best, .gap] : [.gap, .interval]) { mode in
                let isSelected = gapMode == mode
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                        if isQualifying { qualifyingMode = mode } else { raceMode = mode }
                    }
                } label: {
                    Text(mode.rawValue)
                        .font(.race(10))
                        .tracking(0.5)
                        .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.55))
                        .frame(width: 38, height: 28)
                        .background(
                            Capsule()
                                .fill(isSelected ? Color.white.opacity(0.22) : Color.clear)
                        )
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel(mode == .best ? "Best lap" : (mode == .gap ? "Gap to leader" : "Interval to car ahead"))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 2)
        .background(
            Capsule()
                .fill(Color.white.opacity(0.08))
                .frame(height: 32)
        )
        .frame(width: 84, alignment: .trailing)
    }

    // MARK: - Empty State

    private var emptyState: some View {
        Group {
            if store.isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.large)
                    Text("Syncing Timing Tower…")
                        .font(.headline)
                    if let message = store.statusMessage {
                        Text(message)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(32)
            } else {
                ContentUnavailableView(
                    "Waiting for Timing Data",
                    systemImage: "list.number",
                    description: Text(store.syncClock.playbackMode.isLive
                        ? "Buffering F1 timing for your broadcast delay. Adjust it in Live Delay."
                        : "Select a replay or connect to F1 Live Timing in Race Hub.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Footer Legend

    private var footerLegend: some View {
        HStack(spacing: 12) {
            legendItem(color: PitWallPalette.slowerYellow, text: "SLOWER")
            legendItem(color: PitWallPalette.personalGreen, text: "PB")
            legendItem(color: PitWallPalette.fastestPurple, text: "FASTEST")
            legendItem(color: PitWallPalette.pitCyan, text: "PIT")
            legendItem(color: MiniSectorStatus.completed.color, text: "UNRATED")
            Spacer()
            Text("\(orderedEntries.count) CARS")
                .font(.race(10))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    private func legendItem(color: Color, text: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(color)
                .frame(width: 10, height: 5)
            Text(text)
                .font(.race(9))
                .tracking(0.5)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Timing Tower Row

@MainActor
private struct TimingTowerRow: View {
    let entry: DriverTimingEntry
    let driver: DriverInfo?
    let fastest: Bool
    let investigating: Bool
    let penalized: Bool
    let tire: TireInfo?
    let miniSectors: [[MiniSectorStatus]]
    let numericInterval: TimeInterval?
    let gapMode: TimingGapMode
    let isSelected: Bool
    let isOnboardOpen: Bool
    let onSelect: () -> Void
    let onOpenOnboard: ((DriverInfo) -> Void)?

    private var teamColor: Color {
        guard let driver else { return Color.white.opacity(0.6) }
        return Color(pitWallRGB: driver.teamColorRGB)
    }

    // F1 includes sponsor names and uses RB for some earlier Racing Bulls entries.
    private func teamLogoName(_ name: String) -> String? {
        let key = name.lowercased().filter { $0.isLetter || $0.isNumber }
        switch key {
        case _ where key.contains("racingbulls") || key == "rb" || key.contains("visacashapprb") || key.hasPrefix("rbf1"):
            return "team-racingbulls"
        case _ where key.contains("redbull"): return "team-redbullracing"
        case _ where key.contains("sauber"): return "team-kicksauber"
        case _ where key.contains("haas"): return "team-haasf1team"
        default:
            let teams = ["alpine", "astonmartin", "audi", "cadillac", "ferrari", "mclaren", "mercedes", "williams"]
            return teams.first(where: { key.contains($0) }).map { "team-" + $0 }
        }
    }

    private var positionAccent: Color {
        switch entry.position {
        case 1: PitWallPalette.podiumGold
        case 2: PitWallPalette.podiumSilver
        case 3: PitWallPalette.podiumBronze
        default: .primary
        }
    }

    private var timingReadout: String {
        if entry.isRetired { return "OUT" }
        switch gapMode {
        case .best:
            return entry.bestLapTime.map { TimingFormatter.formatLapTime($0) } ?? "—"
        case .gap:
            return entry.gapToLeader
        case .interval:
            if entry.position == 1 { return "—" }
            if entry.intervalText != "—" && !entry.intervalText.isEmpty {
                return entry.intervalText
            }
            return TimingFormatter.formatInterval(numericInterval)
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 4) {
                    // Position numeral
                    Text("\(entry.position)")
                        .font(.race(15))
                        .monospacedDigit()
                        .foregroundStyle(entry.isRetired ? Color.secondary : positionAccent)
                        .frame(width: 26, alignment: .center)

                    // Team color vertical accent bar
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(teamColor)
                        .frame(width: 4, height: 28)
                        .shadow(color: isSelected ? teamColor.opacity(0.85) : .clear, radius: 5)

                    Group {
                        if let logo = driver.flatMap({ teamLogoName($0.teamName) }) {
                            Image(logo)
                                .resizable()
                                .scaledToFit()
                                // Monochrome marks use the driver’s team color via the asset catalog.
                                .foregroundStyle(teamColor)
                                .shadow(color: .black.opacity(0.45), radius: 1, y: 1)
                        } else {
                            Color.clear
                        }
                    }
                    .frame(width: 26, height: 26)
                    .accessibilityHidden(true)

                    HStack(spacing: 4) {
                        Text(driver?.acronym ?? "#\(entry.driverNumber)")
                            .font(.race(15))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 3) {
                                if fastest {
                                    Image(systemName: "stopwatch.fill")
                                        .foregroundStyle(PitWallPalette.fastestPurple)
                                        .help("Fastest lap")
                                }
                                if investigating {
                                    Image(systemName: "magnifyingglass")
                                        .foregroundStyle(.yellow)
                                        .help("Under investigation")
                                }
                                if penalized {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.red)
                                        .help("Penalty")
                                }
                            }
                            .font(.system(size: 12, weight: .bold))

                            if entry.isFinished && !entry.isRetired {
                                CheckeredFlagBadge(columns: 4, rows: 2, size: CGSize(width: 20, height: 10))
                            } else if entry.isInPit && !entry.isRetired {
                                statusTag("PIT", color: PitWallPalette.pitCyan)
                            }
                        }
                        .fixedSize()
                    }
                    .frame(width: 94, alignment: .leading)

                    // Gap / Interval readout
                    Text(timingReadout)
                        .font(.race(13, .medium))
                        .monospacedDigit()
                        .foregroundStyle(entry.position == 1 && gapMode == .gap ? Color.white.opacity(0.9) : Color.white.opacity(0.82))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(width: 84, alignment: .trailing)

                    Spacer(minLength: 4)

                    // Tire compound badge + age
                    HStack(spacing: 4) {
                        TireCompoundBadge(compound: tire?.compound ?? .unknown, size: 22)
                        Text(tire.map { "\($0.ageLaps)L" } ?? "—")
                            .font(.race(11))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 28, alignment: .leading)
                    }
                    .frame(width: 56, alignment: .center)

                    // S1 / S2 / S3 mini-sector bars
                    MiniSectorStrip(sectors: miniSectors)
                        .frame(width: 130, alignment: .center)
                }
                .padding(.leading, 8)
                .padding(.trailing, 4)
                .frame(minHeight: 48)
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(rowAccessibilityLabel)
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            // Trailing onboard camera button (sibling to avoid nested buttons)
            onboardButton
        }
        .background(
            ZStack(alignment: .trailing) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isSelected ? teamColor.opacity(0.20) : Color.white.opacity(0.045))

                if entry.isFinished && !entry.isRetired {
                    CheckeredFlagStrip()
                        .opacity(0.28)
                        .mask(
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0.0),
                                    .init(color: .white, location: 1.0)
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .allowsHitTesting(false)
                }
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isSelected ? teamColor.opacity(0.78) : Color.white.opacity(0.08),
                    lineWidth: isSelected ? 1.4 : 0.7
                )
        )
        .shadow(color: isSelected ? teamColor.opacity(0.32) : .clear, radius: 10, y: 2)
        .grayscale(entry.isRetired ? 1 : 0)
        .opacity(entry.isRetired ? 0.65 : 1.0)
    }

    private var onboardButton: some View {
        let canOpen = driver != nil && onOpenOnboard != nil
        let iconColor: Color
        let fillColor: Color
        let strokeColor: Color
        if isOnboardOpen {
            iconColor = teamColor
            fillColor = teamColor.opacity(0.24)
            strokeColor = teamColor.opacity(0.85)
        } else if canOpen {
            iconColor = Color.white.opacity(0.86)
            fillColor = Color.white.opacity(0.10)
            strokeColor = Color.clear
        } else {
            iconColor = Color.white.opacity(0.25)
            fillColor = Color.clear
            strokeColor = Color.clear
        }
        return Button {
            guard let driver else { return }
            onOpenOnboard?(driver)
        } label: {
            Image(systemName: "video.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(iconColor)
                .frame(width: 32, height: 32)
                .background(
                    Circle()
                        .fill(fillColor)
                )
                .overlay(
                    Circle()
                        .strokeBorder(strokeColor, lineWidth: isOnboardOpen ? 1.25 : 0)
                )
                .shadow(color: isOnboardOpen ? teamColor.opacity(0.55) : .clear, radius: 6)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canOpen)
        .hoverEffect(.highlight)
        .animation(.spring(response: 0.28, dampingFraction: 0.8), value: isOnboardOpen)
        .accessibilityLabel(
            isOnboardOpen
                ? "\(driver?.acronym ?? "Driver") onboard camera open"
                : "Open \(driver?.acronym ?? "driver") onboard camera"
        )
        .accessibilityAddTraits(isOnboardOpen ? .isSelected : [])
    }

    private func statusTag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.race(8.5))
            .tracking(0.3)
            .foregroundStyle(color)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(color.opacity(0.20), in: Capsule())
            .overlay(Capsule().strokeBorder(color.opacity(0.45), lineWidth: 0.6))
    }

    private var rowAccessibilityLabel: String {
        var name = driver?.fullName ?? "Driver \(entry.driverNumber)"
        if let team = driver?.teamName, !team.isEmpty { name += ", " + team }
        if fastest { name += ", fastest lap" }
        if investigating { name += ", under investigation" }
        if penalized { name += ", penalty" }
        if entry.isRetired { return "Position \(entry.position), \(name), out" }
        let finishSuffix = entry.isFinished ? ", finished" : ""
        let gapDesc = "\(gapMode == .best ? "best lap" : gapMode == .gap ? "gap" : "interval") \(timingReadout)"
        let tireDesc = tire.map { "\($0.compound.label), \($0.ageLaps) laps" } ?? "unknown tire"
        return "Position \(entry.position), \(name), \(gapDesc), \(tireDesc)\(finishSuffix)"
    }
}

// MARK: - Checkered Flag Pattern

@MainActor
private struct CheckeredFlagBadge: View {
    let columns: Int
    let rows: Int
    let size: CGSize

    var body: some View {
        Canvas { context, canvasSize in
            let cellW = canvasSize.width / CGFloat(columns)
            let cellH = canvasSize.height / CGFloat(rows)
            for row in 0..<rows {
                for col in 0..<columns {
                    let isWhite = (row + col).isMultiple(of: 2)
                    let rect = CGRect(x: CGFloat(col) * cellW, y: CGFloat(row) * cellH, width: cellW, height: cellH)
                    context.fill(Path(rect), with: .color(isWhite ? .white : Color.black.opacity(0.9)))
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 2.5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                .strokeBorder(Color.white.opacity(0.55), lineWidth: 0.6)
        )
    }
}

@MainActor
private struct CheckeredFlagStrip: View {
    var body: some View {
        Canvas { context, size in
            let cell: CGFloat = 8
            let cols = Int(ceil(size.width / cell))
            let rows = Int(ceil(size.height / cell))
            for row in 0..<rows {
                for col in 0..<cols {
                    let isWhite = (row + col).isMultiple(of: 2)
                    let rect = CGRect(x: CGFloat(col) * cell, y: CGFloat(row) * cell, width: cell, height: cell)
                    context.fill(Path(rect), with: .color(isWhite ? .white : Color.black.opacity(0.85)))
                }
            }
        }
    }
}

// MARK: - Mini-Sector Color Bar Strip

@MainActor
struct MiniSectorStrip: View {
    let sectors: [[MiniSectorStatus]]
    var expanded = false
    private static let placeholderCount = 6

    var body: some View {
        HStack(spacing: expanded ? 12 : 5) {
            ForEach(0..<3, id: \.self) { sectorIndex in
                let segments = segmentsForSector(sectorIndex)
                VStack(spacing: 8) {
                    if expanded {
                        Text("SECTOR \(sectorIndex + 1)")
                            .font(.race(10))
                            .tracking(0.6)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: expanded ? 3 : 1.5) {
                        ForEach(0..<segments.count, id: \.self) { segIndex in
                            RoundedRectangle(cornerRadius: expanded ? 3 : 1.5, style: .continuous)
                                .fill(segments[segIndex].color)
                                .frame(maxWidth: .infinity)
                                .frame(height: expanded ? 22 : 8)
                        }
                    }
                }
                .frame(width: expanded ? nil : 40)
                .frame(maxWidth: expanded ? .infinity : nil)
            }
        }
    }

    private func segmentsForSector(_ index: Int) -> [MiniSectorStatus] {
        guard index < sectors.count, !sectors[index].isEmpty else {
            return Array(repeating: .unknown, count: Self.placeholderCount)
        }
        return sectors[index]
    }
}

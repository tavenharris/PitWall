import PitWallShared
import SwiftUI

@MainActor
public struct DriverTelemetryInspectorView<Store: TelemetryStore>: View {
    private let store: Store
    private let onOpenOnboard: ((DriverInfo) -> Void)?

    public init(
        store: Store,
        onOpenOnboard: ((DriverInfo) -> Void)? = nil
    ) {
        self.store = store
        self.onOpenOnboard = onOpenOnboard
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

    private var timingEntry: DriverTimingEntry? {
        guard let number = store.selectedDriverNumber else { return nil }
        return store.timingSnapshot.positions.first { $0.driverNumber == number }
    }

    public var body: some View {
        Group {
            if let driver = store.selectedDriver {
                driverInspectorContent(driver: driver)
            } else {
                emptySelectionView
            }
        }
        .frame(minWidth: 410, idealWidth: 470, minHeight: 500, idealHeight: 680)
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    // MARK: - Selected Driver Content

    private func driverInspectorContent(driver: DriverInfo) -> some View {
        let teamColor = Color(pitWallRGB: driver.teamColorRGB)
        let frame = store.selectedDriverFrame
        let sectors = store.timingSnapshot.sectorTimes[driver.driverNumber]
        let tire = store.timingSnapshot.tireCompound[driver.driverNumber]

        return ScrollView(.vertical) {
            VStack(spacing: 14) {
                driverHeader(driver: driver, teamColor: teamColor)

                // Speed Arc Gauge + Gear / LED RPM Tile
                HStack(spacing: 12) {
                    SpeedArcGaugeView(speed: frame?.speed, teamColor: teamColor)
                        .frame(maxWidth: .infinity)
                        .padding(14)
                        .background(cardBackground)
                        .overlay(cardBorder)

                    GearAndRPMTile(gear: frame?.gear, rpm: frame?.rpm)
                        .frame(width: 158)
                        .frame(maxHeight: .infinity)
                        .padding(14)
                        .background(cardBackground)
                        .overlay(cardBorder)
                }

                // Throttle / Brake + DRS
                VStack(spacing: 12) {
                    HStack(spacing: 12) {
                        PedalMeterView(
                            title: "THROTTLE",
                            percent: frame?.throttle,
                            color: PitWallPalette.throttleGreen
                        )
                        PedalMeterView(
                            title: "BRAKE",
                            percent: frame?.brake,
                            color: PitWallPalette.brakeRed
                        )
                    }

                    DRSStatusCapsuleView(frame: frame)
                }
                .padding(14)
                .background(cardBackground)
                .overlay(cardBorder)

                // Sectors S1 / S2 / S3
                sectorCard(sectors: sectors)

                // Tire & Pit Stops + Lap Times
                tireAndLapCard(tire: tire, entry: timingEntry)

                if frame == nil {
                    HStack(spacing: 8) {
                        Image(systemName: "waveform.path.ecg")
                            .foregroundStyle(.secondary)
                        Text("Waiting for telemetry frame at current timestamp…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
            }
            .padding(18)
        }
        .background(alignment: .top) {
            LinearGradient(
                colors: [teamColor.opacity(0.28), teamColor.opacity(0.05), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 190)
            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            .allowsHitTesting(false)
        }
    }

    // MARK: - Driver Header

    private func driverHeader(driver: DriverInfo, teamColor: Color) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                driverAvatar(driver: driver, teamColor: teamColor)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("#\(driver.driverNumber)")
                            .font(.system(size: 13, weight: .black, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(teamColor.opacity(0.85), in: Capsule())

                        Text(driver.acronym)
                            .font(.system(size: 22, weight: .black, design: .rounded))
                            .tracking(0.8)

                        if let entry = timingEntry {
                            Text("P\(entry.position)")
                                .font(.system(size: 13, weight: .black, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(PitWallPalette.cardFillStrong, in: Capsule())
                                .overlay(Capsule().strokeBorder(PitWallPalette.cardStroke, lineWidth: 0.8))
                        }
                    }

                    Text(driver.fullName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary.opacity(0.92))
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        Circle()
                            .fill(teamColor)
                            .frame(width: 7, height: 7)
                        Text(driver.teamName.isEmpty ? "Team" : driver.teamName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
                        store.selectDriver(nil)
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel("Clear driver selection")
            }

            // Team accent bar
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [teamColor, teamColor.opacity(0.25)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .frame(height: 3)

            // Action strip: Prev/Next driver + Onboard Feed button
            HStack(spacing: 8) {
                Button {
                    cycleDriver(step: -1)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .bold))
                        .frame(width: 44, height: 44)
                        .background(PitWallPalette.cardFill, in: Circle())
                        .overlay(Circle().strokeBorder(PitWallPalette.cardStroke, lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel("Previous driver")

                Button {
                    cycleDriver(step: 1)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .bold))
                        .frame(width: 44, height: 44)
                        .background(PitWallPalette.cardFill, in: Circle())
                        .overlay(Circle().strokeBorder(PitWallPalette.cardStroke, lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel("Next driver")

                Spacer(minLength: 8)

                Button {
                    onOpenOnboard?(driver)
                } label: {
                    Label("Onboard Feed", systemImage: "video.fill")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(onOpenOnboard != nil ? Color.white : Color.secondary)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .background(
                            Capsule()
                                .fill(onOpenOnboard != nil ? teamColor.opacity(0.32) : PitWallPalette.cardFill)
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(onOpenOnboard != nil ? teamColor.opacity(0.75) : PitWallPalette.cardStroke, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .disabled(onOpenOnboard == nil)
                .hoverEffect(.highlight)
            }
        }
    }

    private func driverAvatar(driver: DriverInfo, teamColor: Color) -> some View {
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [teamColor.opacity(0.42), Color.black.opacity(0.35)],
                        center: .center,
                        startRadius: 4,
                        endRadius: 36
                    )
                )

            if let url = driver.headshotURL {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                    case .empty, .failure:
                        avatarMonogram(driver: driver)
                    @unknown default:
                        avatarMonogram(driver: driver)
                    }
                }
                .clipShape(Circle())
            } else {
                avatarMonogram(driver: driver)
            }

            Circle()
                .strokeBorder(teamColor, lineWidth: 2.2)
        }
        .frame(width: 64, height: 64)
        .shadow(color: teamColor.opacity(0.4), radius: 8)
    }

    private func avatarMonogram(driver: DriverInfo) -> some View {
        VStack(spacing: 0) {
            Text(driver.acronym)
                .font(.system(size: 16, weight: .black, design: .rounded))
                .foregroundStyle(.white)
            Text("#\(driver.driverNumber)")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.75))
        }
    }

    // MARK: - Sector Times Card

    private func sectorCard(sectors: DriverSectorTimes?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("ACTIVE SECTORS")
                .font(.system(size: 10, weight: .black, design: .rounded))
                .tracking(0.9)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                sectorTile(title: "SECTOR 1", time: sectors?.s1, status: sectors?.s1Status ?? .none)
                sectorTile(title: "SECTOR 2", time: sectors?.s2, status: sectors?.s2Status ?? .none)
                sectorTile(title: "SECTOR 3", time: sectors?.s3, status: sectors?.s3Status ?? .none)
            }
        }
        .padding(14)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private func sectorTile(title: String, time: TimeInterval?, status: SectorStatus) -> some View {
        VStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(status == .none ? Color.white.opacity(0.16) : status.color)
                .frame(height: 3)

            Text(title)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .tracking(0.6)
                .foregroundStyle(.secondary)

            Text(TimingFormatter.formatSectorTime(time))
                .font(.system(size: 16, weight: .heavy, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(status.color)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            Text(status.shortTag ?? "—")
                .font(.system(size: 8.5, weight: .black, design: .rounded))
                .tracking(0.6)
                .foregroundStyle(status == .none ? Color.secondary.opacity(0.6) : status.color)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .padding(.horizontal, 6)
        .background(status.pillTint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(status == .none ? Color.white.opacity(0.08) : status.color.opacity(0.45), lineWidth: 0.8)
        )
    }

    // MARK: - Tire & Lap Card

    private func tireAndLapCard(tire: TireInfo?, entry: DriverTimingEntry?) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                HStack(spacing: 10) {
                    TireCompoundBadge(compound: tire?.compound ?? .unknown, size: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tire?.compound.label ?? "UNKNOWN")
                            .font(.system(size: 13, weight: .black, design: .rounded))
                        Text(tire.map { "AGE \($0.ageLaps)L · STINT \($0.stintNumber)" } ?? "NO STINT DATA")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .trailing, spacing: 2) {
                    Text("PIT STOPS")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .tracking(0.6)
                        .foregroundStyle(.secondary)
                    Text("\(entry?.pitStops ?? 0)")
                        .font(.system(size: 22, weight: .black, design: .rounded))
                        .monospacedDigit()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(PitWallPalette.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            Divider()
                .overlay(Color.white.opacity(0.10))

            HStack(spacing: 12) {
                lapStat(title: "LAST LAP", value: TimingFormatter.formatLapTime(entry?.lastLapTime))
                Divider().frame(height: 28).overlay(Color.white.opacity(0.10))
                lapStat(title: "BEST LAP", value: TimingFormatter.formatLapTime(entry?.bestLapTime))
                if let entry {
                    Divider().frame(height: 28).overlay(Color.white.opacity(0.10))
                    lapStat(title: "GAP", value: entry.gapToLeader)
                }
            }
        }
        .padding(14)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private func lapStat(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .tracking(0.6)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Empty Selection State

    private var emptySelectionView: some View {
        ScrollView(.vertical) {
            VStack(spacing: 18) {
                VStack(spacing: 8) {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .font(.system(size: 40, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("Driver Telemetry Inspector")
                        .font(.title3.weight(.bold))
                    Text("Choose a car below or tap any driver on the 3D track or timing tower to stream live gauges.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 20)
                .padding(.horizontal, 12)

                if orderedDrivers.isEmpty {
                    ContentUnavailableView(
                        "No Drivers Loaded",
                        systemImage: "person.2.slash",
                        description: Text("Load a session or connect live telemetry to inspect drivers.")
                    )
                    .padding(.top, 16)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 10)], spacing: 10) {
                        ForEach(orderedDrivers) { driver in
                            driverQuickPickCard(driver: driver)
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    private func driverQuickPickCard(driver: DriverInfo) -> some View {
        let teamColor = Color(pitWallRGB: driver.teamColorRGB)
        let pos = store.timingSnapshot.positions.first { $0.driverNumber == driver.driverNumber }?.position

        return Button {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) {
                store.selectDriver(driver.driverNumber)
            }
        } label: {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(teamColor)
                    .frame(width: 4, height: 32)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(driver.acronym)
                            .font(.system(size: 14, weight: .black, design: .rounded))
                        if let pos {
                            Text("P\(pos)")
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("#\(driver.driverNumber)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 54)
            .background(PitWallPalette.cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(teamColor.opacity(0.32), lineWidth: 0.9)
            )
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    // MARK: - Helpers

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(PitWallPalette.cardFill)
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(PitWallPalette.cardStroke, lineWidth: 0.8)
    }

    private func cycleDriver(step: Int) {
        let list = orderedDrivers
        guard !list.isEmpty else { return }
        guard let currentNumber = store.selectedDriverNumber,
              let index = list.firstIndex(where: { $0.driverNumber == currentNumber }) else {
            store.selectDriver(list.first?.driverNumber)
            return
        }
        let nextIndex = (index + step + list.count) % list.count
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
            store.selectDriver(list[nextIndex].driverNumber)
        }
    }
}

// MARK: - Speed Arc Gauge

@MainActor
private struct SpeedArcGaugeView: View {
    let speed: Int?
    let teamColor: Color
    private static let maxSpeed: Double = 360.0
    private static let arcFraction: CGFloat = 0.72

    private var fraction: CGFloat {
        guard let speed else { return 0 }
        return CGFloat(min(max(Double(speed) / Self.maxSpeed, 0), 1))
    }

    var body: some View {
        VStack(spacing: 2) {
            ZStack {
                // Background track arc
                Circle()
                    .trim(from: 0, to: Self.arcFraction)
                    .stroke(
                        Color.white.opacity(0.12),
                        style: StrokeStyle(lineWidth: 13, lineCap: .round)
                    )
                    .rotationEffect(.degrees(140.4))

                // Active speed sweep arc
                Circle()
                    .trim(from: 0, to: Self.arcFraction * fraction)
                    .stroke(
                        AngularGradient(
                            colors: [
                                teamColor,
                                PitWallPalette.replayBlue,
                                PitWallPalette.throttleGreen,
                                PitWallPalette.slowerYellow,
                                PitWallPalette.brakeRed
                            ],
                            center: .center,
                            startAngle: .degrees(0),
                            endAngle: .degrees(260)
                        ),
                        style: StrokeStyle(lineWidth: 13, lineCap: .round)
                    )
                    .rotationEffect(.degrees(140.4))
                    .shadow(color: teamColor.opacity(fraction > 0.1 ? 0.45 : 0), radius: 8)
                    .animation(.spring(response: 0.18, dampingFraction: 0.85), value: fraction)

                // Center readout
                VStack(spacing: 0) {
                    Text(speed.map(String.init) ?? "—")
                        .font(.system(size: 40, weight: .black, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Text("KM/H")
                        .font(.system(size: 11, weight: .black, design: .rounded))
                        .tracking(1.2)
                        .foregroundStyle(.secondary)
                }
                .offset(y: 4)
            }
            .frame(width: 152, height: 148)

            HStack {
                Text("0")
                Spacer()
                Text("180")
                Spacer()
                Text("360")
            }
            .font(.system(size: 10, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Speed")
        .accessibilityValue(speed.map { "\($0) kilometers per hour" } ?? "Unavailable")
    }
}

// MARK: - Gear & 10-Segment LED RPM Tile

@MainActor
private struct GearAndRPMTile: View {
    let gear: Int?
    let rpm: Int?
    private static let segmentCount = 10
    private static let minRPM = 4_000.0
    private static let maxRPM = 13_500.0

    private var gearText: String {
        guard let gear else { return "—" }
        return gear <= 0 ? "N" : "\(min(gear, 8))"
    }

    private var litSegments: Int {
        guard let rpm, rpm > 0 else { return 0 }
        let normalized = min(max((Double(rpm) - Self.minRPM) / (Self.maxRPM - Self.minRPM), 0), 1)
        return Int((normalized * Double(Self.segmentCount)).rounded())
    }

    private func segmentColor(index: Int) -> Color {
        if index < 4 { return PitWallPalette.throttleGreen }
        if index < 7 { return PitWallPalette.slowerYellow }
        if index < 9 { return PitWallPalette.brakeRed }
        return PitWallPalette.fastestPurple
    }

    var body: some View {
        VStack(spacing: 10) {
            Text("GEAR")
                .font(.system(size: 10, weight: .black, design: .rounded))
                .tracking(1.0)
                .foregroundStyle(.secondary)

            Text(gearText)
                .font(.system(size: 64, weight: .black, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(gear == 0 ? PitWallPalette.drsAvailableAmber : Color.primary)
                .contentTransition(.numericText())
                .frame(height: 68)

            // 10-segment LED RPM bar
            HStack(spacing: 3) {
                ForEach(0..<Self.segmentCount, id: \.self) { index in
                    let isLit = index < litSegments
                    let color = segmentColor(index: index)
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(isLit ? color : Color.white.opacity(0.12))
                        .frame(height: 14)
                        .shadow(color: isLit ? color.opacity(0.7) : .clear, radius: 4)
                }
            }
            .animation(.easeOut(duration: 0.08), value: litSegments)

            HStack(spacing: 4) {
                Text(PitWallUIFormatter.formatRPM(rpm ?? 0))
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle((rpm ?? 0) > 0 ? Color.primary : Color.secondary)
                Text("RPM")
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Gear and RPM")
        .accessibilityValue("Gear \(gearText), \(rpm.flatMap { $0 > 0 ? "\($0) RPM" : nil } ?? "RPM unavailable")")
    }
}

// MARK: - Throttle / Brake Meter

@MainActor
private struct PedalMeterView: View {
    let title: String
    let percent: Int?
    let color: Color

    private var clampedPercent: Int {
        guard let percent else { return 0 }
        return min(max(percent, 0), 100)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.system(size: 10, weight: .black, design: .rounded))
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(percent != nil ? "\(clampedPercent)%" : "—")
                    .font(.system(size: 15, weight: .black, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(percent != nil ? color : Color.secondary)
            }

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.11))
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [color.opacity(0.75), color],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(0, geometry.size.width * CGFloat(clampedPercent) / 100.0))
                        .shadow(color: clampedPercent > 5 ? color.opacity(0.55) : .clear, radius: 5)
                        .animation(.easeOut(duration: 0.08), value: clampedPercent)
                }
            }
            .frame(height: 12)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(percent != nil ? "\(clampedPercent) percent" : "Unavailable")
    }
}

// MARK: - DRS Capsule

@MainActor
private struct DRSStatusCapsuleView: View {
    let frame: TelemetryFrame?
    @State private var isPulsing = false

    private var stateLabel: String {
        frame?.drsDisplayState ?? "OFF"
    }

    private var isOpen: Bool {
        frame?.isDRSActive ?? false
    }

    private var isAvailable: Bool {
        frame?.isDRSEligible ?? false
    }

    private var tint: Color {
        if isOpen { return PitWallPalette.drsOpenGreen }
        if isAvailable { return PitWallPalette.drsAvailableAmber }
        return Color.white.opacity(0.35)
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isOpen ? "wind" : (isAvailable ? "dot.radiowaves.left.and.right" : "minus.circle"))
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(isOpen || isAvailable ? tint : Color.secondary)

            Text("DRS")
                .font(.system(size: 11, weight: .black, design: .rounded))
                .tracking(1.1)
                .foregroundStyle(.secondary)

            Spacer()

            Text(stateLabel)
                .font(.system(size: 12, weight: .black, design: .rounded))
                .tracking(1.0)
                .foregroundStyle(isOpen ? Color.black.opacity(0.88) : (isAvailable ? tint : Color.secondary))
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(isOpen ? tint : (isAvailable ? tint.opacity(isPulsing ? 0.34 : 0.16) : Color.white.opacity(0.08)))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(tint.opacity(isOpen ? 1.0 : (isAvailable ? 0.78 : 0.25)), lineWidth: 1)
                )
                .shadow(color: isOpen ? tint.opacity(0.75) : (isAvailable ? tint.opacity(isPulsing ? 0.55 : 0.15) : .clear), radius: 8)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            Capsule()
                .fill(isOpen ? tint.opacity(0.14) : Color.white.opacity(0.05))
        )
        .overlay(
            Capsule()
                .strokeBorder(isOpen ? tint.opacity(0.55) : Color.white.opacity(0.10), lineWidth: 0.9)
        )
        .onAppear { updatePulse() }
        .onChange(of: isAvailable) { _, _ in updatePulse() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("DRS status \(stateLabel)")
    }

    private func updatePulse() {
        if isAvailable {
            withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
                isPulsing = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.2)) {
                isPulsing = false
            }
        }
    }
}

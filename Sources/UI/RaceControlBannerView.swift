import PitWallShared
import SwiftUI

@MainActor
public struct RaceControlBannerView: View {
    private let messages: [RaceControlMessage]
    private let flagStatus: TrackFlagStatus

    @State private var isExpanded = false

    public init(
        messages: [RaceControlMessage],
        flagStatus: TrackFlagStatus
    ) {
        self.messages = messages
        self.flagStatus = flagStatus
    }

    private var latestMessage: RaceControlMessage? {
        messages.first
    }

    private var recentMessages: [RaceControlMessage] {
        Array(messages.prefix(8))
    }

    public var body: some View {
        Button {
            isExpanded.toggle()
        } label: {
            HStack(spacing: 12) {
                flagBadge

                Rectangle()
                    .fill(Color.white.opacity(0.16))
                    .frame(width: 1, height: 26)

                if let msg = latestMessage {
                    HStack(spacing: 8) {
                        Image(systemName: categoryIcon(for: msg.category))
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle((msg.flag ?? flagStatus).color)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                if let lap = msg.lapNumber {
                                    chip("LAP \(lap)", color: .white.opacity(0.75))
                                }
                                if let driver = msg.driverNumber {
                                    chip("CAR #\(driver)", color: PitWallPalette.replayBlue)
                                }
                                if let sector = msg.sector {
                                    chip("S\(sector)", color: PitWallPalette.drsAvailableAmber)
                                }
                            }
                            Text(msg.message)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "radio.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(flagStatus.isAlertActive ? flagStatus.label : "Race Control — Track Clear")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary.opacity(0.86))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 4) {
                    if !messages.isEmpty {
                        Text("\(min(messages.count, 8))")
                            .font(.system(size: 11, weight: .black, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 50)
            .background(
                Capsule()
                    .fill(flagStatus.isAlertActive ? flagStatus.accentTint : Color.white.opacity(0.05))
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        flagStatus.isAlertActive ? flagStatus.color.opacity(0.55) : PitWallPalette.cardStroke,
                        lineWidth: flagStatus.isAlertActive ? 1.1 : 0.8
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .glassBackgroundEffect(in: Capsule())
        .popover(isPresented: $isExpanded, arrowEdge: .bottom) {
            historyPopover
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.82), value: flagStatus)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: latestMessage?.id)
        .accessibilityLabel(bannerAccessibilityLabel)
        .accessibilityHint("Tap to view recent race control messages")
    }

    // MARK: - Subviews

    private var flagBadge: some View {
        HStack(spacing: 5) {
            if flagStatus.isCritical {
                PitWallPulseDot(color: flagStatus.color, diameter: 7, isActive: true)
            } else {
                Image(systemName: flagStatus.symbolName)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(flagStatus.color)
            }
            Text(flagStatus.shortLabel)
                .font(.system(size: 11, weight: .black, design: .rounded))
                .tracking(0.8)
                .foregroundStyle(flagStatus == .chequered ? Color.primary : flagStatus.color)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(flagStatus.color.opacity(0.18), in: Capsule())
        .overlay(Capsule().strokeBorder(flagStatus.color.opacity(0.5), lineWidth: 0.8))
    }

    private var historyPopover: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("FIA Race Control", systemImage: "flag.2.crossed.fill")
                    .font(.system(size: 14, weight: .heavy, design: .rounded))
                Spacer()
                Text("\(recentMessages.count) RECENT")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()
                .overlay(Color.white.opacity(0.12))

            if recentMessages.isEmpty {
                ContentUnavailableView(
                    "No Messages",
                    systemImage: "radio",
                    description: Text("FIA race control updates will appear here.")
                )
                .frame(height: 180)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(recentMessages) { msg in
                            messageRow(msg)
                        }
                    }
                    .padding(14)
                }
                .frame(maxHeight: 360)
            }
        }
        .frame(width: 420)
    }

    private func messageRow(_ msg: RaceControlMessage) -> some View {
        let rowColor = (msg.flag ?? .green).color
        return HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(msg.flag != nil ? rowColor : Color.white.opacity(0.28))
                .frame(width: 3)
                .padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: categoryIcon(for: msg.category))
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(msg.flag != nil ? rowColor : Color.secondary)

                    Text(PitWallUIFormatter.formatWallClock(msg.date))
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)

                    if let lap = msg.lapNumber {
                        chip("L\(lap)", color: .white.opacity(0.8))
                    }
                    if let driver = msg.driverNumber {
                        chip("CAR #\(driver)", color: PitWallPalette.replayBlue)
                    }
                    if let sector = msg.sector {
                        chip("S\(sector)", color: PitWallPalette.drsAvailableAmber)
                    }
                    Spacer()
                    if let flag = msg.flag {
                        Text(flag.shortLabel)
                            .font(.system(size: 9, weight: .black, design: .rounded))
                            .foregroundStyle(flag.color)
                    }
                }

                Text(msg.message)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.95))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .background(PitWallPalette.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(msg.flag != nil ? rowColor.opacity(0.35) : Color.white.opacity(0.08), lineWidth: 0.8)
        )
    }

    private func chip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .black, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.18), in: Capsule())
    }

    private func categoryIcon(for category: String) -> String {
        let normalized = category.uppercased()
        if normalized.contains("SAFETY") { return "car.fill" }
        if normalized.contains("FLAG") { return "flag.fill" }
        if normalized.contains("DRS") { return "wind" }
        if normalized.contains("PENALTY") || normalized.contains("INVESTIGATION") || normalized.contains("STEWARD") {
            return "exclamationmark.shield.fill"
        }
        if normalized.contains("TRACK") { return "road.lanes" }
        if normalized.contains("WEATHER") || normalized.contains("RAIN") { return "cloud.rain.fill" }
        return "radio.fill"
    }

    private var bannerAccessibilityLabel: String {
        if let msg = latestMessage {
            return "\(flagStatus.label). \(msg.message)"
        }
        return flagStatus.label
    }
}

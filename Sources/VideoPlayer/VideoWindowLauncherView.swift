import Foundation
import PitWallShared
import SwiftUI

/// Control panel for spawning the Main World Feed and any number of Driver Onboard spatial windows
/// around the 3D tabletop track.
///
/// Uses `@Environment(\.openWindow)` targeting `PitWallConstants.videoFeedWindowID` (`"video-feed"`).
public struct VideoWindowLauncherView: View {
    public let drivers: [DriverInfo]
    public let f1TVBaseURL: URL
    /// Optional observer invoked with the exact `VideoFeedConfig` passed to `openWindow`.
    /// Callers should avoid calling `openWindow` with a new `UUID` inside this closure to prevent duplicate windows.
    public let onOpenFeed: ((VideoFeedConfig) -> Void)?

    @Environment(\.openWindow) private var openWindow

    @State private var searchText: String = ""
    @State private var customURLDraft: String = ""
    @State private var showCustomURLPopover: Bool = false
    @State private var urlError: String?
    @State private var showClearSessionConfirm: Bool = false
    @State private var sessionClearedBanner: Bool = false

    public init(
        drivers: [DriverInfo],
        f1TVBaseURL: URL = PitWallConstants.defaultF1TVURL,
        onOpenFeed: ((VideoFeedConfig) -> Void)? = nil
    ) {
        self.drivers = drivers
        self.f1TVBaseURL = f1TVBaseURL
        self.onOpenFeed = onOpenFeed
    }

    private var filteredDrivers: [DriverInfo] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return drivers }
        return drivers.filter { driver in
            driver.acronym.lowercased().contains(query)
                || driver.fullName.lowercased().contains(query)
                || driver.teamName.lowercased().contains(query)
                || "\(driver.driverNumber)".contains(query)
        }
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerSection
                mainFeedSection
                driverOnboardsSection
            }
            .padding(20)
        }
    }

    // MARK: - Sections

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "rectangle.stack.badge.play")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.red)
                .frame(width: 36, height: 36)
                .background(.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text("Multi-Window Video")
                    .font(.headline)
                Text("Sign into F1 TV once — cookies and session state are shared across every spawned feed window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                showClearSessionConfirm = true
            } label: {
                Image(systemName: "rectangle.portrait.and.arrow.right")
                    .font(.subheadline)
            }
            .buttonStyle(.bordered)
            .help("Clear shared F1 TV cookies and session data")
            .confirmationDialog(
                "Sign Out of All Video Windows?",
                isPresented: $showClearSessionConfirm,
                titleVisibility: .visible
            ) {
                Button("Clear F1 TV Session Data", role: .destructive) {
                    Task {
                        await SharedWebDataStoreProvider.shared.clearSessionData()
                        sessionClearedBanner = true
                        try? await Task.sleep(for: .seconds(2.5))
                        sessionClearedBanner = false
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Clears shared WebKit cookies, cache, and localStorage across every spawned broadcast and onboard window.")
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if sessionClearedBanner {
                Text("Session cleared")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
                    .padding(.top, 4)
            }
        }
    }

    private var mainFeedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Primary Broadcast")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Button {
                    launch(.mainBroadcast(url: f1TVBaseURL))
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "tv.fill")
                            .font(.title3)
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(Color(red: 0.90, green: 0.16, blue: 0.18), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Spawn World Feed")
                                .font(.subheadline.weight(.semibold))
                            Text(f1TVBaseURL.host ?? "F1 TV")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .padding(14)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 10) {
                Button {
                    let testHLS = VideoFeedConfig(
                        title: "Sample HLS Test Stream",
                        feedType: .customURL(VideoStreamURLClassifier.sampleHLSStreamURL),
                        url: VideoStreamURLClassifier.sampleHLSStreamURL,
                        isLocalFallback: true,
                        isMuted: false
                    )
                    launch(testHLS)
                } label: {
                    Label("Test HLS Stream", systemImage: "play.rectangle")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    let localPlaceholder = VideoFeedConfig(
                        title: "Offline Test Feed",
                        feedType: .timingChannel,
                        url: URL(fileURLWithPath: "/nonexistent/pitwall-placeholder.mp4"),
                        isLocalFallback: true,
                        isMuted: true
                    )
                    launch(localPlaceholder)
                } label: {
                    Label("Offline Placeholder", systemImage: "tv.and.mediabox")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    customURLDraft = ""
                    urlError = nil
                    showCustomURLPopover = true
                } label: {
                    Label("Custom URL", systemImage: "link.badge.plus")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .popover(isPresented: $showCustomURLPopover) {
                    customURLPopover
                }
            }
        }
    }

    private var driverOnboardsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Driver Onboards")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Muted by default")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            if drivers.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "person.2.slash")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    Text("No drivers loaded yet.")
                        .font(.subheadline.weight(.medium))
                    Text("Load a session to spawn dedicated driver onboard windows.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(20)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                if drivers.count > 8 {
                    TextField("Filter by driver, number, or team", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 156, maximum: 220), spacing: 10)],
                    spacing: 10
                ) {
                    ForEach(filteredDrivers) { driver in
                        driverOnboardButton(for: driver)
                    }
                }
            }
        }
    }

    private func driverOnboardButton(for driver: DriverInfo) -> some View {
        let teamColor = VideoPlayerTheme.color(from: driver.teamColorRGB)
        return Button {
            launch(.driverOnboard(driver: driver, url: f1TVBaseURL))
        } label: {
            HStack(spacing: 10) {
                Text("\(driver.driverNumber)")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(teamColor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 1) {
                    Text(driver.acronym)
                        .font(.subheadline.weight(.bold))
                    Text(driver.teamName.isEmpty ? driver.fullName : driver.teamName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Image(systemName: "plus.rectangle.on.rectangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(teamColor.opacity(0.35), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help("Open \(driver.fullName) (#\(driver.driverNumber)) onboard window")
    }

    private var customURLPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Spawn Custom Stream")
                .font(.headline)

            TextField("https://... (HLS .m3u8, MP4, or web URL)", text: $customURLDraft)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)

            if let urlError {
                Text(urlError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("Cancel") {
                    showCustomURLPopover = false
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("Open Window") {
                    guard let parsed = VideoStreamURLClassifier.normalizedURL(from: customURLDraft) else {
                        urlError = "Enter a valid http(s):// or file:// URL."
                        return
                    }
                    showCustomURLPopover = false
                    let config = VideoFeedConfig(
                        title: parsed.host ?? parsed.lastPathComponent,
                        feedType: .customURL(parsed),
                        url: parsed,
                        isLocalFallback: VideoStreamURLClassifier.isDirectMediaURL(parsed),
                        isMuted: false
                    )
                    launch(config)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(width: 340)
    }

    // MARK: - Window Spawning

    private func launch(_ config: VideoFeedConfig) {
        if case .mainBroadcast = config.feedType {
            openWindow(id: PitWallConstants.mainWorldFeedWindowID)
        } else {
            openWindow(id: PitWallConstants.videoFeedWindowID, value: config)
        }
        onOpenFeed?(config)
    }
}

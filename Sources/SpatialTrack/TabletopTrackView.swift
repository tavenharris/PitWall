import Spatial
import Foundation
import PitWallShared
import QuartzCore
import RealityKit
import SwiftUI
import simd

// MARK: - Scene Controller

@MainActor
final class TabletopSceneController {
    let tabletopRoot = Entity()
    let trackContainer = Entity()
    let carsContainer = Entity()

    var provider: CarPositionProvider
    var carEntities: [Int: CarMarkerEntity] = [:]

    private var volumeBounds: BoundingBox?
    private var trackBounds: BoundingBox?
    var loadedCircuitSignature: String?
    var loadedDriverSignatures: [String] = []
    var lastGlobalFlag: TrackFlagStatus?
    var lastSectorFlags: [Int: TrackFlagStatus] = [:]
    var lastSelectedDriver: Int?

    weak var boundScene: RealityKit.Scene?
    var sceneSubscription: EventSubscription?

    // Spatial manipulation state (mutated directly on tabletopRoot without triggering SwiftUI re-renders).
    var committedYaw: Float = 0.0
    var committedPitch: Float = 0.0
    var committedScale: Float = 1.0
    private var gestureScale: Float = 1.0
    var isDragging = false
    var isMagnifying = false

    static let minPitch: Float = -0.35
    static let maxPitch: Float = 0.55
    static let minScale: Float = 0.55
    static let maxScale: Float = 2.50

    init() {
        tabletopRoot.name = "pitwall_tabletop_root"
        trackContainer.name = "pitwall_track_container"
        carsContainer.name = "pitwall_cars_container"

        provider = CarPositionProvider(normalizer: TrackCoordinateNormalizer(points: []))

        tabletopRoot.addChild(trackContainer)
        tabletopRoot.addChild(carsContainer)
        applyTransform(yaw: committedYaw, pitch: committedPitch, scale: committedScale)
    }

    func applyTransform(yaw: Float, pitch: Float, scale: Float) {
        let clampedPitch = SpatialMath.clamp(pitch, Self.minPitch, Self.maxPitch)
        let clampedScale = SpatialMath.clamp(scale, Self.minScale, Self.maxScale)

        // Apply yaw on world +Y (turntable), then pitch on world +X (always tilts toward/away from viewer).
        let yawQuat = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
        let pitchQuat = simd_quatf(angle: clampedPitch, axis: SIMD3<Float>(1, 0, 0))
        tabletopRoot.orientation = pitchQuat * yawQuat
        gestureScale = clampedScale
        alignTrackToVolume()
    }

    func updateVolumeBounds(_ bounds: BoundingBox) {
        let size = bounds.extents
        guard size.x > 0, size.y > 0, size.z > 0, simd_length_squared(size).isFinite,
              bounds.min.y.isFinite,
              size != volumeBounds?.extents || bounds.min.y != volumeBounds?.min.y else { return }
        volumeBounds = bounds
        alignTrackToVolume()
    }

    // visionOS places the move bar at the volume edge. Keep the lowest corner of
    // the transformed track flush with that edge, including after tilt and zoom.
    private func alignTrackToVolume() {
        guard let volume = volumeBounds, let track = trackBounds else { return }
        // Project the static circuit bounds onto the volume axes. Moving cars
        // must never cause the board to resize or drift.
        let rotation = simd_float3x3(tabletopRoot.orientation)
        let axes = simd_float3x3(abs(rotation.columns.0), abs(rotation.columns.1), abs(rotation.columns.2))
        let footprint = axes * track.extents
        guard footprint.x > 0, footprint.y > 0, footprint.z > 0 else { return }
        let available = volume.extents / footprint
        let inset: Float = 0.012
        let fit = min(available.x, available.y, available.z) * (1 - 2 * inset)
        let scale = fit * gestureScale
        guard scale.isFinite else { return }

        // Scene X/Z are centered at zero even when the converted frame's Z
        // origin shifts after attachment. Put unused depth behind the map.
        let half = footprint * scale * 0.5
        let front = volume.extents.z * (0.5 - inset)
        let center = SIMD3<Float>(0, min(volume.min.y + half.y, volume.center.y),
                                  max(0, front - half.z))
        tabletopRoot.scale = SIMD3<Float>(repeating: scale)
        tabletopRoot.position = center - (rotation * track.center) * scale
    }

    func bindSceneIfAvailable() {
        guard let scene = tabletopRoot.scene else { return }
        if boundScene !== scene {
            if let old = boundScene {
                CarTelemetryRegistry.shared.unregister(for: old)
            }
            boundScene = scene
            CarTelemetryRegistry.shared.register(provider: provider, for: scene)
        }
    }

    func unbindScene() {
        sceneSubscription?.cancel()
        sceneSubscription = nil
        if let old = boundScene {
            CarTelemetryRegistry.shared.unregister(for: old)
            boundScene = nil
        }
    }

    func rebuildTrackIfNeeded<Store: TelemetryStore>(store: Store) {
        guard let circuit = store.circuit else {
            if loadedCircuitSignature != nil {
                clearChildren(of: trackContainer)
                loadedCircuitSignature = nil
                lastGlobalFlag = nil
                lastSectorFlags = [:]
                provider.normalizer = TrackCoordinateNormalizer(points: [])
                provider.resetClockAnchor()
            }
            return
        }

        let signature = "\(circuit.circuitKey)_\(circuit.year)_\(circuit.trackPoints.count)_\(circuit.corners.count)_\(circuit.marshalSectors.count)"
        guard signature != loadedCircuitSignature else { return }

        clearChildren(of: trackContainer)
        let built = TrackMeshBuilder.buildTrack(circuit: circuit)
        trackContainer.addChild(built.rootEntity)

        // Gently center the vertical elevation mass so elevated circuits sit cleanly inside the volume.
        let verticalCenterOffset = -built.normalizer.maxNormalizedElevation * 0.42
        trackContainer.position = SIMD3<Float>(0, verticalCenterOffset, 0)
        carsContainer.position = SIMD3<Float>(0, verticalCenterOffset, 0)

        // Measure only on circuit changes, never on per-frame car updates.
        var bounds = trackContainer.visualBounds(relativeTo: tabletopRoot)
        // Reserve room for the selected driver tag above the highest turn.
        bounds.max.y = max(bounds.max.y, verticalCenterOffset + built.normalizer.maxNormalizedElevation + 0.065)
        trackBounds = bounds
        alignTrackToVolume()
        provider.normalizer = built.normalizer
        provider.resetClockAnchor()

        loadedCircuitSignature = signature
        lastGlobalFlag = nil
        lastSectorFlags = [:]

        // Reset car heading continuity across circuit switches.
        for marker in carEntities.values {
            if var comp = marker.components[CarDriverComponent.self] {
                comp.hasValidPosition = false
                marker.components.set(comp)
            }
        }
    }

    func syncDriversIfNeeded(drivers: [DriverInfo], selectedDriverNumber: Int?) {
        let signatures = drivers.map { "\($0.driverNumber)_\($0.acronym)_\($0.normalizedHex)" }
        guard signatures != loadedDriverSignatures else { return }

        let newIDs = Set(drivers.map(\.driverNumber))
        let existingIDs = Set(carEntities.keys)

        // Remove drivers no longer in session.
        for removedID in existingIDs.subtracting(newIDs) {
            carEntities[removedID]?.removeFromParent()
            carEntities.removeValue(forKey: removedID)
        }

        // Create or rebuild changed drivers.
        for driver in drivers {
            if let existing = carEntities[driver.driverNumber],
               existing.driver.acronym == driver.acronym,
               existing.driver.normalizedHex == driver.normalizedHex {
                continue
            }
            existingRemoval(driverNumber: driver.driverNumber)
            let marker = CarMarkerEntity(driver: driver)
            marker.isEnabled = false
            marker.setSelected(driver.driverNumber == selectedDriverNumber)
            carsContainer.addChild(marker)
            carEntities[driver.driverNumber] = marker
        }

        loadedDriverSignatures = signatures
        lastSelectedDriver = selectedDriverNumber
    }

    private func existingRemoval(driverNumber: Int) {
        carEntities[driverNumber]?.removeFromParent()
        carEntities.removeValue(forKey: driverNumber)
    }

    func syncFlagsIfNeeded(snapshot: TimingSnapshot) {
        guard loadedCircuitSignature != nil else { return }
        if lastGlobalFlag == snapshot.flagStatus && lastSectorFlags == snapshot.sectorFlags {
            return
        }
        TrackMeshBuilder.updateSectorFlags(
            snapshot.sectorFlags,
            globalFlag: snapshot.flagStatus,
            on: trackContainer
        )
        lastGlobalFlag = snapshot.flagStatus
        lastSectorFlags = snapshot.sectorFlags
    }

    func syncSelectionIfNeeded(selectedDriverNumber: Int?) {
        guard selectedDriverNumber != lastSelectedDriver else { return }
        if let old = lastSelectedDriver, let oldMarker = carEntities[old] {
            oldMarker.setSelected(false)
        }
        if let next = selectedDriverNumber, let nextMarker = carEntities[next] {
            nextMarker.setSelected(true)
        }
        lastSelectedDriver = selectedDriverNumber
    }

    private func clearChildren(of entity: Entity) {
        for child in Array(entity.children) {
            child.removeFromParent()
        }
    }
}

// MARK: - Tabletop Track View

/// Interactive 3D volumetric F1 tabletop track view rendered with RealityKit.
public struct TabletopTrackView<Store: TelemetryStore>: View {
    public let store: Store
    public let onSelectDriver: ((Int?) -> Void)?

    @State private var controller = TabletopSceneController()

    private let onYaw: (Float) -> Void

    public init(store: Store, onYaw: @escaping (Float) -> Void = { _ in }, onSelectDriver: ((Int?) -> Void)? = nil) {
        self.store = store
        self.onYaw = onYaw
        self.onSelectDriver = onSelectDriver
    }

    private var visibleDrivers: [DriverInfo] {
        let retired = Set(store.timingSnapshot.positions.filter(\.isRetired).map(\.driverNumber))
        return store.drivers.filter { !retired.contains($0.driverNumber) }
    }

    public var body: some View {
        GeometryReader3D { geometry in
            trackScene(in: geometry.frame(in: .local))
        }
    }

    private func trackScene(in volumeFrame: Rect3D) -> some View {
        RealityView { content in
            controller.updateVolumeBounds(content.convert(volumeFrame, from: .local, to: .scene))
            CarTelemetrySystem.registerIfNeeded()
            wireProvider(to: store)

            // Soft overhead directional fill so beveled curbs & metallic F1 cars gleam crisply.
            let lightEntity = Entity()
            lightEntity.name = "tabletop_key_light"
            let directional = DirectionalLightComponent(
                color: UIColor(red: 0.96, green: 0.98, blue: 1.0, alpha: 1.0),
                intensity: 1450
            )
            lightEntity.components.set(directional)
            lightEntity.look(at: .zero, from: SIMD3<Float>(0.65, 1.35, 0.95), relativeTo: nil)
            content.add(lightEntity)

            content.add(controller.tabletopRoot)

            controller.rebuildTrackIfNeeded(store: store)
            controller.syncDriversIfNeeded(
                drivers: visibleDrivers,
                selectedDriverNumber: store.selectedDriverNumber
            )
            controller.syncFlagsIfNeeded(snapshot: store.timingSnapshot)
            controller.syncSelectionIfNeeded(selectedDriverNumber: store.selectedDriverNumber)
            controller.bindSceneIfAvailable()

            // Ensure binding succeeds even if `tabletopRoot.scene` attaches on the first rendered frame.
            let sceneController = controller
            sceneController.sceneSubscription = content.subscribe(to: SceneEvents.Update.self) { [weak sceneController] _ in
                MainActor.assumeIsolated {
                    sceneController?.bindSceneIfAvailable()
                }
            }
        } update: { content in
            controller.updateVolumeBounds(content.convert(volumeFrame, from: .local, to: .scene))
            wireProvider(to: store)
            controller.bindSceneIfAvailable()
            controller.rebuildTrackIfNeeded(store: store)
            controller.syncDriversIfNeeded(
                drivers: visibleDrivers,
                selectedDriverNumber: store.selectedDriverNumber
            )
            controller.syncFlagsIfNeeded(snapshot: store.timingSnapshot)
            controller.syncSelectionIfNeeded(selectedDriverNumber: store.selectedDriverNumber)
        }
        .onAppear { onYaw(controller.committedYaw) }
        .gesture(carSelectionTapGesture)
        .simultaneousGesture(tabletopManipulationGesture)
        .task {
            await runPlaybackClockLoop()
        }
        .onDisappear {
            controller.unbindScene()
        }
    }

    // MARK: - Provider Wiring

    private func wireProvider(to store: Store) {
        controller.provider.positionLookup = { [weak store] driverNumber, timestamp in
            store?.interpolatedPosition(for: driverNumber, at: timestamp)
        }
        controller.provider.clockSnapshot = { [weak store] in
            store?.syncClock ?? SyncClockState()
        }
    }

    // MARK: - Smooth Playback Clock Loop

    /// Advances the store replay clock at ~25Hz outside SwiftUI body evaluation while
    /// `CarTelemetrySystem` smoothly extrapolates car positions at the full ~90fps display rate.
    private func runPlaybackClockLoop() async {
        var lastTick = CACurrentMediaTime()
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(40))
            if Task.isCancelled { break }
            let now = CACurrentMediaTime()
            let dt = min(max(now - lastTick, 0), 0.25)
            lastTick = now

            if store.syncClock.playbackMode.isLive || store.syncClock.isPlaying {
                store.advanceClock(by: dt)
            } else {
                controller.provider.resetClockAnchor()
            }
        }
    }

    // MARK: - Spatial Gestures

    private var tabletopManipulationGesture: some Gesture {
        let drag = DragGesture(minimumDistance: 8)
            .onChanged { value in
                controller.isDragging = true
                let yaw = controller.committedYaw + Float(value.translation.width) * 0.0085
                let pitch = SpatialMath.clamp(
                    controller.committedPitch + Float(value.translation.height) * 0.0065,
                    TabletopSceneController.minPitch,
                    TabletopSceneController.maxPitch
                )
                onYaw(yaw)
                controller.applyTransform(yaw: yaw, pitch: pitch, scale: controller.committedScale)
            }
            .onEnded { value in
                controller.committedYaw += Float(value.translation.width) * 0.0085
                onYaw(controller.committedYaw)
                controller.committedPitch = SpatialMath.clamp(
                    controller.committedPitch + Float(value.translation.height) * 0.0065,
                    TabletopSceneController.minPitch,
                    TabletopSceneController.maxPitch
                )
                controller.applyTransform(
                    yaw: controller.committedYaw,
                    pitch: controller.committedPitch,
                    scale: controller.committedScale
                )
                controller.isDragging = false
            }

        let magnify = MagnifyGesture()
            .onChanged { value in
                controller.isMagnifying = true
                let scale = SpatialMath.clamp(
                    controller.committedScale * Float(value.magnification),
                    TabletopSceneController.minScale,
                    TabletopSceneController.maxScale
                )
                controller.applyTransform(
                    yaw: controller.committedYaw,
                    pitch: controller.committedPitch,
                    scale: scale
                )
            }
            .onEnded { value in
                controller.committedScale = SpatialMath.clamp(
                    controller.committedScale * Float(value.magnification),
                    TabletopSceneController.minScale,
                    TabletopSceneController.maxScale
                )
                controller.applyTransform(
                    yaw: controller.committedYaw,
                    pitch: controller.committedPitch,
                    scale: controller.committedScale
                )
                controller.isMagnifying = false
            }

        return SimultaneousGesture(drag, magnify)
    }

    private var carSelectionTapGesture: some Gesture {
        SpatialTapGesture()
            .targetedToAnyEntity()
            .onEnded { value in
                guard let driverNumber = findDriverNumber(startingAt: value.entity) else {
                    return
                }
                store.selectDriver(driverNumber)
                onSelectDriver?(driverNumber)
            }
    }

    private func findDriverNumber(startingAt entity: Entity) -> Int? {
        var current: Entity? = entity
        while let node = current {
            if let comp = node.components[CarDriverComponent.self] {
                return comp.driverNumber
            }
            current = node.parent
        }
        return nil
    }
}

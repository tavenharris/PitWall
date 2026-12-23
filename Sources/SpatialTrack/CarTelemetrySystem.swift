import Foundation
import PitWallShared
import QuartzCore
import RealityKit
import simd

// MARK: - Weak Scene Provider Bridge

/// `@MainActor` data bridge supplying 90fps interpolated car positions and track normalization
/// to `CarTelemetrySystem` without mutating `@Observable` SwiftUI store state during rendering.
@MainActor
public final class CarPositionProvider {
    public var normalizer: TrackCoordinateNormalizer
    public var positionLookup: ((Int, Date) -> SIMD3<Float>?)?
    public var clockSnapshot: (() -> SyncClockState)?

    private var lastObservedPlaybackTime: Date?
    private var lastObservedWallTime: CFTimeInterval = 0
    private var lastObservedMode: PlaybackMode?
    private var lastObservedRate: Double = 1.0

    public init(
        normalizer: TrackCoordinateNormalizer,
        positionLookup: ((Int, Date) -> SIMD3<Float>?)? = nil,
        clockSnapshot: (() -> SyncClockState)? = nil
    ) {
        self.normalizer = normalizer
        self.positionLookup = positionLookup
        self.clockSnapshot = clockSnapshot
    }

    /// Resets the sub-tick replay extrapolation anchor (call on seek, pause, or session switch).
    public func resetClockAnchor() {
        lastObservedPlaybackTime = nil
        lastObservedWallTime = 0
        lastObservedMode = nil
    }

    /// Computes a buttery-smooth 90fps effective timestamp by interpolating forward between
    /// store `advanceClock` ticks when replay is actively playing.
    public func resolveRenderTimestamp() -> Date {
        guard let clock = clockSnapshot?() else {
            return Date()
        }

        switch clock.playbackMode {
        case .live:
            resetClockAnchor()
            return clock.effectiveTimestamp(referenceNow: Date())

        case .replay:
            guard clock.isPlaying else {
                resetClockAnchor()
                return clock.effectiveTimestamp()
            }

            let nowWall = CACurrentMediaTime()
            if lastObservedPlaybackTime != clock.currentPlaybackTime
                || lastObservedMode != clock.playbackMode
                || lastObservedRate != clock.playbackRate
            {
                lastObservedPlaybackTime = clock.currentPlaybackTime
                lastObservedWallTime = nowWall
                lastObservedMode = clock.playbackMode
                lastObservedRate = clock.playbackRate
            }

            // Cap sub-tick extrapolation window so background stalls never overshoot.
            let elapsed = min(max(nowWall - lastObservedWallTime, 0), 0.25)
            let smoothPlaybackTime = clock.currentPlaybackTime.addingTimeInterval(elapsed * clock.playbackRate)
            let delayed = smoothPlaybackTime.addingTimeInterval(clock.delayOffsetSeconds)
            if clock.sessionEndTime > clock.sessionStartTime {
                return min(max(delayed, clock.sessionStartTime), clock.sessionEndTime)
            }
            return delayed
        }
    }

    public func position(for driverNumber: Int, at timestamp: Date) -> SIMD3<Float>? {
        positionLookup?(driverNumber, timestamp)
    }
}

// MARK: - Scene Registry

/// Tracks active `CarPositionProvider` instances weakly per RealityKit `Scene`.
@MainActor
public final class CarTelemetryRegistry {
    private final class WeakBox {
        weak var value: CarPositionProvider?
        init(_ value: CarPositionProvider) {
            self.value = value
        }
    }

    public static let shared = CarTelemetryRegistry()
    private var providers: [ObjectIdentifier: WeakBox] = [:]

    private init() {}

    public func register(provider: CarPositionProvider, for scene: RealityKit.Scene) {
        pruneDeallocated()
        providers[ObjectIdentifier(scene)] = WeakBox(provider)
    }

    public func unregister(for scene: RealityKit.Scene) {
        providers.removeValue(forKey: ObjectIdentifier(scene))
    }

    public func provider(for scene: RealityKit.Scene) -> CarPositionProvider? {
        guard let box = providers[ObjectIdentifier(scene)] else { return nil }
        guard let provider = box.value else {
            providers.removeValue(forKey: ObjectIdentifier(scene))
            return nil
        }
        return provider
    }

    private func pruneDeallocated() {
        providers = providers.filter { $0.value.value != nil }
    }
}

// MARK: - RealityKit System

/// Updates miniature car transforms, heading yaw/pitch, selection halo pulse,
/// and active marshal sector warning pulses at the display refresh rate (~90fps).
public final class CarTelemetrySystem: System {
    private static let carQuery = EntityQuery(where: .has(CarDriverComponent.self))
    private static let sectorQuery = EntityQuery(where: .has(TrackSectorComponent.self))

    @MainActor private static var isRegistered = false
    private var pulsePhase: Float = 0

    /// Registers custom components and this system exactly once on the main actor.
    @MainActor
    public static func registerIfNeeded() {
        guard !isRegistered else { return }
        isRegistered = true
        CarDriverComponent.registerComponent()
        TrackSectorComponent.registerComponent()
        CarTelemetrySystem.registerSystem()
    }

    public required init(scene: RealityKit.Scene) {}

    public func update(context: SceneUpdateContext) {
        let dt = SpatialMath.clamp(Float(context.deltaTime), 0, 0.1)
        pulsePhase += dt

        // RealityKit invokes `System.update` on the main actor in visionOS 2.0.
        MainActor.assumeIsolated {
            updateCars(context: context, dt: dt)
            updateSectorMaterials(context: context, dt: dt)
        }
    }

    @MainActor
    private func updateCars(context: SceneUpdateContext, dt: Float) {
        guard let provider = CarTelemetryRegistry.shared.provider(for: context.scene) else {
            return
        }

        let timestamp = provider.resolveRenderTimestamp()
        let normalizer = provider.normalizer
        let surfaceOffsetY = TrackMeshBuilder.carSurfaceY

        let yawLerpFactor = min(1.0, dt * 14.0)
        let pitchLerpFactor = min(1.0, dt * 10.0)

        for entity in context.entities(matching: Self.carQuery, updatingSystemWhen: .rendering) {
            guard var comp = entity.components[CarDriverComponent.self] else { continue }

            guard let rawPos = provider.position(for: comp.driverNumber, at: timestamp) else {
                if entity.isEnabled {
                    entity.isEnabled = false
                }
                comp.hasValidPosition = false
                entity.components.set(comp)
                continue
            }

            if !entity.isEnabled {
                entity.isEnabled = true
            }

            let normalized = normalizer.normalize(rawPos)
            let targetPos = SIMD3<Float>(normalized.x, normalized.y + surfaceOffsetY, normalized.z)

            if !comp.hasValidPosition {
                entity.position = targetPos
                comp.lastPosition = targetPos
                comp.hasValidPosition = true
                entity.orientation = simd_quatf(angle: comp.lastHeadingRadians, axis: SIMD3<Float>(0, 1, 0))
            } else {
                let delta = targetPos - comp.lastPosition
                let horizDistSq = delta.x * delta.x + delta.z * delta.z

                // Minimum-delta threshold eliminates heading jitter while stopped or paused.
                if horizDistSq > 1e-8 {
                    let targetYaw = SpatialMath.yawForForwardMinusZ(dx: delta.x, dz: delta.z)
                    comp.lastHeadingRadians = SpatialMath.lerpAngle(
                        from: comp.lastHeadingRadians,
                        to: targetYaw,
                        factor: yawLerpFactor
                    )

                    let horizDist = sqrt(horizDistSq)
                    if horizDist > 0.0004 {
                        let rawPitch = SpatialMath.clamp(atan2(delta.y, horizDist), -0.32, 0.32)
                        comp.lastPitchRadians = comp.lastPitchRadians + (rawPitch - comp.lastPitchRadians) * pitchLerpFactor
                    }
                } else {
                    // Gently relax pitch back toward level when stationary.
                    comp.lastPitchRadians *= max(0, 1.0 - dt * 6.0)
                }

                entity.position = targetPos
                let yawQuat = simd_quatf(angle: comp.lastHeadingRadians, axis: SIMD3<Float>(0, 1, 0))
                let pitchQuat = simd_quatf(angle: comp.lastPitchRadians, axis: SIMD3<Float>(1, 0, 0))
                entity.orientation = yawQuat * pitchQuat
                comp.lastPosition = targetPos
            }

            entity.components.set(comp)

            if comp.isSelected, let marker = entity as? CarMarkerEntity {
                marker.applySelectionPulse(phase: pulsePhase)
            }
        }
    }

    @MainActor
    private func updateSectorMaterials(context: SceneUpdateContext, dt: Float) {
        let palette = SectorMaterialPalette.shared
        for entity in context.entities(matching: Self.sectorQuery, updatingSystemWhen: .rendering) {
            guard let model = entity as? ModelEntity,
                  var sector = model.components[TrackSectorComponent.self]
            else {
                continue
            }

            let style = palette.style(for: sector.activeFlag)
            guard sector.fadeSource != nil || style.pulseAmplitude > 0 else { continue }

            let pulse = 0.5 + 0.5 * sin(pulsePhase * style.pulseSpeed)
            var material = palette.material(for: sector.activeFlag, isCurb: sector.isCurb, pulseFactor: pulse)
            if let source = sector.fadeSource {
                sector.fadeElapsed += dt
                let duration: Float = sector.activeFlag == .green ? 0.85 : 0.55
                if sector.fadeElapsed < duration {
                    material = palette.fade(from: source, to: material, progress: sector.fadeElapsed / duration)
                } else {
                    sector.fadeSource = nil
                }
                model.components.set(sector)
            }
            model.model?.materials = [material]
        }
    }
}

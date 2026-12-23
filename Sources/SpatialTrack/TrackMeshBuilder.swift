import Foundation
import PitWallShared
import RealityKit
import UIKit
import simd

// MARK: - Sector Component

struct SectorAppearance: Sendable {
    let tint, glow: SIMD4<Float>
    let intensity, roughness, metallic: Float

    init(_ material: PhysicallyBasedMaterial) {
        func rgba(_ color: UIColor) -> SIMD4<Float> {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            color.getRed(&r, green: &g, blue: &b, alpha: &a)
            return SIMD4(Float(r), Float(g), Float(b), Float(a))
        }
        tint = rgba(material.baseColor.tint)
        glow = rgba(material.emissiveColor.color)
        intensity = material.emissiveIntensity
        roughness = material.roughness.scale
        metallic = material.metallic.scale
    }
}

/// RealityKit component identifying a partitioned marshal sector mesh (road deck or raised edge curb).
public struct TrackSectorComponent: Component, Sendable {
    public var sectorNumber: Int
    public var isCurb: Bool
    public var activeFlag: TrackFlagStatus
    var fadeSource: SectorAppearance?
    var fadeElapsed: Float = 0

    public init(sectorNumber: Int, isCurb: Bool, activeFlag: TrackFlagStatus = .green) {
        self.sectorNumber = sectorNumber
        self.isCurb = isCurb
        self.activeFlag = activeFlag
    }
}

// MARK: - Spline Sample

public struct TrackSplineSample: Sendable {
    public let position: SIMD3<Float>
    public let tangent: SIMD3<Float>
    public let right: SIMD3<Float>
    public let normal: SIMD3<Float>
    /// Normalized arc-length progress around the closed loop `[0, 1)`.
    public let arcFraction: Float
    /// Total cumulative arc length in meters from start/finish.
    public let arcLength: Float
    /// Continuous index back into the deduplicated raw circuit `trackPoints` array.
    public let sourceIndex: Float

    public init(
        position: SIMD3<Float>,
        tangent: SIMD3<Float>,
        right: SIMD3<Float>,
        normal: SIMD3<Float>,
        arcFraction: Float,
        arcLength: Float,
        sourceIndex: Float
    ) {
        self.position = position
        self.tangent = tangent
        self.right = right
        self.normal = normal
        self.arcFraction = arcFraction
        self.arcLength = arcLength
        self.sourceIndex = sourceIndex
    }
}

// MARK: - Built Track Result

@MainActor
public struct BuiltTrack {
    public let rootEntity: Entity
    public let normalizer: TrackCoordinateNormalizer
    public let splineSamples: [TrackSplineSample]
    public let sectorEntities: [ModelEntity]
    public let totalLength: Float
}

// MARK: - Cached Sector Material Palette

@MainActor
public final class SectorMaterialPalette {
    public struct FlagStyle {
        public let deckMaterial: PhysicallyBasedMaterial
        public let curbMaterial: PhysicallyBasedMaterial
        public let deckBaseEmissive: Float
        public let curbBaseEmissive: Float
        public let pulseAmplitude: Float
        public let pulseSpeed: Float
    }

    public static let shared = SectorMaterialPalette()

    private let asphaltTexture: TextureResource?
    private let styles: [TrackFlagStatus: FlagStyle]

    private init() {
        let asphaltImage = Self.renderAsphaltDeckImage(size: CGSize(width: 256, height: 128))
        let tex = SpatialTextureFactory.makeTexture(from: asphaltImage, semantic: .color)
        self.asphaltTexture = tex

        var built: [TrackFlagStatus: FlagStyle] = [:]
        built[.green] = Self.makeStyle(
            asphaltTexture: tex,
            deckTint: UIColor(red: 0.14, green: 0.155, blue: 0.175, alpha: 1.0),
            deckEmissive: UIColor(red: 0.08, green: 0.42, blue: 0.24, alpha: 1.0),
            deckIntensity: 0.06,
            curbTint: UIColor(red: 0.34, green: 0.38, blue: 0.42, alpha: 1.0),
            curbEmissive: UIColor(red: 0.12, green: 0.65, blue: 0.38, alpha: 1.0),
            curbIntensity: 0.12,
            deckRoughness: 0.48,
            deckMetallic: 0.28,
            curbRoughness: 0.28,
            curbMetallic: 0.62,
            pulseAmplitude: 0.0,
            pulseSpeed: 0.0
        )
        built[.yellow] = Self.makeStyle(
            asphaltTexture: tex,
            deckTint: UIColor(red: 0.26, green: 0.24, blue: 0.12, alpha: 1.0),
            deckEmissive: UIColor(red: 1.0, green: 0.80, blue: 0.05, alpha: 1.0),
            deckIntensity: 0.48,
            curbTint: UIColor(red: 1.0, green: 0.86, blue: 0.14, alpha: 1.0),
            curbEmissive: UIColor(red: 1.0, green: 0.84, blue: 0.08, alpha: 1.0),
            curbIntensity: 1.85,
            deckRoughness: 0.42,
            deckMetallic: 0.25,
            curbRoughness: 0.22,
            curbMetallic: 0.35,
            pulseAmplitude: 0.55,
            pulseSpeed: 4.5
        )
        built[.doubleYellow] = Self.makeStyle(
            asphaltTexture: tex,
            deckTint: UIColor(red: 0.32, green: 0.26, blue: 0.10, alpha: 1.0),
            deckEmissive: UIColor(red: 1.0, green: 0.72, blue: 0.02, alpha: 1.0),
            deckIntensity: 0.72,
            curbTint: UIColor(red: 1.0, green: 0.82, blue: 0.06, alpha: 1.0),
            curbEmissive: UIColor(red: 1.0, green: 0.75, blue: 0.04, alpha: 1.0),
            curbIntensity: 2.4,
            deckRoughness: 0.38,
            deckMetallic: 0.26,
            curbRoughness: 0.20,
            curbMetallic: 0.32,
            pulseAmplitude: 0.85,
            pulseSpeed: 7.2
        )
        built[.red] = Self.makeStyle(
            asphaltTexture: tex,
            deckTint: UIColor(red: 0.30, green: 0.10, blue: 0.10, alpha: 1.0),
            deckEmissive: UIColor(red: 1.0, green: 0.12, blue: 0.10, alpha: 1.0),
            deckIntensity: 0.82,
            curbTint: UIColor(red: 1.0, green: 0.22, blue: 0.18, alpha: 1.0),
            curbEmissive: UIColor(red: 1.0, green: 0.10, blue: 0.08, alpha: 1.0),
            curbIntensity: 2.6,
            deckRoughness: 0.40,
            deckMetallic: 0.25,
            curbRoughness: 0.20,
            curbMetallic: 0.30,
            pulseAmplitude: 0.90,
            pulseSpeed: 5.8
        )
        built[.safetyCar] = Self.makeStyle(
            asphaltTexture: tex,
            deckTint: UIColor(red: 0.28, green: 0.19, blue: 0.09, alpha: 1.0),
            deckEmissive: UIColor(red: 1.0, green: 0.56, blue: 0.04, alpha: 1.0),
            deckIntensity: 0.52,
            curbTint: UIColor(red: 1.0, green: 0.64, blue: 0.12, alpha: 1.0),
            curbEmissive: UIColor(red: 1.0, green: 0.56, blue: 0.02, alpha: 1.0),
            curbIntensity: 2.0,
            deckRoughness: 0.42,
            deckMetallic: 0.24,
            curbRoughness: 0.22,
            curbMetallic: 0.35,
            pulseAmplitude: 0.72,
            pulseSpeed: 3.6
        )
        built[.virtualSafetyCar] = Self.makeStyle(
            asphaltTexture: tex,
            deckTint: UIColor(red: 0.25, green: 0.18, blue: 0.09, alpha: 1.0),
            deckEmissive: UIColor(red: 1.0, green: 0.62, blue: 0.08, alpha: 1.0),
            deckIntensity: 0.42,
            curbTint: UIColor(red: 1.0, green: 0.68, blue: 0.16, alpha: 1.0),
            curbEmissive: UIColor(red: 1.0, green: 0.60, blue: 0.06, alpha: 1.0),
            curbIntensity: 1.75,
            deckRoughness: 0.43,
            deckMetallic: 0.25,
            curbRoughness: 0.24,
            curbMetallic: 0.38,
            pulseAmplitude: 0.58,
            pulseSpeed: 3.0
        )
        built[.chequered] = Self.makeStyle(
            asphaltTexture: tex,
            deckTint: UIColor(red: 0.56, green: 0.58, blue: 0.62, alpha: 1.0),
            deckEmissive: UIColor(red: 0.88, green: 0.90, blue: 0.95, alpha: 1.0),
            deckIntensity: 0.32,
            curbTint: UIColor(red: 0.94, green: 0.95, blue: 0.98, alpha: 1.0),
            curbEmissive: UIColor(red: 0.95, green: 0.97, blue: 1.0, alpha: 1.0),
            curbIntensity: 1.25,
            deckRoughness: 0.26,
            deckMetallic: 0.65,
            curbRoughness: 0.16,
            curbMetallic: 0.82,
            pulseAmplitude: 0.0,
            pulseSpeed: 0.0
        )
        self.styles = built
    }

    public func style(for flag: TrackFlagStatus) -> FlagStyle {
        styles[flag] ?? styles[.green]!
    }

    public func material(for flag: TrackFlagStatus, isCurb: Bool, pulseFactor: Float? = nil) -> PhysicallyBasedMaterial {
        let style = self.style(for: flag)
        var mat = isCurb ? style.curbMaterial : style.deckMaterial
        if let pulseFactor, style.pulseAmplitude > 0 {
            let base = isCurb ? style.curbBaseEmissive : style.deckBaseEmissive
            let scale: Float = isCurb ? 1.0 : 0.42
            mat.emissiveIntensity = max(0.05, base + style.pulseAmplitude * scale * pulseFactor)
        }
        return mat
    }

    func fade(from source: SectorAppearance, to target: PhysicallyBasedMaterial,
              progress: Float) -> PhysicallyBasedMaterial {
        let t = progress * progress * (3 - 2 * progress)
        func blend(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> UIColor {
            let c = a + (b - a) * t
            return UIColor(red: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: CGFloat(c.w))
        }
        let end = SectorAppearance(target)
        var result = target
        result.baseColor.tint = blend(source.tint, end.tint)
        result.emissiveColor.color = blend(source.glow, end.glow)
        result.emissiveIntensity = source.intensity + (end.intensity - source.intensity) * t
        result.roughness.scale = source.roughness + (end.roughness - source.roughness) * t
        result.metallic.scale = source.metallic + (end.metallic - source.metallic) * t
        return result
    }

    private static func makeStyle(
        asphaltTexture: TextureResource?,
        deckTint: UIColor,
        deckEmissive: UIColor,
        deckIntensity: Float,
        curbTint: UIColor,
        curbEmissive: UIColor,
        curbIntensity: Float,
        deckRoughness: Float,
        deckMetallic: Float,
        curbRoughness: Float,
        curbMetallic: Float,
        pulseAmplitude: Float,
        pulseSpeed: Float
    ) -> FlagStyle {
        var deck = PhysicallyBasedMaterial()
        if let asphaltTexture {
            deck.baseColor = .init(tint: deckTint, texture: .init(asphaltTexture))
        } else {
            deck.baseColor = .init(tint: deckTint)
        }
        deck.roughness = .init(floatLiteral: deckRoughness)
        deck.metallic = .init(floatLiteral: deckMetallic)
        deck.emissiveColor = .init(color: deckEmissive)
        deck.emissiveIntensity = deckIntensity

        var curb = PhysicallyBasedMaterial()
        curb.baseColor = .init(tint: curbTint)
        curb.roughness = .init(floatLiteral: curbRoughness)
        curb.metallic = .init(floatLiteral: curbMetallic)
        curb.emissiveColor = .init(color: curbEmissive)
        curb.emissiveIntensity = curbIntensity

        return FlagStyle(
            deckMaterial: deck,
            curbMaterial: curb,
            deckBaseEmissive: deckIntensity,
            curbBaseEmissive: curbIntensity,
            pulseAmplitude: pulseAmplitude,
            pulseSpeed: pulseSpeed
        )
    }

    /// Generates a subtle machined graphite asphalt texture with crisp inner track-limits lines.
    private static func renderAsphaltDeckImage(size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            cg.setFillColor(UIColor(white: 0.72, alpha: 1.0).cgColor)
            cg.fill(CGRect(origin: .zero, size: size))

            // Fine brushed longitudinal grain simulating machined carbon/asphalt.
            for row in 0..<Int(size.height) {
                let shade = 0.68 + 0.06 * sin(Double(row) * 0.73) * cos(Double(row) * 0.29)
                cg.setFillColor(UIColor(white: CGFloat(shade), alpha: 0.35).cgColor)
                cg.fill(CGRect(x: 0, y: CGFloat(row), width: size.width, height: 1))
            }

            // Crisp track-limit white edge lines running longitudinally (UV.y maps across width).
            cg.setFillColor(UIColor(white: 0.96, alpha: 0.65).cgColor)
            let lineThickness: CGFloat = 3.0
            let margin: CGFloat = 6.0
            cg.fill(CGRect(x: 0, y: margin, width: size.width, height: lineThickness))
            cg.fill(CGRect(x: 0, y: size.height - margin - lineThickness, width: size.width, height: lineThickness))

            // Delicate dashed racing centerline cue.
            cg.setFillColor(UIColor(white: 0.92, alpha: 0.16).cgColor)
            let dashW: CGFloat = 28
            let gapW: CGFloat = 36
            var x: CGFloat = 0
            while x < size.width {
                cg.fill(CGRect(x: x, y: (size.height - 2.0) * 0.5, width: dashW, height: 2.0))
                x += dashW + gapW
            }
        }
    }
}

// MARK: - Track Mesh Builder

@MainActor
public enum TrackMeshBuilder {
    // Canonical ribbon dimensions in normalized 1.0m tabletop coordinates.
    public static let roadHalfWidth: Float = 0.0155
    public static let curbOuterWidth: Float = 0.0205
    public static let bevelOuterWidth: Float = 0.0226
    public static let bottomInnerWidth: Float = 0.0162

    /// Top Y offset of the flat asphalt road deck relative to spline centerline `y`.
    public static let deckTopY: Float = 0.0046
    /// Top Y offset of the raised beveled edge curbs relative to spline centerline `y`.
    public static let curbTopY: Float = 0.0064
    /// Underside Y offset of the solid machined track ribbon relative to spline centerline `y`.
    public static let bottomY: Float = -0.0076
    /// Vertical clearance offset applied to miniature F1 cars so wheels/halo rest cleanly above the deck.
    public static let carSurfaceY: Float = deckTopY + 0.0007
    /// Tabletop reference plinth elevation strictly below `y = -0.015`.
    public static let plinthTopY: Float = -0.0185

    public static let trackRootName = "track_sculpture_root"
    public static let sectorsContainerName = "marshal_sectors"
    public static let plinthName = "tabletop_plinth"
    public static let cornersContainerName = "corner_billboards"
    public static let startFinishName = "start_finish_marker"

    private static var cornerTextureCache: [String: TextureResource] = [:]
    private static var checkeredTextureCache: TextureResource?
    private static var plinthTextureCache: (size: CGSize, texture: TextureResource)?

    // MARK: - Public Builder Entry Point

    /// Builds the complete 3D tabletop track sculpture (ribbon, marshal sectors, start/finish gantry,
    /// corner billboards, elevation pins, and translucent base plinth).
    public static func buildTrack(
        circuit: CircuitLayout,
        normalizer: TrackCoordinateNormalizer? = nil
    ) -> BuiltTrack {
        TrackSectorComponent.registerComponent()

        let resolvedNormalizer = normalizer ?? TrackCoordinateNormalizer(circuit: circuit)
        let root = Entity()
        root.name = trackRootName

        let cleanedRaw = deduplicateClosedLoop(circuit.trackPoints)
        guard cleanedRaw.count >= 3 else {
            return BuiltTrack(
                rootEntity: root,
                normalizer: resolvedNormalizer,
                splineSamples: [],
                sectorEntities: [],
                totalLength: 0
            )
        }

        let normalizedRaw = cleanedRaw.map { resolvedNormalizer.normalize($0) }
        let targetSamples = min(max(normalizedRaw.count * 2, 340), 440)
        let (samples, totalLength) = buildClosedCatmullRomSpline(
            controlPoints: normalizedRaw,
            targetSampleCount: targetSamples
        )

        // 1. Subtle translucent plinth base grid + elevation support pins.
        let plinthEntity = buildPlinth(samples: samples)
        root.addChild(plinthEntity)

        let pinsEntity = buildElevationPins(samples: samples, normalizer: resolvedNormalizer)
        root.addChild(pinsEntity)

        // 2. Partitioned beveled 3D track ribbon by marshal sector.
        let sectorsContainer = Entity()
        sectorsContainer.name = sectorsContainerName
        let sectorRanges = resolveSectorAssignments(
            sampleCount: samples.count,
            rawPointCount: normalizedRaw.count,
            samples: samples,
            marshalSectors: circuit.marshalSectors
        )

        let palette = SectorMaterialPalette.shared
        let greenStyle = palette.style(for: .green)
        var sectorEntities: [ModelEntity] = []
        sectorEntities.reserveCapacity(sectorRanges.count * 2)

        for assignment in sectorRanges {
            let segmentIndices = assignment.segmentIndices
            guard !segmentIndices.isEmpty else { continue }

            // Solid beveled road deck + machined underside chassis.
            if let deckMesh = buildRibbonDeckMesh(
                samples: samples,
                segmentIndices: segmentIndices,
                name: "sector_\(assignment.sectorNumber)_deck"
            ) {
                let deckEntity = ModelEntity(mesh: deckMesh, materials: [greenStyle.deckMaterial])
                deckEntity.name = "sector_\(assignment.sectorNumber)_deck"
                deckEntity.components.set(
                    TrackSectorComponent(
                        sectorNumber: assignment.sectorNumber,
                        isCurb: false,
                        activeFlag: .green
                    )
                )
                sectorsContainer.addChild(deckEntity)
                sectorEntities.append(deckEntity)
            }

            // Raised beveled edge curbs (left + right rails combined per sector).
            if let curbMesh = buildRaisedCurbsMesh(
                samples: samples,
                segmentIndices: segmentIndices,
                name: "sector_\(assignment.sectorNumber)_curbs"
            ) {
                let curbEntity = ModelEntity(mesh: curbMesh, materials: [greenStyle.curbMaterial])
                curbEntity.name = "sector_\(assignment.sectorNumber)_curbs"
                curbEntity.components.set(
                    TrackSectorComponent(
                        sectorNumber: assignment.sectorNumber,
                        isCurb: true,
                        activeFlag: .green
                    )
                )
                sectorsContainer.addChild(curbEntity)
                sectorEntities.append(curbEntity)
            }
        }
        root.addChild(sectorsContainer)

        // 3. Start/Finish checkered line + overhead gantry arch.
        if let startSample = samples.first {
            let startFinish = buildStartFinishMarker(at: startSample)
            root.addChild(startFinish)
        }

        // 4. Corner number billboard pill plaques.
        if !circuit.corners.isEmpty {
            let cornersContainer = buildCornerBillboards(
                corners: circuit.corners,
                samples: samples,
                normalizer: resolvedNormalizer
            )
            root.addChild(cornersContainer)
        }

        return BuiltTrack(
            rootEntity: root,
            normalizer: resolvedNormalizer,
            splineSamples: samples,
            sectorEntities: sectorEntities,
            totalLength: totalLength
        )
    }

    // MARK: - Dynamic Sector Flag Updates

    /// Updates emissive materials across all marshal sector entities without reallocating meshes or textures.
    public static func updateSectorFlags(
        _ sectorFlags: [Int: TrackFlagStatus],
        globalFlag: TrackFlagStatus,
        on trackRoot: Entity
    ) {
        let root = trackRoot.findEntity(named: sectorsContainerName) ?? trackRoot

        func visit(_ entity: Entity) {
            if let model = entity as? ModelEntity,
               var sector = model.components[TrackSectorComponent.self] {
                let resolvedFlag = resolveEffectiveFlag(
                    sectorNumber: sector.sectorNumber,
                    sectorFlags: sectorFlags,
                    globalFlag: globalFlag
                )
                if sector.activeFlag != resolvedFlag {
                    // Capture the displayed material so a second change can interrupt a fade.
                    sector.fadeSource = (model.model?.materials.first as? PhysicallyBasedMaterial).map(SectorAppearance.init)
                    sector.fadeElapsed = 0
                    sector.activeFlag = resolvedFlag
                    model.components.set(sector)
                }
            }
            for child in entity.children {
                visit(child)
            }
        }

        visit(root)
    }

    private static func resolveEffectiveFlag(
        sectorNumber: Int,
        sectorFlags: [Int: TrackFlagStatus],
        globalFlag: TrackFlagStatus
    ) -> TrackFlagStatus {
        if globalFlag == .red || globalFlag == .chequered {
            return globalFlag
        }
        if let local = sectorFlags[sectorNumber], local != .green {
            return local
        }
        return globalFlag
    }

    // MARK: - Spline Math

    private static func deduplicateClosedLoop(_ points: [SIMD3<Float>]) -> [SIMD3<Float>] {
        var result: [SIMD3<Float>] = []
        result.reserveCapacity(points.count)
        for p in points {
            if let last = result.last, simd_length_squared(p - last) < 1e-6 {
                continue
            }
            result.append(p)
        }
        if result.count > 2, simd_length_squared(result[0] - result[result.count - 1]) < 1e-5 {
            result.removeLast()
        }
        return result
    }

    /// Evaluates a closed centripetal Catmull-Rom spline with banking-free horizontal right vectors.
    private static func buildClosedCatmullRomSpline(
        controlPoints pts: [SIMD3<Float>],
        targetSampleCount: Int
    ) -> ([TrackSplineSample], Float) {
        let count = pts.count
        guard count >= 3 else { return ([], 0) }

        // Compute chord lengths around the closed loop to allocate samples proportionally.
        var chordLengths: [Float] = Array(repeating: 0, count: count)
        var totalChord: Float = 0
        for i in 0..<count {
            let next = (i + 1) % count
            let len = simd_distance(pts[i], pts[next])
            chordLengths[i] = max(len, 1e-5)
            totalChord += chordLengths[i]
        }

        // First pass: dense oversampled polyline around the closed loop.
        var rawSplinePositions: [SIMD3<Float>] = []
        var rawSourceIndices: [Float] = []
        let totalSamples = max(targetSampleCount, count)
        rawSplinePositions.reserveCapacity(totalSamples)
        rawSourceIndices.reserveCapacity(totalSamples)

        for k in 0..<totalSamples {
            let targetDist = (Float(k) / Float(totalSamples)) * totalChord
            var acc: Float = 0
            var segIdx = 0
            while segIdx < count - 1 && acc + chordLengths[segIdx] < targetDist {
                acc += chordLengths[segIdx]
                segIdx += 1
            }
            let localT = SpatialMath.clamp((targetDist - acc) / chordLengths[segIdx], 0, 1)
            let p0 = pts[(segIdx - 1 + count) % count]
            let p1 = pts[segIdx]
            let p2 = pts[(segIdx + 1) % count]
            let p3 = pts[(segIdx + 2) % count]

            let pos = catmullRomCentripetal(p0: p0, p1: p1, p2: p2, p3: p3, t: localT)
            rawSplinePositions.append(pos)
            rawSourceIndices.append(Float(segIdx) + localT)
        }

        // Compute exact cumulative arc lengths.
        var cumLengths: [Float] = Array(repeating: 0, count: rawSplinePositions.count)
        var totalLength: Float = 0
        for i in 1..<rawSplinePositions.count {
            totalLength += simd_distance(rawSplinePositions[i - 1], rawSplinePositions[i])
            cumLengths[i] = totalLength
        }
        totalLength += simd_distance(rawSplinePositions[rawSplinePositions.count - 1], rawSplinePositions[0])
        let safeTotal = max(totalLength, 1e-5)

        // Compute smooth banking-free orthonormal frames.
        let up = SIMD3<Float>(0, 1, 0)
        var samples: [TrackSplineSample] = []
        samples.reserveCapacity(rawSplinePositions.count)

        let n = rawSplinePositions.count
        for i in 0..<n {
            let prev = rawSplinePositions[(i - 1 + n) % n]
            let curr = rawSplinePositions[i]
            let next = rawSplinePositions[(i + 1) % n]

            let delta = next - prev
            let tangentLen = simd_length(delta)
            let tangent = tangentLen > 1e-6 ? delta / tangentLen : SIMD3<Float>(0, 0, -1)

            // Banking-free right vector stays strictly parallel to the horizontal XZ tabletop plane.
            let flat = SIMD3<Float>(tangent.x, 0, tangent.z)
            let flatLen = simd_length(flat)
            let flatDir = flatLen > 1e-6 ? flat / flatLen : SIMD3<Float>(0, 0, -1)
            let right = simd_normalize(simd_cross(flatDir, up))

            let rawNormal = simd_cross(right, tangent)
            let normalLen = simd_length(rawNormal)
            let normal = normalLen > 1e-6 ? rawNormal / normalLen : up

            samples.append(
                TrackSplineSample(
                    position: curr,
                    tangent: tangent,
                    right: right,
                    normal: normal,
                    arcFraction: cumLengths[i] / safeTotal,
                    arcLength: cumLengths[i],
                    sourceIndex: rawSourceIndices[i]
                )
            )
        }

        return (samples, totalLength)
    }

    /// Centripetal Catmull-Rom (`alpha = 0.5`) to eliminate loop overshoot at tight hairpins.
    private static func catmullRomCentripetal(
        p0: SIMD3<Float>,
        p1: SIMD3<Float>,
        p2: SIMD3<Float>,
        p3: SIMD3<Float>,
        t: Float
    ) -> SIMD3<Float> {
        let d01 = pow(max(simd_distance(p0, p1), 1e-5), 0.5)
        let d12 = pow(max(simd_distance(p1, p2), 1e-5), 0.5)
        let d23 = pow(max(simd_distance(p2, p3), 1e-5), 0.5)

        let t0: Float = 0
        let t1 = t0 + d01
        let t2 = t1 + d12
        let t3 = t2 + d23

        let u = t1 + t * (t2 - t1)

        func safeLerp(_ a: SIMD3<Float>, _ b: SIMD3<Float>, ta: Float, tb: Float, x: Float) -> SIMD3<Float> {
            let denom = tb - ta
            guard abs(denom) > 1e-6 else { return a }
            return ((tb - x) / denom) * a + ((x - ta) / denom) * b
        }

        let a1 = safeLerp(p0, p1, ta: t0, tb: t1, x: u)
        let a2 = safeLerp(p1, p2, ta: t1, tb: t2, x: u)
        let a3 = safeLerp(p2, p3, ta: t2, tb: t3, x: u)

        let b1 = safeLerp(a1, a2, ta: t0, tb: t2, x: u)
        let b2 = safeLerp(a2, a3, ta: t1, tb: t3, x: u)

        return safeLerp(b1, b2, ta: t1, tb: t2, x: u)
    }

    // MARK: - Marshal Sector Partitioning

    private struct SectorAssignment {
        let sectorNumber: Int
        var segmentIndices: [Int]
    }

    private static func resolveSectorAssignments(
        sampleCount: Int,
        rawPointCount: Int,
        samples: [TrackSplineSample],
        marshalSectors: [MarshalSector]
    ) -> [SectorAssignment] {
        guard sampleCount > 0 else { return [] }

        let validSectors = marshalSectors.sorted { $0.number < $1.number }
        let hasIndexRanges = validSectors.contains { $0.trackEndIndex != $0.trackStartIndex }
        let hasFractionRanges = validSectors.contains {
            abs($0.trackFractionEnd - $0.trackFractionStart) > 1e-4
        }

        if validSectors.isEmpty || (!hasIndexRanges && !hasFractionRanges) {
            // Fall back cleanly to 3 even marshal sectors around the circuit.
            var buckets: [SectorAssignment] = (1...3).map { SectorAssignment(sectorNumber: $0, segmentIndices: []) }
            for i in 0..<sampleCount {
                let frac = samples[i].arcFraction
                let bucketIdx = min(max(Int(frac * 3.0), 0), 2)
                buckets[bucketIdx].segmentIndices.append(i)
            }
            return buckets
        }

        var map: [Int: SectorAssignment] = [:]
        var orderedNumbers: [Int] = []
        for s in validSectors {
            if map[s.number] == nil {
                map[s.number] = SectorAssignment(sectorNumber: s.number, segmentIndices: [])
                orderedNumbers.append(s.number)
            }
        }

        for i in 0..<sampleCount {
            let srcIdx = samples[i].sourceIndex
            let frac = samples[i].arcFraction

            var matchedNumber: Int?
            if hasIndexRanges {
                let maxIdx = Float(max(rawPointCount - 1, 1))
                for s in validSectors {
                    let start = SpatialMath.clamp(Float(s.trackStartIndex), 0, maxIdx)
                    let end = SpatialMath.clamp(Float(s.trackEndIndex), 0, maxIdx)
                    if end >= start {
                        if srcIdx >= start && srcIdx <= end {
                            matchedNumber = s.number
                            break
                        }
                    } else {
                        // Wraps cleanly across start/finish line.
                        if srcIdx >= start || srcIdx <= end {
                            matchedNumber = s.number
                            break
                        }
                    }
                }
            } else {
                for s in validSectors {
                    let start = s.trackFractionStart
                    let end = s.trackFractionEnd
                    if end >= start {
                        if frac >= start && frac <= end {
                            matchedNumber = s.number
                            break
                        }
                    } else {
                        if frac >= start || frac <= end {
                            matchedNumber = s.number
                            break
                        }
                    }
                }
            }

            let chosen: Int
            if let matchedNumber {
                chosen = matchedNumber
            } else {
                // Guarantee zero gaps by assigning to the sector with the closest start fraction.
                let nearest = validSectors.min { lhs, rhs in
                    let lf = hasIndexRanges ? Float(lhs.trackStartIndex) / Float(max(rawPointCount, 1)) : lhs.trackFractionStart
                    let rf = hasIndexRanges ? Float(rhs.trackStartIndex) / Float(max(rawPointCount, 1)) : rhs.trackFractionStart
                    return circularDistance(frac, lf) < circularDistance(frac, rf)
                }
                chosen = nearest?.number ?? orderedNumbers[0]
            }

            map[chosen]?.segmentIndices.append(i)
        }

        return orderedNumbers.compactMap { map[$0] }.filter { !$0.segmentIndices.isEmpty }
    }

    private static func circularDistance(_ a: Float, _ b: Float) -> Float {
        let diff = abs(a - b)
        return min(diff, 1.0 - diff)
    }

    // MARK: - Hard-Edged Beveled Extrusion

    /// Cross-section profile points in `(rightOffset, upOffset)` ordered CW when looking along `+tangent`
    /// so every outward strip yields CCW outward-facing triangles in RealityKit.
    private struct ProfileVertex {
        let x: Float
        let y: Float
        let u: Float
    }

    private static func buildRibbonDeckMesh(
        samples: [TrackSplineSample],
        segmentIndices: [Int],
        name: String
    ) -> MeshResource? {
        let profile: [ProfileVertex] = [
            ProfileVertex(x: -roadHalfWidth, y: deckTopY, u: 0.0),
            ProfileVertex(x: roadHalfWidth, y: deckTopY, u: 1.0),
            ProfileVertex(x: bevelOuterWidth, y: deckTopY - 0.0011, u: 0.0),
            ProfileVertex(x: bevelOuterWidth, y: -0.0028, u: 0.0),
            ProfileVertex(x: bottomInnerWidth, y: bottomY, u: 0.0),
            ProfileVertex(x: -bottomInnerWidth, y: bottomY, u: 0.0),
            ProfileVertex(x: -bevelOuterWidth, y: -0.0028, u: 0.0),
            ProfileVertex(x: -bevelOuterWidth, y: deckTopY - 0.0011, u: 0.0)
        ]

        return extrudeClosedProfile(
            samples: samples,
            segmentIndices: segmentIndices,
            profiles: [profile],
            uvLengthScale: 16.0,
            name: name
        )
    }

    private static func buildRaisedCurbsMesh(
        samples: [TrackSplineSample],
        segmentIndices: [Int],
        name: String
    ) -> MeshResource? {
        let rightCurb: [ProfileVertex] = [
            ProfileVertex(x: roadHalfWidth - 0.0002, y: deckTopY - 0.0002, u: 0.0),
            ProfileVertex(x: roadHalfWidth + 0.0007, y: curbTopY, u: 0.35),
            ProfileVertex(x: curbOuterWidth, y: curbTopY, u: 0.65),
            ProfileVertex(x: bevelOuterWidth + 0.0002, y: deckTopY - 0.0009, u: 1.0),
            ProfileVertex(x: curbOuterWidth, y: deckTopY - 0.0022, u: 0.5)
        ]

        let leftCurb: [ProfileVertex] = [
            ProfileVertex(x: -curbOuterWidth, y: deckTopY - 0.0022, u: 0.5),
            ProfileVertex(x: -bevelOuterWidth - 0.0002, y: deckTopY - 0.0009, u: 1.0),
            ProfileVertex(x: -curbOuterWidth, y: curbTopY, u: 0.65),
            ProfileVertex(x: -roadHalfWidth - 0.0007, y: curbTopY, u: 0.35),
            ProfileVertex(x: -roadHalfWidth + 0.0002, y: deckTopY - 0.0002, u: 0.0)
        ]

        return extrudeClosedProfile(
            samples: samples,
            segmentIndices: segmentIndices,
            profiles: [rightCurb, leftCurb],
            uvLengthScale: 24.0,
            name: name
        )
    }

    private static func extrudeClosedProfile(
        samples: [TrackSplineSample],
        segmentIndices: [Int],
        profiles: [[ProfileVertex]],
        uvLengthScale: Float,
        name: String
    ) -> MeshResource? {
        let n = samples.count
        guard n >= 3, !segmentIndices.isEmpty else { return nil }

        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var uvs: [SIMD2<Float>] = []
        var indices: [UInt32] = []

        let estimatedQuads = segmentIndices.count * profiles.reduce(0) { $0 + $1.count }
        positions.reserveCapacity(estimatedQuads * 4)
        normals.reserveCapacity(estimatedQuads * 4)
        uvs.reserveCapacity(estimatedQuads * 4)
        indices.reserveCapacity(estimatedQuads * 6)

        for segIdx in segmentIndices {
            let sA = samples[segIdx]
            let sB = samples[(segIdx + 1) % n]

            let uLenA = sA.arcLength * uvLengthScale
            let uLenB = (segIdx == n - 1) ? (sA.arcLength + simd_distance(sA.position, sB.position)) * uvLengthScale : sB.arcLength * uvLengthScale

            for profile in profiles {
                let pCount = profile.count
                for k in 0..<pCount {
                    let pv0 = profile[k]
                    let pv1 = profile[(k + 1) % pCount]

                    // Vertex A (i, k), B (i, k+1), C (i+1, k), D (i+1, k+1)
                    let a = sA.position + sA.right * pv0.x + SIMD3<Float>(0, pv0.y, 0)
                    let b = sA.position + sA.right * pv1.x + SIMD3<Float>(0, pv1.y, 0)
                    let c = sB.position + sB.right * pv0.x + SIMD3<Float>(0, pv0.y, 0)
                    let d = sB.position + sB.right * pv1.x + SIMD3<Float>(0, pv1.y, 0)

                    // Compute crisp per-face flat normal so beveled chamfers catch specular highlights sharply.
                    let faceCross = simd_cross(b - a, d - a)
                    let crossLen = simd_length(faceCross)
                    guard crossLen > 1e-9 else { continue }
                    let faceNormal = faceCross / crossLen

                    let base = UInt32(positions.count)
                    positions.append(a)
                    positions.append(b)
                    positions.append(d)
                    positions.append(c)

                    normals.append(faceNormal)
                    normals.append(faceNormal)
                    normals.append(faceNormal)
                    normals.append(faceNormal)

                    // Asphalt deck texture runs longitudinally along UV.x and across track width along UV.y.
                    uvs.append(SIMD2<Float>(uLenA, pv0.u))
                    uvs.append(SIMD2<Float>(uLenA, pv1.u))
                    uvs.append(SIMD2<Float>(uLenB, pv1.u))
                    uvs.append(SIMD2<Float>(uLenB, pv0.u))

                    indices.append(base)
                    indices.append(base + 1)
                    indices.append(base + 2)
                    indices.append(base)
                    indices.append(base + 2)
                    indices.append(base + 3)
                }
            }
        }

        guard !indices.isEmpty else { return nil }

        var descriptor = MeshDescriptor(name: name)
        descriptor.positions = MeshBuffer(positions)
        descriptor.normals = MeshBuffer(normals)
        descriptor.textureCoordinates = MeshBuffer(uvs)
        descriptor.primitives = .triangles(indices)
        return try? MeshResource.generate(from: [descriptor])
    }

    // MARK: - Start / Finish Checkered Marker & Overhead Gantry

    private static func buildStartFinishMarker(at sample: TrackSplineSample) -> Entity {
        let container = Entity()
        container.name = startFinishName
        container.position = sample.position

        // Align local axes: +X = right, +Y = world up, -Z = track forward tangent projected onto XZ.
        let flatForward = simd_normalize(SIMD3<Float>(sample.tangent.x, 0, sample.tangent.z))
        let yaw = SpatialMath.yawForForwardMinusZ(dx: flatForward.x, dz: flatForward.z)
        container.orientation = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))

        // Checkered strip lying flush just above the asphalt road deck.
        let stripWidth = roadHalfWidth * 1.98
        let stripLength: Float = 0.012
        let stripMesh = MeshResource.generatePlane(width: stripWidth, depth: stripLength)
        let checkeredTex = makeCheckeredTexture()
        var stripMat = UnlitMaterial()
        if let checkeredTex {
            stripMat.color = .init(tint: .white, texture: .init(checkeredTex))
        } else {
            stripMat.color = .init(tint: .white)
        }
        let stripEntity = ModelEntity(mesh: stripMesh, materials: [stripMat])
        stripEntity.name = "start_finish_strip"
        stripEntity.position = SIMD3<Float>(0, deckTopY + 0.0005, 0)
        container.addChild(stripEntity)

        // Subtle overhead anodized timing gantry arch.
        let pillarX = curbOuterWidth + 0.0042
        let pillarHeight: Float = 0.036
        var gantryMat = PhysicallyBasedMaterial()
        gantryMat.baseColor = .init(tint: UIColor(red: 0.16, green: 0.18, blue: 0.22, alpha: 1.0))
        gantryMat.metallic = .init(floatLiteral: 0.85)
        gantryMat.roughness = .init(floatLiteral: 0.24)

        let pillarMesh = MeshResource.generateBox(width: 0.0032, height: pillarHeight, depth: 0.0046, cornerRadius: 0.0008)
        let leftPillar = ModelEntity(mesh: pillarMesh, materials: [gantryMat])
        leftPillar.position = SIMD3<Float>(-pillarX, deckTopY + pillarHeight * 0.5 - 0.004, 0)
        container.addChild(leftPillar)

        let rightPillar = ModelEntity(mesh: pillarMesh, materials: [gantryMat])
        rightPillar.position = SIMD3<Float>(pillarX, deckTopY + pillarHeight * 0.5 - 0.004, 0)
        container.addChild(rightPillar)

        let beamWidth = pillarX * 2.0 + 0.004
        let beamMesh = MeshResource.generateBox(width: beamWidth, height: 0.0048, depth: 0.0056, cornerRadius: 0.0010)
        let beam = ModelEntity(mesh: beamMesh, materials: [gantryMat])
        beam.position = SIMD3<Float>(0, deckTopY + pillarHeight - 0.003, 0)
        container.addChild(beam)

        // Crisp illuminated red start-light strip embedded under the gantry bridge.
        var lightMat = UnlitMaterial()
        lightMat.color = .init(tint: UIColor(red: 1.0, green: 0.18, blue: 0.16, alpha: 1.0))
        let lightBarMesh = MeshResource.generateBox(width: roadHalfWidth * 1.45, height: 0.0016, depth: 0.0022, cornerRadius: 0.0005)
        let lightBar = ModelEntity(mesh: lightBarMesh, materials: [lightMat])
        lightBar.position = SIMD3<Float>(0, deckTopY + pillarHeight - 0.0056, 0)
        container.addChild(lightBar)

        return container
    }

    private static func makeCheckeredTexture() -> TextureResource? {
        if let cached = checkeredTextureCache {
            return cached
        }
        let cols = 12
        let rows = 4
        let cell: CGFloat = 16
        let size = CGSize(width: CGFloat(cols) * cell, height: CGFloat(rows) * cell)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            for r in 0..<rows {
                for c in 0..<cols {
                    let isWhite = (r + c).isMultiple(of: 2)
                    let color = isWhite
                        ? UIColor(white: 0.96, alpha: 1.0)
                        : UIColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1.0)
                    cg.setFillColor(color.cgColor)
                    cg.fill(CGRect(x: CGFloat(c) * cell, y: CGFloat(r) * cell, width: cell, height: cell))
                }
            }
        }
        let tex = SpatialTextureFactory.makeTexture(from: image, semantic: .color)
        checkeredTextureCache = tex
        return tex
    }

    // MARK: - Corner Number Billboards

    private static func buildCornerBillboards(
        corners: [CircuitCorner],
        samples: [TrackSplineSample],
        normalizer: TrackCoordinateNormalizer
    ) -> Entity {
        let container = Entity()
        container.name = cornersContainerName

        guard !samples.isEmpty else { return container }

        for corner in corners {
            let normPos = normalizer.normalize(corner.position)

            // Locate nearest spline sample to push the plaque neatly outside the corner apex.
            var bestIdx = 0
            var bestDistSq = Float.greatestFiniteMagnitude
            for (idx, sample) in samples.enumerated() {
                let d2 = simd_length_squared(SIMD2<Float>(sample.position.x - normPos.x, sample.position.z - normPos.z))
                if d2 < bestDistSq {
                    bestDistSq = d2
                    bestIdx = idx
                }
            }

            let nearest = samples[bestIdx]
            var outward = SIMD3<Float>(normPos.x - nearest.position.x, 0, normPos.z - nearest.position.z)
            if simd_length_squared(outward) > 1e-5 {
                outward = simd_normalize(outward)
            } else {
                // Estimate curvature vector pointing inward; negate to place marker outside the turn.
                let prev = samples[(bestIdx - 3 + samples.count) % samples.count].position
                let next = samples[(bestIdx + 3) % samples.count].position
                let inward = SIMD3<Float>(
                    (prev.x + next.x) * 0.5 - nearest.position.x,
                    0,
                    (prev.z + next.z) * 0.5 - nearest.position.z
                )
                outward = simd_length_squared(inward) > 1e-6 ? -simd_normalize(inward) : nearest.right
            }

            let plaquePos = nearest.position + outward * 0.044 + SIMD3<Float>(0, 0.022, 0)
            let label = corner.label
            let tex = makeCornerTexture(label: label)

            let aspect: Float = label.count >= 3 ? 1.42 : (label.count == 2 ? 1.22 : 1.0)
            let height: Float = 0.022
            let width = height * aspect
            let plane = MeshResource.generatePlane(width: width, height: height)

            var mat = UnlitMaterial()
            if let tex {
                mat.color = .init(tint: .white, texture: .init(tex))
            } else {
                mat.color = .init(tint: .white)
            }
            mat.blending = .transparent(opacity: .init(floatLiteral: 0.96))

            let plaque = ModelEntity(mesh: plane, materials: [mat])
            plaque.name = "corner_\(label)"
            plaque.position = plaquePos
            plaque.components.set(BillboardComponent())
            container.addChild(plaque)
        }

        return container
    }

    private static func makeCornerTexture(label: String) -> TextureResource? {
        if let cached = cornerTextureCache[label] {
            return cached
        }
        let width: CGFloat = label.count >= 3 ? 114 : (label.count == 2 ? 98 : 80)
        let height: CGFloat = 80
        let size = CGSize(width: width, height: height)

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false

        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            let rect = CGRect(x: 4, y: 4, width: width - 8, height: height - 8)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: rect.height * 0.5)

            // Obsidian translucent pill fill.
            cg.saveGState()
            cg.addPath(path.cgPath)
            cg.setFillColor(UIColor(red: 0.055, green: 0.068, blue: 0.095, alpha: 0.90).cgColor)
            cg.fillPath()

            // Razor-thin cool metallic border.
            cg.addPath(path.cgPath)
            cg.setStrokeColor(UIColor(white: 1.0, alpha: 0.42).cgColor)
            cg.setLineWidth(3.0)
            cg.strokePath()
            cg.restoreGState()

            let font = UIFont.monospacedDigitSystemFont(ofSize: label.count >= 3 ? 34 : 40, weight: .bold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.white
            ]
            let attrStr = NSAttributedString(string: label, attributes: attrs)
            let textSize = attrStr.size()
            let origin = CGPoint(
                x: (width - textSize.width) * 0.5,
                y: (height - textSize.height) * 0.5
            )
            attrStr.draw(at: origin)
        }

        let tex = SpatialTextureFactory.makeTexture(from: image, semantic: .color)
        if let tex {
            cornerTextureCache[label] = tex
        }
        return tex
    }

    // MARK: - Subtle Tabletop Plinth & Elevation Pins

    private static func buildPlinth(samples: [TrackSplineSample]) -> Entity {
        let plinthGroup = Entity()
        plinthGroup.name = plinthName

        // Leave a narrow rim outside the raised curbs on each axis.
        var halfSize = SIMD2<Float>.zero
        for sample in samples {
            halfSize = simd_max(halfSize, abs(SIMD2<Float>(sample.position.x, sample.position.z)))
        }
        let rim = bevelOuterWidth + 0.022
        let width = 2 * (halfSize.x + rim)
        let depth = 2 * (halfSize.y + rim)
        let topPlane = MeshResource.generatePlane(width: width, depth: depth)
        var gridMat = UnlitMaterial()
        if let tex = makePlinthTexture(width: width, depth: depth) {
            gridMat.color = .init(tint: .white, texture: .init(tex))
        } else {
            gridMat.color = .init(tint: UIColor(white: 0.14, alpha: 0.35))
        }
        gridMat.blending = .transparent(opacity: .init(floatLiteral: 0.92))
        gridMat.faceCulling = .none

        let gridEntity = ModelEntity(mesh: topPlane, materials: [gridMat])
        gridEntity.position = SIMD3<Float>(0, plinthTopY, 0)
        plinthGroup.addChild(gridEntity)

        // Subtle beveled solid underside tray so the plinth feels architectural from low angles.
        let trayMesh = MeshResource.generateBox(width: width - 0.03, height: 0.0032, depth: depth - 0.03, cornerRadius: 0.035)
        var trayMat = PhysicallyBasedMaterial()
        trayMat.baseColor = .init(tint: UIColor(red: 0.04, green: 0.05, blue: 0.075, alpha: 1.0))
        trayMat.metallic = .init(floatLiteral: 0.65)
        trayMat.roughness = .init(floatLiteral: 0.35)
        trayMat.blending = .transparent(opacity: .init(floatLiteral: 0.38))

        let tray = ModelEntity(mesh: trayMesh, materials: [trayMat])
        tray.position = SIMD3<Float>(0, plinthTopY - 0.0022, 0)
        plinthGroup.addChild(tray)

        return plinthGroup
    }

    /// Minimalist hairline vertical stems underneath elevated sections (e.g. Eau Rouge / Raidillon)
    /// so hills visibly rise above the reference plane in stereo vision.
    private static func buildElevationPins(
        samples: [TrackSplineSample],
        normalizer: TrackCoordinateNormalizer
    ) -> Entity {
        let group = Entity()
        group.name = "elevation_pins"
        guard normalizer.maxNormalizedElevation > 0.012, samples.count >= 24 else {
            return group
        }

        var pinMat = PhysicallyBasedMaterial()
        pinMat.baseColor = .init(tint: UIColor(white: 0.56, alpha: 1.0))
        pinMat.metallic = .init(floatLiteral: 0.85)
        pinMat.roughness = .init(floatLiteral: 0.25)
        pinMat.blending = .transparent(opacity: .init(floatLiteral: 0.42))

        let strideCount = max(samples.count / 24, 1)
        var idx = 0
        while idx < samples.count {
            let s = samples[idx]
            let topY = s.position.y + bottomY + 0.0005
            let height = topY - plinthTopY
            if height > 0.018 {
                let pinMesh = MeshResource.generateCylinder(height: height, radius: 0.0011)
                let pin = ModelEntity(mesh: pinMesh, materials: [pinMat])
                pin.position = SIMD3<Float>(s.position.x, plinthTopY + height * 0.5, s.position.z)
                group.addChild(pin)
            }
            idx += strideCount
        }
        return group
    }

    private static func makePlinthTexture(width: Float, depth: Float) -> TextureResource? {
        let size = CGSize(width: (CGFloat(width) * 1024).rounded(), height: (CGFloat(depth) * 1024).rounded())
        if let cached = plinthTextureCache, cached.size == size {
            return cached.texture
        }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false

        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            let outerRect = CGRect(x: 16, y: 16, width: size.width - 32, height: size.height - 32)
            let cornerRadius: CGFloat = 36
            let outerPath = UIBezierPath(roundedRect: outerRect, cornerRadius: cornerRadius)

            // Clip grid cleanly inside rounded architectural base.
            cg.saveGState()
            cg.addPath(outerPath.cgPath)
            cg.clip()

            // Very dark translucent obsidian tint.
            cg.setFillColor(UIColor(red: 0.035, green: 0.044, blue: 0.068, alpha: 0.34).cgColor)
            cg.fill(outerRect)

            // Subtle Cartesian wireframe grid.
            cg.setStrokeColor(UIColor(white: 1.0, alpha: 0.065).cgColor)
            cg.setLineWidth(1.5)
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
            for offset in stride(from: -512, through: 512, by: 64) {
                let x = center.x + CGFloat(offset)
                let y = center.y + CGFloat(offset)
                cg.move(to: CGPoint(x: x, y: 0))
                cg.addLine(to: CGPoint(x: x, y: size.height))
                cg.move(to: CGPoint(x: 0, y: y))
                cg.addLine(to: CGPoint(x: size.width, y: y))
            }
            cg.strokePath()

            // Concentric radar / telemetry reference rings.
            cg.setStrokeColor(UIColor(white: 1.0, alpha: 0.085).cgColor)
            cg.setLineWidth(1.5)
            for radius in [160, 310, 445] as [CGFloat] {
                let ring = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                cg.strokeEllipse(in: ring)
            }

            // Crosshair origin tick lines.
            cg.setStrokeColor(UIColor(white: 1.0, alpha: 0.14).cgColor)
            cg.setLineWidth(2.0)
            cg.move(to: CGPoint(x: center.x - 36, y: center.y))
            cg.addLine(to: CGPoint(x: center.x + 36, y: center.y))
            cg.move(to: CGPoint(x: center.x, y: center.y - 36))
            cg.addLine(to: CGPoint(x: center.x, y: center.y + 36))
            cg.strokePath()
            cg.restoreGState()

            // Crisp metallic outer rim + fine inner bevel line.
            cg.addPath(outerPath.cgPath)
            cg.setStrokeColor(UIColor(white: 1.0, alpha: 0.28).cgColor)
            cg.setLineWidth(3.0)
            cg.strokePath()

            let innerRect = outerRect.insetBy(dx: 10, dy: 10)
            let innerPath = UIBezierPath(roundedRect: innerRect, cornerRadius: cornerRadius - 8)
            cg.addPath(innerPath.cgPath)
            cg.setStrokeColor(UIColor(white: 1.0, alpha: 0.10).cgColor)
            cg.setLineWidth(1.5)
            cg.strokePath()
        }

        let tex = SpatialTextureFactory.makeTexture(from: image, semantic: .color)
        if let tex { plinthTextureCache = (size, tex) }
        return tex
    }
}

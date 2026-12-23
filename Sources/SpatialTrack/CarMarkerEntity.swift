import Foundation
import PitWallShared
import RealityKit
import UIKit
import simd

// MARK: - Car Driver Component

/// RealityKit component storing per-driver identity, velocity heading state, and selection state.
public struct CarDriverComponent: Component, Sendable {
    public var driverNumber: Int
    public var lastPosition: SIMD3<Float>
    public var lastHeadingRadians: Float
    public var lastPitchRadians: Float
    public var isSelected: Bool
    public var hasValidPosition: Bool

    public init(
        driverNumber: Int,
        lastPosition: SIMD3<Float> = .zero,
        lastHeadingRadians: Float = 0,
        lastPitchRadians: Float = 0,
        isSelected: Bool = false,
        hasValidPosition: Bool = false
    ) {
        self.driverNumber = driverNumber
        self.lastPosition = lastPosition
        self.lastHeadingRadians = lastHeadingRadians
        self.lastPitchRadians = lastPitchRadians
        self.isSelected = isSelected
        self.hasValidPosition = hasValidPosition
    }
}

// MARK: - Car Marker Entity

/// Shared parts from the cockpit USDZ, whose local forward axis is -Z.
@MainActor
enum FormulaCarAsset {
    static let flapPivot = SIMD3<Float>(0, 0.895, 2.60)
    static let closedAngle: Float = -0.54
    static func axlePosition(_ n: Int) -> SIMD3<Float> {
        let side: Float = n.isMultiple(of: 2) ? 1 : -1
        return [side * (n < 5 ? 0.8 : 0.76), n < 5 ? 0.34 : 0.36, n < 5 ? -1.34 : 1.69]
    }

    private static let parts = Task { @MainActor () -> [String: MeshResource]? in
        let roles = ["Livery", "Carbon", "Black", "Accent", "Rain", "Flap"]
        let wheels = (3...6).flatMap { n in ["Tire","Rim","Band","Hub"].map { "Axle\(n)" + $0 } }
        let asset = try? await Entity(named: "PitWallFormula.usdz")
        var meshes: [String: MeshResource] = [:]
        for name in roles + wheels {
            guard let mesh = asset?.findEntity(named: name)?.components[ModelComponent.self]?.mesh else {
                print("Formula mesh missing: \(name). Using built-in car.")
                return nil
            }
            meshes[name] = mesh
        }
        return meshes
    }

    static func loadParts() async -> [String: MeshResource]? { await parts.value }

    // Bake wheel and closed flap transforms once. The whole grid shares one
    // three-material mesh, without a hierarchy of animated parts per marker.
    private(set) static var mapMesh: MeshResource?
    static func prepareMapMesh() async {
        guard let meshes = await loadParts(), mapMesh == nil else { return }
        var groups = [["Livery", "Flap"], ["Black", "Carbon", "Rain"], ["Accent"]]
        var offsets = ["Flap": flapPivot]
        for n in 3...6 {
            for (suffix, group) in [("Hub",0), ("Tire",1), ("Rim",1), ("Band",2)] {
                let key = "Axle\(n)" + suffix
                offsets[key] = axlePosition(n)
                groups[group].append(key)
            }
        }

        var descriptors: [MeshDescriptor] = []
        for (index, names) in groups.enumerated() {
            var positions: [SIMD3<Float>] = []
            var normals: [SIMD3<Float>] = []
            var indices: [UInt32] = []
            for name in names {
                guard let mesh = meshes[name] else { return }
                let rotation = simd_quatf(angle: name == "Flap" ? closedAngle : 0, axis: [1,0,0])
                let offset = offsets[name] ?? .zero
                for model in mesh.contents.models {
                    for part in model.parts {
                        guard let triangles = part.triangleIndices, let directions = part.normals else { return }
                        let base = UInt32(positions.count)
                        indices += triangles.elements.map { $0 + base }
                        positions += part.positions.elements.map { (rotation.act($0) + offset) * (0.030 / 5.28) }
                        normals += directions.elements.map { rotation.act($0) }
                    }
                }
            }
            var descriptor = MeshDescriptor(name: names[0])
            descriptor.positions = MeshBuffer(positions)
            descriptor.normals = MeshBuffer(normals)
            descriptor.primitives = .triangles(indices)
            descriptor.materials = .allFaces(UInt32(index))
            descriptors.append(descriptor)
        }
        do {
            mapMesh = try MeshResource.generate(from: descriptors)
        } catch {
            print("Unable to prepare track car mesh: \(error)")
        }
    }
}

/// Sleek miniature 3D F1 car marker with team-colored sculpted shell, base halo ring,
/// floating acronym billboard, and visionOS gaze/pinch selection components.
@MainActor
public final class CarMarkerEntity: Entity {
    public let driver: DriverInfo

    private let bodyContainer = Entity()
    private let haloRing: ModelEntity
    private let tagEntity: ModelEntity

    private let unselectedHaloMat: PhysicallyBasedMaterial
    private let selectedHaloMat: PhysicallyBasedMaterial
    private let normalTagMat: UnlitMaterial
    private let selectedTagMat: UnlitMaterial

    private static let bodyContainerName = "car_body_container"
    private static let haloRingName = "halo_ring"
    private static let tagEntityName = "driver_tag_billboard"

    private static let normalTagY: Float = 0.032
    private static let selectedTagY: Float = 0.040

    private static var tagTextureCache: [String: TextureResource] = [:]
    private static var sharedMonocoqueMesh: MeshResource?
    private static var sharedHaloMesh: MeshResource?

    public required init() {
        fatalError("Use init(driver:) to create a CarMarkerEntity.")
    }

    public init(driver: DriverInfo) {
        self.driver = driver

        let teamColor = UIColor(rgbColor: driver.teamColorRGB)
        let teamBright = teamColor.adjustedBrightness(by: 1.25)

        // Pre-build halo materials so selection and pulse animation allocate zero textures/meshes.
        var baseHalo = PhysicallyBasedMaterial()
        baseHalo.baseColor = .init(tint: teamColor)
        baseHalo.roughness = .init(floatLiteral: 0.25)
        baseHalo.metallic = .init(floatLiteral: 0.15)
        baseHalo.emissiveColor = .init(color: teamColor)
        baseHalo.emissiveIntensity = 0.72
        baseHalo.blending = .transparent(opacity: .init(floatLiteral: 0.62))
        self.unselectedHaloMat = baseHalo

        var activeHalo = PhysicallyBasedMaterial()
        activeHalo.baseColor = .init(tint: teamBright)
        activeHalo.roughness = .init(floatLiteral: 0.18)
        activeHalo.metallic = .init(floatLiteral: 0.10)
        activeHalo.emissiveColor = .init(color: teamBright)
        activeHalo.emissiveIntensity = 2.6
        activeHalo.blending = .transparent(opacity: .init(floatLiteral: 0.94))
        self.selectedHaloMat = activeHalo

        let haloMesh = Self.makeHaloRingMesh()
        self.haloRing = ModelEntity(mesh: haloMesh, materials: [baseHalo])
        self.haloRing.name = Self.haloRingName
        self.haloRing.position = SIMD3<Float>(0, 0.0005, 0)

        // Pre-render cached normal and selected floating driver acronym billboard textures & materials.
        let normalTex = Self.makeDriverTagTexture(
            acronym: driver.acronym,
            hex: driver.normalizedHex,
            teamColor: teamColor,
            isSelected: false
        )
        let selectedTex = Self.makeDriverTagTexture(
            acronym: driver.acronym,
            hex: driver.normalizedHex,
            teamColor: teamColor,
            isSelected: true
        )

        var normalMat = UnlitMaterial()
        if let normalTex {
            normalMat.color = .init(tint: .white, texture: .init(normalTex))
        } else {
            normalMat.color = .init(tint: .white)
        }
        normalMat.blending = .transparent(opacity: .init(floatLiteral: 0.96))
        self.normalTagMat = normalMat

        var selectedMat = UnlitMaterial()
        if let tex = selectedTex ?? normalTex {
            selectedMat.color = .init(tint: .white, texture: .init(tex))
        } else {
            selectedMat.color = .init(tint: .white)
        }
        selectedMat.blending = .transparent(opacity: .init(floatLiteral: 1.0))
        self.selectedTagMat = selectedMat

        let tagPlane = MeshResource.generatePlane(width: 0.056, height: 0.021)
        self.tagEntity = ModelEntity(mesh: tagPlane, materials: [normalMat])
        self.tagEntity.name = Self.tagEntityName
        self.tagEntity.position = SIMD3<Float>(0, Self.normalTagY, 0)
        self.tagEntity.components.set(BillboardComponent())

        super.init()

        CarDriverComponent.registerComponent()
        self.name = "car_\(driver.driverNumber)_\(driver.acronym)"

        self.bodyContainer.name = Self.bodyContainerName
        Self.populateSculptedCarGeometry(into: self.bodyContainer, teamColor: teamColor)

        addChild(self.haloRing)
        addChild(self.bodyContainer)
        addChild(self.tagEntity)

        // Configure visionOS gaze hover, tap targeting, and generous pinch sphere collision.
        components.set(CarDriverComponent(driverNumber: driver.driverNumber))
        components.set(CollisionComponent(shapes: [.generateSphere(radius: 0.032)]))
        components.set(InputTargetComponent())
        components.set(HoverEffectComponent())
    }

    // MARK: - Selection State

    /// Visually highlights or clears selection state for this driver marker.
    public func setSelected(_ selected: Bool) {
        if var comp = components[CarDriverComponent.self] {
            comp.isSelected = selected
            components.set(comp)
        }

        let targetScale: Float = selected ? 1.28 : 1.0
        bodyContainer.scale = SIMD3<Float>(repeating: targetScale)

        let haloScale: Float = selected ? 1.42 : 1.0
        haloRing.scale = SIMD3<Float>(haloScale, 1.0, haloScale)
        haloRing.model?.materials = [selected ? selectedHaloMat : unselectedHaloMat]

        tagEntity.position.y = selected ? Self.selectedTagY : Self.normalTagY
        tagEntity.model?.materials = [selected ? selectedTagMat : normalTagMat]
    }

    /// Lightweight pulse helper called by `CarTelemetrySystem` only when this car is selected.
    public func applySelectionPulse(phase: Float) {
        let wave = 0.5 + 0.5 * sin(phase * 4.8)
        let scale = 1.38 + 0.14 * wave
        haloRing.scale = SIMD3<Float>(scale, 1.0, scale)

        var mat = selectedHaloMat
        mat.emissiveIntensity = 2.0 + 1.2 * wave
        haloRing.model?.materials = [mat]
    }

    // MARK: - Sculpted F1 Miniature Geometry (`-Z` Forward)

    private static func populateSculptedCarGeometry(into container: Entity, teamColor: UIColor) {
        // Metallic team livery shell with subtle self-illumination so cars pop on dark graphite tarmac.
        var bodyMat = PhysicallyBasedMaterial()
        bodyMat.baseColor = .init(tint: teamColor)
        bodyMat.metallic = .init(floatLiteral: 0.72)
        bodyMat.roughness = .init(floatLiteral: 0.22)
        bodyMat.emissiveColor = .init(color: teamColor)
        bodyMat.emissiveIntensity = 0.28

        // Dark satin carbon fiber for wings, floor, and airbox trim.
        var carbonMat = PhysicallyBasedMaterial()
        carbonMat.baseColor = .init(tint: UIColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1.0))
        carbonMat.metallic = .init(floatLiteral: 0.45)
        carbonMat.roughness = .init(floatLiteral: 0.36)

        if let mesh = FormulaCarAsset.mapMesh {
            let accent = SimpleMaterial(color: .lightGray, roughness: 0.35, isMetallic: true)
            container.addChild(ModelEntity(mesh: mesh, materials: [bodyMat, carbonMat, accent]))
            return
        }

        // Glossy tinted obsidian cockpit canopy / helmet dome.
        var canopyMat = PhysicallyBasedMaterial()
        canopyMat.baseColor = .init(tint: UIColor(red: 0.03, green: 0.04, blue: 0.06, alpha: 1.0))
        canopyMat.metallic = .init(floatLiteral: 0.90)
        canopyMat.roughness = .init(floatLiteral: 0.10)

        // Matte racing slick tire rubber.
        var tireMat = PhysicallyBasedMaterial()
        tireMat.baseColor = .init(tint: UIColor(red: 0.06, green: 0.06, blue: 0.07, alpha: 1.0))
        tireMat.metallic = .init(floatLiteral: 0.05)
        tireMat.roughness = .init(floatLiteral: 0.85)

        // Sculpted monocoque fuselage.
        let bodyMesh = makeMonocoqueMesh()
        let body = ModelEntity(mesh: bodyMesh, materials: [bodyMat])
        container.addChild(body)

        // Carbon floor plank.
        let floorMesh = MeshResource.generateBox(width: 0.0112, height: 0.0010, depth: 0.0210, cornerRadius: 0.0004)
        let floor = ModelEntity(mesh: floorMesh, materials: [carbonMat])
        floor.position = SIMD3<Float>(0, 0.0018, 0.0015)
        container.addChild(floor)

        // Front wing spanning ahead of the nose tip (`-Z`).
        let frontWingMesh = MeshResource.generateBox(width: 0.0136, height: 0.0009, depth: 0.0036, cornerRadius: 0.0003)
        let frontWing = ModelEntity(mesh: frontWingMesh, materials: [carbonMat])
        frontWing.position = SIMD3<Float>(0, 0.0019, -0.0128)
        container.addChild(frontWing)

        // Team-color front wing endplates for crisp nose cue from overhead view.
        let frontEndplateMesh = MeshResource.generateBox(width: 0.0008, height: 0.0022, depth: 0.0038, cornerRadius: 0.0002)
        for side: Float in [-1, 1] {
            let plate = ModelEntity(mesh: frontEndplateMesh, materials: [bodyMat])
            plate.position = SIMD3<Float>(side * 0.0067, 0.0026, -0.0128)
            container.addChild(plate)
        }

        // Rear wing plane + upright endplates (`+Z`).
        let rearWingMesh = MeshResource.generateBox(width: 0.0108, height: 0.0010, depth: 0.0034, cornerRadius: 0.0003)
        let rearWing = ModelEntity(mesh: rearWingMesh, materials: [carbonMat])
        rearWing.position = SIMD3<Float>(0, 0.0072, 0.0124)
        container.addChild(rearWing)

        let rearEndplateMesh = MeshResource.generateBox(width: 0.0009, height: 0.0046, depth: 0.0040, cornerRadius: 0.0002)
        for side: Float in [-1, 1] {
            let plate = ModelEntity(mesh: rearEndplateMesh, materials: [bodyMat])
            plate.position = SIMD3<Float>(side * 0.0054, 0.0056, 0.0124)
            container.addChild(plate)
        }

        // Dark cockpit canopy & driver helmet cue.
        let canopyMesh = MeshResource.generateBox(width: 0.0042, height: 0.0026, depth: 0.0074, cornerRadius: 0.0012)
        let canopy = ModelEntity(mesh: canopyMesh, materials: [canopyMat])
        canopy.position = SIMD3<Float>(0, 0.0058, -0.0006)
        container.addChild(canopy)

        // Four low-profile racing tires mounted at wheel corners.
        let frontTireMesh = MeshResource.generateCylinder(height: 0.0024, radius: 0.0024)
        let rearTireMesh = MeshResource.generateCylinder(height: 0.0030, radius: 0.0026)
        let tireRot = simd_quatf(angle: .pi * 0.5, axis: SIMD3<Float>(0, 0, 1))

        for side: Float in [-1, 1] {
            let frontTire = ModelEntity(mesh: frontTireMesh, materials: [tireMat])
            frontTire.orientation = tireRot
            frontTire.position = SIMD3<Float>(side * 0.0058, 0.0024, -0.0086)
            container.addChild(frontTire)

            let rearTire = ModelEntity(mesh: rearTireMesh, materials: [tireMat])
            rearTire.orientation = tireRot
            rearTire.position = SIMD3<Float>(side * 0.0061, 0.0026, 0.0086)
            container.addChild(rearTire)
        }
    }

    /// Generates a cached tapered aerodynamic F1 fuselage loft along `-Z` (nose) to `+Z` (rear).
    static func makeMonocoqueMesh() -> MeshResource {
        if let cached = sharedMonocoqueMesh {
            return cached
        }

        struct Section {
            let z: Float
            let halfW: Float
            let yBottom: Float
            let yMid: Float
            let yTop: Float
            let topHalfW: Float
        }

        let sections: [Section] = [
            Section(z: -0.0148, halfW: 0.0012, yBottom: 0.0020, yMid: 0.0026, yTop: 0.0030, topHalfW: 0.0008),
            Section(z: -0.0102, halfW: 0.0026, yBottom: 0.0020, yMid: 0.0034, yTop: 0.0046, topHalfW: 0.0018),
            Section(z: -0.0042, halfW: 0.0050, yBottom: 0.0021, yMid: 0.0042, yTop: 0.0058, topHalfW: 0.0028),
            Section(z: 0.0018, halfW: 0.0054, yBottom: 0.0021, yMid: 0.0044, yTop: 0.0068, topHalfW: 0.0022),
            Section(z: 0.0076, halfW: 0.0034, yBottom: 0.0022, yMid: 0.0042, yTop: 0.0064, topHalfW: 0.0012),
            Section(z: 0.0128, halfW: 0.0020, yBottom: 0.0026, yMid: 0.0038, yTop: 0.0048, topHalfW: 0.0009)
        ]

        func ringPoints(_ s: Section) -> [SIMD3<Float>] {
            [
                SIMD3<Float>(-s.topHalfW, s.yTop, s.z),
                SIMD3<Float>(s.topHalfW, s.yTop, s.z),
                SIMD3<Float>(s.halfW, s.yMid, s.z),
                SIMD3<Float>(s.halfW * 0.85, s.yBottom, s.z),
                SIMD3<Float>(-s.halfW * 0.85, s.yBottom, s.z),
                SIMD3<Float>(-s.halfW, s.yMid, s.z)
            ]
        }

        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var indices: [UInt32] = []

        func appendTriangle(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, outwardHint: SIMD3<Float>) {
            var n = simd_cross(b - a, c - a)
            let len = simd_length(n)
            guard len > 1e-8 else { return }
            n /= len
            let base = UInt32(positions.count)
            if simd_dot(n, outwardHint) >= 0 {
                positions.append(contentsOf: [a, b, c])
                normals.append(contentsOf: [n, n, n])
            } else {
                let flipped = -n
                positions.append(contentsOf: [a, c, b])
                normals.append(contentsOf: [flipped, flipped, flipped])
            }
            indices.append(contentsOf: [base, base + 1, base + 2])
        }

        for i in 0..<(sections.count - 1) {
            let rA = ringPoints(sections[i])
            let rB = ringPoints(sections[i + 1])
            let centerA = SIMD3<Float>(0, (sections[i].yBottom + sections[i].yTop) * 0.5, sections[i].z)
            let centerB = SIMD3<Float>(0, (sections[i + 1].yBottom + sections[i + 1].yTop) * 0.5, sections[i + 1].z)
            let center = (centerA + centerB) * 0.5

            for k in 0..<rA.count {
                let nextK = (k + 1) % rA.count
                let a = rA[k]
                let b = rA[nextK]
                let c = rB[k]
                let d = rB[nextK]
                let hint = ((a + b + c + d) * 0.25) - center
                appendTriangle(a, b, d, outwardHint: hint)
                appendTriangle(a, d, c, outwardHint: hint)
            }
        }

        // Nose front cap (`-Z`).
        let frontRing = ringPoints(sections[0])
        let frontCenter = SIMD3<Float>(0, 0.0025, sections[0].z - 0.0004)
        for k in 0..<frontRing.count {
            let nextK = (k + 1) % frontRing.count
            appendTriangle(frontCenter, frontRing[k], frontRing[nextK], outwardHint: SIMD3<Float>(0, 0, -1))
        }

        // Rear diffuser cap (`+Z`).
        let backRing = ringPoints(sections[sections.count - 1])
        let backCenter = SIMD3<Float>(0, 0.0036, sections[sections.count - 1].z + 0.0003)
        for k in 0..<backRing.count {
            let nextK = (k + 1) % backRing.count
            appendTriangle(backCenter, backRing[k], backRing[nextK], outwardHint: SIMD3<Float>(0, 0, 1))
        }

        var descriptor = MeshDescriptor(name: "f1_monocoque")
        descriptor.positions = MeshBuffer(positions)
        descriptor.normals = MeshBuffer(normals)
        descriptor.primitives = .triangles(indices)
        let mesh = (try? MeshResource.generate(from: [descriptor])) ?? MeshResource.generateBox(size: SIMD3<Float>(0.009, 0.005, 0.024))
        sharedMonocoqueMesh = mesh
        return mesh
    }

    /// Generates a flat luminous annulus ring in XZ facing `+Y`.
    private static func makeHaloRingMesh() -> MeshResource {
        if let cached = sharedHaloMesh {
            return cached
        }

        let segments = 32
        let innerR: Float = 0.0138
        let outerR: Float = 0.0176

        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        positions.reserveCapacity((segments + 1) * 2)
        normals.reserveCapacity((segments + 1) * 2)
        indices.reserveCapacity(segments * 6)

        let up = SIMD3<Float>(0, 1, 0)
        for i in 0...segments {
            let theta = (Float(i) / Float(segments)) * .pi * 2.0
            let cx = cos(theta)
            let sz = sin(theta)
            positions.append(SIMD3<Float>(cx * innerR, 0, sz * innerR))
            positions.append(SIMD3<Float>(cx * outerR, 0, sz * outerR))
            normals.append(up)
            normals.append(up)
        }

        for i in 0..<segments {
            let i0 = UInt32(i * 2)
            let o0 = i0 + 1
            let i1 = i0 + 2
            let o1 = i0 + 3
            // Verified CCW for +Y upward normal in right-handed XZ coordinates.
            indices.append(contentsOf: [i0, o1, o0, i0, i1, o1])
        }

        var descriptor = MeshDescriptor(name: "car_halo_ring")
        descriptor.positions = MeshBuffer(positions)
        descriptor.normals = MeshBuffer(normals)
        descriptor.primitives = .triangles(indices)
        let mesh = (try? MeshResource.generate(from: [descriptor])) ?? MeshResource.generatePlane(width: 0.032, depth: 0.032)
        sharedHaloMesh = mesh
        return mesh
    }

    // MARK: - Cached Driver Acronym Billboard Textures

    private static func makeDriverTagTexture(
        acronym: String,
        hex: String,
        teamColor: UIColor,
        isSelected: Bool
    ) -> TextureResource? {
        let key = "\(acronym)_\(hex)_\(isSelected ? "sel" : "std")"
        if let cached = tagTextureCache[key] {
            return cached
        }

        let width: CGFloat = 192
        let height: CGFloat = 72
        let size = CGSize(width: width, height: height)

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false

        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            let outerRect = CGRect(x: 4, y: 4, width: width - 8, height: height - 8)
            let cornerRadius: CGFloat = 18
            let pillPath = UIBezierPath(roundedRect: outerRect, cornerRadius: cornerRadius)

            // Translucent dark obsidian pill fill.
            cg.saveGState()
            cg.addPath(pillPath.cgPath)
            cg.clip()
            cg.setFillColor(
                UIColor(
                    red: 0.045,
                    green: 0.055,
                    blue: 0.080,
                    alpha: isSelected ? 0.96 : 0.88
                ).cgColor
            )
            cg.fill(outerRect)

            // Bold team-color left accent bar.
            let barRect = CGRect(x: outerRect.minX, y: outerRect.minY, width: 20, height: outerRect.height)
            cg.setFillColor(teamColor.cgColor)
            cg.fill(barRect)
            cg.restoreGState()

            // Crisp border (team-colored bright glow when selected, subtle glass rim when unselected).
            cg.addPath(pillPath.cgPath)
            cg.setStrokeColor(
                isSelected
                    ? teamColor.adjustedBrightness(by: 1.25).cgColor
                    : UIColor(white: 1.0, alpha: 0.30).cgColor
            )
            cg.setLineWidth(isSelected ? 5.0 : 2.5)
            cg.strokePath()

            // Crisp white bold 3-letter acronym centered cleanly to the right of the team bar.
            let displayCode = String(acronym.uppercased().prefix(3))
            let font = UIFont.systemFont(ofSize: 38, weight: .black)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.white,
                .kern: 1.4
            ]
            let text = NSAttributedString(string: displayCode, attributes: attrs)
            let textSize = text.size()
            let contentAreaX = outerRect.minX + 20
            let contentAreaW = outerRect.width - 20
            let origin = CGPoint(
                x: contentAreaX + (contentAreaW - textSize.width) * 0.5,
                y: (height - textSize.height) * 0.5
            )
            text.draw(at: origin)
        }

        let tex = SpatialTextureFactory.makeTexture(from: image, semantic: .color)
        if let tex {
            tagTextureCache[key] = tex
        }
        return tex
    }
}

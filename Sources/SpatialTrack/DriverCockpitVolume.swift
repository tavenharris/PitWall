import PitWallDataEngine
import PitWallShared
import QuartzCore
import RealityKit
import SwiftUI
import UIKit

@MainActor
struct DriverCockpitVolume: View {
    let store: LiveTelemetryStore
    let coordinator: PlaybackSyncCoordinator
    @State private var model = CockpitModel()
    @State private var viewOffset: Float = 0

    var body: some View {
        GeometryReader3D { proxy in
            let frame = proxy.frame(in: .local)
            RealityView { content in
                content.add(model.root)
                model.fit(content.convert(frame, from: .local, to: .scene))
            } update: { content in
                model.fit(content.convert(frame, from: .local, to: .scene))
            }
        }
        .gesture(DragGesture(minimumDistance: 6)
            .onChanged { model.offset = viewOffset + Float($0.translation.width) * 0.009 }
            .onEnded {
                viewOffset += Float($0.translation.width) * 0.009
                model.offset = viewOffset
            })
        .onTapGesture(count: 2) {
            viewOffset = 0
            model.offset = 0
        }
        .task {
            await model.loadCar()
            var last = CACurrentMediaTime()
            while !Task.isCancelled {
                let now = CACurrentMediaTime()
                let dt = min(0.1, now - last)
                last = now
                // The track already advances the shared clock when both volumes are visible.
                if !coordinator.openCompanionIDs.contains(PitWallConstants.volumetricWindowID),
                   store.syncClock.playbackMode.isLive || store.syncClock.isPlaying {
                    store.advanceClock(by: dt)
                }
                let time = store.effectiveTimestamp
                let driver = store.selectedDriver
                let motion = driver.map { store.cockpitMotion(for: $0.driverNumber, at: time) } ?? CockpitMotion()
                model.update(driver: driver, motion: motion, mapYaw: store.tabletopYaw, time: time, dt: Float(dt))
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }
}

// Dimensions below are millimetres, with the nose pointing along local -Z.
@MainActor
private final class CockpitModel {
    typealias V = SIMD3<Float>
    let root = Entity()
    private let carPose = Entity(), car = Entity(), body = Entity(), flap = Entity(), ball = Entity()
    private let roadContainer = Entity()
    private let aeroContainer = Entity()
    private var roadScroll: Float = 0
    private var aeroScroll: Float = 0
    private var smoothedCurvature: Float = 0
    private var lastAeroAlphaBucket = -1
    private var roadSegments: [(entity: ModelEntity, baseCenter: Float, lateralX: Float, halfLen: Float, halfWidth: Float)] = []
    private var aeroStreaks: [(entity: ModelEntity, baseZ: Float, speedFactor: Float, laneX: Float, heightY: Float)] = []
    var offset: Float = 0
    private var trackHeading: Float?
    private var loaded = false
    private var steering: [Entity] = []
    private var rolling: [Entity] = []
    private var rollAngle: Float = 0
    private var paint: [ModelEntity] = []
    private var discs: [ModelEntity] = []
    private var lamps: [ModelEntity] = []
    private var nameplate: ModelEntity?
    private var selected: DriverInfo?
    private var lastTime: Date?
    private var heatLevel = -1
    private var lampLevel = -1
    private var flash = false
    private let black = SimpleMaterial(color: UIColor(hex: "10131B"), roughness: 0.6, isMetallic: false)
    private let carbon = SimpleMaterial(color: UIColor(hex: "252C38"), roughness: 0.32, isMetallic: true)
    private let rim = SimpleMaterial(color: UIColor(hex: "8190A4"), roughness: 0.25, isMetallic: true)
    private let asphalt = SimpleMaterial(color: UIColor(hex: "1B2028"), roughness: 0.85, isMetallic: false)
    private let asphaltBand = SimpleMaterial(color: UIColor(hex: "242A34"), roughness: 0.80, isMetallic: false)
    private let kerbRed = SimpleMaterial(color: UIColor(hex: "D9261C"), roughness: 0.45, isMetallic: false)
    private let kerbWhite = SimpleMaterial(color: UIColor(hex: "E9ECF0"), roughness: 0.45, isMetallic: false)
    private let white = UnlitMaterial(color: .white)
    private let x: V = [1,0,0], y: V = [0,1,0], z: V = [0,0,1]

    // Rolling road geometry constants (millimeters in `carPose` local space, nose points along -Z).
    private static let plinthClipRadius: Float = 149.5
    private static let roadHalfWidth: Float = 47.0
    private static let roadTilePitch: Float = 20.0
    private static let roadTileCount: Int = 18
    private static let roadScrollScale: Float = 16.0
    private static let maxCurvature: Float = 0.0036

    init() {
        let light = Entity()
        light.components.set(DirectionalLightComponent(color: .white, intensity: 1300))
        light.look(at: .zero, from: [0.4,1,0.6], relativeTo: nil)
        root.addChild(light)
        buildBase()
        root.addChild(carPose)
        carPose.position = [0, 13.2, -24]
        carPose.orientation = simd_quatf(angle: 2.04, axis: y)
        carPose.addChild(car)
        carPose.addChild(roadContainer)
        carPose.addChild(aeroContainer)
        buildRollingRoad()
        buildAeroStreaks()
        car.addChild(body)
        carPose.isEnabled = false
    }

    func fit(_ bounds: BoundingBox) {
        let size = bounds.extents
        let scale = min(size.x / 316, size.z / 316, size.y / 103)
        guard scale.isFinite, scale > 0 else { return }
        root.scale = V(repeating: scale)
        root.position = [0, bounds.min.y, max(0, size.z / 2 - 158 * scale)]
    }


    @discardableResult
    private func part(_ parent: Entity, _ mesh: MeshResource, _ position: V,
                      _ material: (any RealityKit.Material)? = nil) -> ModelEntity {
        let item = ModelEntity(mesh: mesh, materials: [material ?? carbon])
        if material == nil { paint.append(item) }
        item.position = position
        parent.addChild(item)
        return item
    }

    @discardableResult
    private func box(_ parent: Entity, _ size: V, _ position: V,
                     _ material: (any RealityKit.Material)? = nil, radius: Float = 0.6) -> ModelEntity {
        part(parent, .generateBox(size: size, cornerRadius: radius), position, material)
    }

    private func buildBase() {
        let base = part(root, .generateCylinder(height: 10, radius: 155), [0,5,0], carbon)
        base.components.set(InputTargetComponent())
        base.components.set(CollisionComponent(shapes: [.generateBox(size: [280,10,280])]))
        part(root, .generateCylinder(height: 1.5, radius: 155.3), [0,8,0])
        // Outer machined bevel collar framing the full-bleed rolling road edge cleanly.
        let rimMesh = Self.makeRimCollarMesh(innerRadius: 149.0, outerRadius: 156.0, bottomY: 8.5, topY: 14.3, segments: 96)
        part(root, rimMesh, .zero, carbon)
        let accentLip = Self.makeRimCollarMesh(innerRadius: 149.2, outerRadius: 151.0, bottomY: 14.1, topY: 14.7, segments: 96)
        part(root, accentLip, .zero)
        // Lowered slightly below the rolling road deck (y = 13.0mm) to prevent Z-fighting.
        part(root, .generateCylinder(height: 3, radius: 152), [0,10.3,0], black)
        // Inset accelerometer target tucked near the outer rim so the rotating belt clears it at 0..360°.
        let gauge = Entity()
        root.addChild(gauge)
        gauge.scale = V(repeating: 0.65)
        gauge.position = [0,14,116]
        // Crisp dark backing keeps the G-force target legible when kerbs sweep underneath.
        part(gauge, .generateCylinder(height: 0.8, radius: 34), [0,-0.4,0], black)
        for (i,r) in [Float(32),31,20,19,9,8].enumerated() {
            part(gauge, .generateCylinder(height: 1, radius: r), [0,Float(i)*0.2,0],
                 i.isMultiple(of: 2) ? rim : black)
        }
        box(gauge, [61,0.4,0.5], [0,1.7,0], rim, radius: 0)
        box(gauge, [0.5,0.4,61], [0,1.7,0], rim, radius: 0)
        gauge.addChild(ball)
        part(ball, .generateSphere(radius: 6), .zero)
        part(ball, .generateSphere(radius: 2), [0,5,1], white)
        for i in 0..<25 {
            let angle = Float(i-12) * 0.081
            let lamp = box(root, [9,2.5,6], [143*sin(angle),14,143*cos(angle)], carbon, radius: 1)
            lamp.orientation = simd_quatf(angle: angle, axis: y)
            lamps.append(lamp)
        }
    }

    private static func makeRimCollarMesh(
        innerRadius: Float,
        outerRadius: Float,
        bottomY: Float,
        topY: Float,
        segments: Int
    ) -> MeshResource {
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var indices: [UInt32] = []

        func appendQuad(_ p0: SIMD3<Float>, _ p1: SIMD3<Float>, _ p2: SIMD3<Float>, _ p3: SIMD3<Float>, _ n: SIMD3<Float>) {
            let base = UInt32(positions.count)
            positions.append(contentsOf: [p0, p1, p2, p3])
            normals.append(contentsOf: [n, n, n, n])
            indices.append(contentsOf: [base, base + 1, base + 2, base, base + 2, base + 3])
        }

        for i in 0..<segments {
            let a0 = Float(i) / Float(segments) * 2.0 * .pi
            let a1 = Float(i + 1) / Float(segments) * 2.0 * .pi
            let c0 = cos(a0), s0 = sin(a0)
            let c1 = cos(a1), s1 = sin(a1)
            let nMid = simd_normalize(SIMD3<Float>((c0 + c1) * 0.5, 0, (s0 + s1) * 0.5))

            let iB0 = SIMD3<Float>(innerRadius * c0, bottomY, innerRadius * s0)
            let iT0 = SIMD3<Float>(innerRadius * c0, topY, innerRadius * s0)
            let oB0 = SIMD3<Float>(outerRadius * c0, bottomY, outerRadius * s0)
            let oT0 = SIMD3<Float>(outerRadius * c0, topY, outerRadius * s0)

            let iB1 = SIMD3<Float>(innerRadius * c1, bottomY, innerRadius * s1)
            let iT1 = SIMD3<Float>(innerRadius * c1, topY, innerRadius * s1)
            let oB1 = SIMD3<Float>(outerRadius * c1, bottomY, outerRadius * s1)
            let oT1 = SIMD3<Float>(outerRadius * c1, topY, outerRadius * s1)

            // Outer wall (+nMid), top face (+Y), inner wall (-nMid)
            appendQuad(oB0, oT0, oT1, oB1, nMid)
            appendQuad(oT0, iT0, iT1, oT1, [0, 1, 0])
            appendQuad(iT0, iB0, iB1, iT1, -nMid)
        }

        var desc = MeshDescriptor(name: "cockpit_rim_collar")
        desc.positions = MeshBuffer(positions)
        desc.normals = MeshBuffer(normals)
        desc.primitives = .triangles(indices)
        return (try? MeshResource.generate(from: [desc])) ?? .generateBox(size: SIMD3<Float>.zero)
    }

    private func buildRollingRoad() {
        // Full-bleed curved scrolling road clipped per-segment corner against the circular plinth rim.
        let deckY: Float = -0.35
        let tileLen = Self.roadTilePitch

        // Narrower asphalt sub-lanes so curved outer corners stay razor-clean inside the circle.
        let laneWidth: Float = 24.0
        let laneCenters: [Float] = [-36.0, -12.0, 12.0, 36.0]
        let bandMesh = MeshResource.generateBox(size: [laneWidth + 0.8, 0.24, tileLen + 3.0], cornerRadius: 0)
        let edgeMesh = MeshResource.generateBox(size: [1.6, 0.22, tileLen + 2.4], cornerRadius: 0)
        let dashMesh = MeshResource.generateBox(size: [2.6, 0.24, 13.0], cornerRadius: 0.2)
        // Slight overlap fills the outer arc cleanly around tight curves with zero triangular gaps.
        let kerbWidth: Float = 8.0
        let kerbMesh = MeshResource.generateBox(size: [kerbWidth, 0.42, tileLen + 3.2], cornerRadius: 0.2)

        let totalSpan = tileLen * Float(Self.roadTileCount)
        let startZ = -totalSpan * 0.5

        for i in 0..<Self.roadTileCount {
            let baseZ = startZ + Float(i) * tileLen
            let isRed = i.isMultiple(of: 2)

            let mat = isRed ? asphalt : asphaltBand
            for laneX in laneCenters {
                let band = ModelEntity(mesh: bandMesh, materials: [mat])
                band.position = [laneX, deckY - 0.14, baseZ]
                roadContainer.addChild(band)
                roadSegments.append((band, baseZ, laneX, tileLen * 0.5 + 1.5, laneWidth * 0.5))
            }

            if isRed {
                let dash = ModelEntity(mesh: dashMesh, materials: [kerbWhite])
                dash.position = [0, deckY + 0.12, baseZ]
                roadContainer.addChild(dash)
                roadSegments.append((dash, baseZ, 0, 6.5, 1.3))
            }

            for side: Float in [-1, 1] {
                let edgeX = side * (Self.roadHalfWidth - 1.4)
                let edge = ModelEntity(mesh: edgeMesh, materials: [kerbWhite])
                edge.position = [edgeX, deckY + 0.09, baseZ]
                roadContainer.addChild(edge)
                roadSegments.append((edge, baseZ, edgeX, tileLen * 0.5 + 1.2, 0.8))

                let kerbX = side * (Self.roadHalfWidth + 4.0)
                let kerb = ModelEntity(mesh: kerbMesh, materials: [isRed ? kerbRed : kerbWhite])
                kerb.position = [kerbX, deckY + 0.19, baseZ]
                roadContainer.addChild(kerb)
                roadSegments.append((kerb, baseZ, kerbX, tileLen * 0.5 + 1.6, kerbWidth * 0.5))
            }
        }
        applyRoadScroll()
    }

    private func applyRoadScroll() {
        let tileSpan = Self.roadTilePitch * Float(Self.roadTileCount)
        let wrapOrigin = -tileSpan * 0.5
        let clipRadius = Self.plinthClipRadius
        let k = smoothedCurvature

        let carX = carPose.position.x
        let carZ = carPose.position.z
        let fwd = carPose.orientation.act(z)
        let rgt = carPose.orientation.act(x)
        let fX = fwd.x, fZ = fwd.z
        let rX = rgt.x, rZ = rgt.z

        for seg in roadSegments {
            let wrapped = (seg.baseCenter + roadScroll - wrapOrigin).truncatingRemainder(dividingBy: tileSpan)
            let localZ = wrapOrigin + (wrapped < 0 ? wrapped + tileSpan : wrapped)

            // Quadratic bend centered at car (z = 0): +k curves left (-X) ahead (z < 0) and behind (z > 0).
            let curveX = -k * localZ * localZ
            let localX = seg.lateralX + curveX
            let slope = -2.0 * k * localZ
            let tangentYaw = atan(slope)

            // Unit tangent direction in root XZ plane
            let dirX = rX * slope + fX
            let dirZ = rZ * slope + fZ
            let dirLen = max(hypot(dirX, dirZ), 1e-5)
            let uX = dirX / dirLen
            let uZ = dirZ / dirLen

            let centerRX = carX + localX * rX + localZ * fX
            let centerRZ = carZ + localX * rZ + localZ * fZ

            // Exact worst-corner perpendicular distance so NO box corner ever pokes past the rim collar.
            let perpDist = abs(centerRX * (-uZ) + centerRZ * uX) + seg.halfWidth
            let maxLongSq = clipRadius * clipRadius - perpDist * perpDist
            if maxLongSq <= 0 {
                seg.entity.isEnabled = false
                continue
            }
            let maxLong = sqrt(maxLongSq)
            let b = centerRX * uX + centerRZ * uZ
            let tMin = max(-seg.halfLen, -b - maxLong)
            let tMax = min(seg.halfLen, -b + maxLong)
            if tMax <= tMin + 0.25 {
                seg.entity.isEnabled = false
                continue
            }

            let midOffset = (tMin + tMax) * 0.5
            let visibleRatio = (tMax - tMin) / (seg.halfLen * 2.0)

            seg.entity.isEnabled = true
            seg.entity.position.x = localX + slope * midOffset
            seg.entity.position.z = localZ + midOffset
            seg.entity.orientation = simd_quatf(angle: tangentYaw, axis: y)
            seg.entity.scale.z = visibleRatio
        }
    }

    private func buildAeroStreaks() {
        let streakMesh = MeshResource.generateBox(size: [0.55, 0.55, 22], cornerRadius: 0.25)
        let initialMat = UnlitMaterial(color: UIColor(red: 0.72, green: 0.90, blue: 1.0, alpha: 0.0))

        let specs: [(Float, Float, Float, Float)] = [
            (-42, 16, -80, 1.05), (42, 16, -20, 0.95),
            (-36, 30, -40, 1.15), (36, 30, -95, 1.10),
            (-22, 42, -10, 0.90), (22, 42, -65, 1.00),
            (-48, 22,  10, 0.85), (48, 22, -55, 1.20),
            (-12, 48, -75, 1.12), (12, 48, -30, 1.08)
        ]
        for (laneX, heightY, baseZ, factor) in specs {
            let entity = ModelEntity(mesh: streakMesh, materials: [initialMat])
            entity.position = [laneX, heightY, baseZ]
            entity.isEnabled = false
            aeroContainer.addChild(entity)
            aeroStreaks.append((entity: entity, baseZ: baseZ, speedFactor: factor, laneX: laneX, heightY: heightY))
        }
    }

    // The bundled USDZ uses meters. Extract mesh resources once so wheel hubs,
    // bodywork and the rear flap have independent pivots and materials.
    func loadCar() async {
        guard !loaded else { return }
        guard let meshes = await FormulaCarAsset.loadParts() else {
            car.scale = V(repeating: 0.78)
            buildCar()
            loaded = true
            return
        }
        loaded = true
        car.scale = V(repeating: 37)
        part(body, meshes["Livery"]!, .zero)
        part(body, meshes["Carbon"]!, .zero, carbon)
        part(body, meshes["Black"]!, .zero, black)
        part(body, meshes["Accent"]!, .zero, white)
        part(body, meshes["Rain"]!, .zero, UnlitMaterial(color: .systemRed))
        // Helmet and smoked visor under the protective halo.
        part(body, .generateSphere(radius: 0.155), [0,0.79,-0.22], white)
        box(body, [0.28,0.09,0.12], [0,0.81,-0.33], carbon, radius: 0.04)
        body.addChild(flap)
        flap.position = FormulaCarAsset.flapPivot
        part(flap, meshes["Flap"]!, .zero)

        for n in 3...6 {
            let front = n < 5
            let side: Float = n.isMultiple(of: 2) ? 1 : -1
            let axle = Entity()
            car.addChild(axle)
            axle.position = FormulaCarAsset.axlePosition(n)
            if front { steering.append(axle) }
            let wheel = Entity()
            axle.addChild(wheel)
            rolling.append(wheel)
            let prefix = "Axle\(n)"
            part(wheel, meshes[prefix+"Tire"]!, .zero, black)
            part(wheel, meshes[prefix+"Band"]!, .zero, rim)
            part(wheel, meshes[prefix+"Rim"]!, .zero, carbon)
            part(wheel, meshes[prefix+"Hub"]!, .zero)
            let face: Float = front ? 0.134 : 0.177
            let disc = part(axle, .generateCylinder(height: 0.005, radius: 0.20),
                            [side * face,0,0], carbon)
            disc.orientation = simd_quatf(angle: .pi/2, axis: z)
            discs.append(disc)
            let cap = part(axle, .generateCylinder(height: 0.005, radius: 0.142),
                           [side * (face+0.004),0,0], black)
            cap.orientation = disc.orientation
        }
    }

    private func buildCar() {
        let shell = part(body, CarMarkerEntity.makeMonocoqueMesh(), [0,-4,0])
        shell.scale = [5300,6100,8000]
        box(body, [68,3,150], [0,6,5], black)
        box(body, [94,2,22], [0,9,-109], carbon)
        box(body, [91,2,7], [0,12,-103]).orientation = simd_quatf(angle: -0.32, axis: x)
        box(body, [17,31,18], [0,33,23], radius: 6)
        box(body, [12,10,3], [0,41,13], black, radius: 1.4)
        box(body, [24,10,37], [0,33,-6], black, radius: 5)
        part(body, .generateSphere(radius: 9), [0,39,-4], white)
        box(body, [16,6,6], [0,40,-10], carbon, radius: 2.8)
        box(body, [2,12,2], [0,39,-22], carbon)
        for side: Float in [-1,1] {
            box(body, [3,12,23], [side*46,13,-109])
            box(body, [18,15,61], [side*22,18,7], radius: 6)
            box(body, [13,7,2], [side*22,19,-23], black)
            box(body, [9,3,4], [side*21,35,-22], radius: 1.4)
            box(body, [2,8,2], [side*21,31,-22], carbon)
            box(body, [2,2,32], [side*7,45,-7], carbon)
                .orientation = simd_quatf(angle: side*0.45, axis: y)
            box(body, [3,33,4], [side*8,25,94], carbon)
            box(body, [3,27,25], [side*32,43,98])
            for axle: Float in [-1,1] {
                let wide: Float = axle > 0 ? 19 : 15
                let hub: V = [side*41,18,axle*74]
                for offset: Float in [-1,1] {
                    box(body, [40,2,3], hub + [-side*18,0,offset*8], carbon)
                        .orientation = simd_quatf(angle: side*offset*0.42, axis: y)
                }
                let wheel = Entity()
                car.addChild(wheel)
                wheel.position = hub
                wheel.orientation = simd_quatf(angle: -side * .pi/2, axis: z)
                part(wheel, .generateCylinder(height: wide, radius: 18), .zero, black)
                let face = wide/2
                part(wheel, .generateCylinder(height: 1, radius: 13), [0,face,0], rim)
                let disc = part(wheel, .generateCylinder(height: 1, radius: 12), [0,face+0.6,0], carbon)
                discs.append(disc)
                part(wheel, .generateCylinder(height: 1, radius: 8), [0,face+1.2,0], black)
                part(wheel, .generateCylinder(height: 2, radius: 3), [0,face+2,0])
            }
        }
        box(body, [23,2,2], [0,45,7], carbon)
        box(body, [63,3,14], [0,40,95], carbon)
        body.addChild(flap)
        flap.position = [0,55,107]
        box(flap, [60,2,16], [0,0,-8])
        box(flap, [60,2.2,2], [0,0,-15], white)
    }

    private func select(_ driver: DriverInfo?) {
        selected = driver
        carPose.isEnabled = driver != nil
        nameplate?.removeFromParent()
        let tint = driver.map { UIColor(rgbColor: $0.teamColorRGB) } ?? .lightGray
        var livery = PhysicallyBasedMaterial()
        livery.baseColor = .init(tint: tint)
        livery.metallic = 0.38
        livery.roughness = 0.26
        livery.emissiveColor = .init(color: tint)
        livery.emissiveIntensity = 0.24
        for item in paint { item.model?.materials = [livery] }
        let title = driver.map { "\($0.acronym)  \($0.driverNumber)" } ?? "SELECT DRIVER"
        let mesh = MeshResource.generateText(title, extrusionDepth: 0.2,
            font: .systemFont(ofSize: 12, weight: .heavy))
        let label = part(root, mesh, .zero, white)
        let bounds = mesh.bounds
        let scale = 54 / max(bounds.extents.x, 0.01)
        label.scale = V(repeating: scale)
        label.orientation = simd_quatf(angle: -.pi/2, axis: x)
        label.position = V(62,14,96) - label.orientation.act(bounds.center * scale)
        nameplate = label
    }

    func update(driver: DriverInfo?, motion: CockpitMotion, mapYaw: Float, time: Date, dt: Float) {
        let changed = selected != driver || nameplate == nil
        if changed { select(driver) }
        let jump = time.timeIntervalSince(lastTime ?? time)
        lastTime = time
        let blend: Float = changed || jump < 0 || jump > 0.45 ? 1 : 1 - exp(-dt * 12)
        if changed || jump < 0 || jump > 0.45 { trackHeading = nil }
        if let heading = motion.heading { trackHeading = heading }
        let yaw = (trackHeading ?? 2.04) + mapYaw + offset
        carPose.orientation = simd_slerp(carPose.orientation, simd_quatf(angle: yaw, axis: y), blend)
        let steer = simd_quatf(angle: motion.leftG * 0.04, axis: y)
        for axle in steering { axle.orientation = simd_slerp(axle.orientation, steer, blend) }

        // Smoothly bend the rolling road into a left/right corner matching lateral acceleration.
        let targetCurvature = max(-Self.maxCurvature, min(Self.maxCurvature, motion.leftG * 0.00075))
        smoothedCurvature += (targetCurvature - smoothedCurvature) * blend

        if jump > 0 && jump < 0.45 {
            let dtStep = Float(jump)
            rollAngle = (rollAngle - motion.speed * dtStep / 0.35).truncatingRemainder(dividingBy: 2 * .pi)
            for wheel in rolling { wheel.orientation = simd_quatf(angle: rollAngle, axis: x) }

            let tileSpan = Self.roadTilePitch * Float(Self.roadTileCount)
            roadScroll = (roadScroll + motion.speed * dtStep * Self.roadScrollScale)
                .truncatingRemainder(dividingBy: tileSpan)

            // Speed-scaled wind-tunnel aero slipstream streaks fading in above ~60 km/h (16.7 m/s).
            let streakFactor = max(0, min(1, (motion.speed - 16.7) / 66.0))
            let alphaBucket = Int((streakFactor * 16).rounded())
            if alphaBucket != lastAeroAlphaBucket {
                lastAeroAlphaBucket = alphaBucket
                var streakMat = UnlitMaterial(color: UIColor(red: 0.72, green: 0.90, blue: 1.0, alpha: CGFloat(streakFactor * 0.38)))
                streakMat.blending = .transparent(opacity: .init(floatLiteral: max(0.0, streakFactor * 0.38)))
                for s in aeroStreaks {
                    s.entity.isEnabled = alphaBucket > 0
                    if alphaBucket > 0 { s.entity.model?.materials = [streakMat] }
                }
            }
            if alphaBucket > 0 {
                aeroScroll += motion.speed * dtStep * 28.0
                let span: Float = 240.0
                let halfSpan: Float = 120.0
                let lengthScale = 0.65 + streakFactor * 0.95
                for s in aeroStreaks {
                    let raw = (s.baseZ + halfSpan + aeroScroll * s.speedFactor)
                        .truncatingRemainder(dividingBy: span)
                    let zPos = raw - halfSpan
                    s.entity.position = [s.laneX - smoothedCurvature * zPos * zPos, s.heightY, zPos]
                    s.entity.scale = [1, 1, lengthScale]
                }
            }
        }
        // Always refresh road clipping so rotating or changing curve updates edge-to-edge cleanly.
        applyRoadScroll()
        let pitch = simd_quatf(angle: max(-0.031, min(0.024, motion.forwardG * 0.011)), axis: x)
        let roll = simd_quatf(angle: -motion.leftG * 0.009, axis: z)
        body.orientation = simd_slerp(body.orientation, pitch * roll, blend)
        let angle: Float = motion.wingOpen ? 0 : FormulaCarAsset.closedAngle
        flap.orientation = simd_slerp(flap.orientation, simd_quatf(angle: angle, axis: x), blend)
        var force = V(motion.leftG,0,motion.forwardG)
        force *= 25 / max(5, simd_length(force))
        ball.position += (force + V(0,8,0) - ball.position) * blend

        let heat = Int((motion.heat * 24).rounded())
        if heat != heatLevel {
            heatLevel = heat
            var glow = PhysicallyBasedMaterial()
            glow.baseColor = .init(tint: UIColor(hex: "33292A"))
            glow.emissiveColor = .init(color: UIColor(red: 1, green: 0.04 + CGFloat(heat)/55, blue: 0.01, alpha: 1))
            glow.emissiveIntensity = motion.heat * 4
            for disc in discs { disc.model?.materials = [glow] }
        }
        let lit = min(lamps.count, max(0, (motion.rpm - 5500) * lamps.count / 6500))
        let shift = motion.rpm >= 11800
        let pulse = lit > 0 && sin(time.timeIntervalSinceReferenceDate * (shift ? 22 : 9)) > 0
        if lit != lampLevel || flash != pulse {
            lampLevel = lit
            flash = pulse
            for (i, lamp) in lamps.enumerated() {
                if i >= lit { lamp.model?.materials = [carbon]; continue }
                let color: UIColor = i < 10 ? .systemGreen : (i < 19 ? .systemRed : .cyan)
                lamp.model?.materials = [UnlitMaterial(color: pulse && (shift || i == lit - 1) ? .white : color)]
            }
        }
    }
}

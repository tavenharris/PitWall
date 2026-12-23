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
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }
}

// Dimensions below are millimetres, with the nose pointing along local -Z.
@MainActor
private final class CockpitModel {
    typealias V = SIMD3<Float>
    let root = Entity()
    private let car = Entity(), body = Entity(), flap = Entity(), ball = Entity()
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
    private let white = UnlitMaterial(color: .white)
    private let x: V = [1,0,0], y: V = [0,1,0], z: V = [0,0,1]

    init() {
        let light = Entity()
        light.components.set(DirectionalLightComponent(color: .white, intensity: 1300))
        light.look(at: .zero, from: [0.4,1,0.6], relativeTo: nil)
        root.addChild(light)
        buildBase()
        root.addChild(car)
        car.position = [0,13,-20]
        car.orientation = simd_quatf(angle: 2.04, axis: y)
        car.addChild(body)
        car.isEnabled = false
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
        part(root, .generateCylinder(height: 3, radius: 152), [0,11.5,0], black)
        // Inset accelerometer target. Its axes remain fixed when the car rotates.
        let gauge = Entity()
        root.addChild(gauge)
        gauge.scale = V(repeating: 0.8)
        gauge.position = [0,14,107]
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

    // The bundled USDZ uses meters. Extract mesh resources once so wheel hubs,
    // bodywork and the rear flap have independent pivots and materials.
    func loadCar() async {
        guard !loaded else { return }
        let roles = ["Livery", "Carbon", "Black", "Accent", "Rain", "Flap"]
        let wheels = (3...6).flatMap { n in ["Tire","Rim","Band","Hub"].map { "Axle\(n)" + $0 } }
        let asset = try? await Entity(named: "PitWallFormula.usdz")
        var meshes: [String: MeshResource] = [:]
        for name in roles + wheels {
            guard let mesh = asset?.findEntity(named: name)?.components[ModelComponent.self]?.mesh else {
                print("Cockpit mesh missing: \(name). Using built-in car.")
                car.scale = V(repeating: 0.78)
                buildCar()
                loaded = true
                return
            }
            meshes[name] = mesh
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
        flap.position = [0,0.895,2.60]
        part(flap, meshes["Flap"]!, .zero)

        for n in 3...6 {
            let front = n < 5
            let side: Float = n.isMultiple(of: 2) ? 1 : -1
            let axle = Entity()
            car.addChild(axle)
            axle.position = [side * (front ? 0.8 : 0.76), front ? 0.34 : 0.36, front ? -1.34 : 1.69]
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
        car.isEnabled = driver != nil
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
        label.position = V(66,14,100) - label.orientation.act(bounds.center * scale)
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
        car.orientation = simd_slerp(car.orientation, simd_quatf(angle: yaw, axis: y), blend)
        let steer = simd_quatf(angle: motion.leftG * 0.04, axis: y)
        for axle in steering { axle.orientation = simd_slerp(axle.orientation, steer, blend) }
        if jump > 0 && jump < 0.45 {
            rollAngle = (rollAngle - motion.speed * Float(jump) / 0.35).truncatingRemainder(dividingBy: 2 * .pi)
            for wheel in rolling { wheel.orientation = simd_quatf(angle: rollAngle, axis: x) }
        }
        let pitch = simd_quatf(angle: max(-0.031, min(0.024, motion.forwardG * 0.011)), axis: x)
        let roll = simd_quatf(angle: -motion.leftG * 0.009, axis: z)
        body.orientation = simd_slerp(body.orientation, pitch * roll, blend)
        let angle: Float = motion.wingOpen ? 0 : -0.54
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

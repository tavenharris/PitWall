import Foundation
import PitWallShared
import RealityKit
import SwiftUI
import UIKit
import simd

// MARK: - Color Conversions

public extension UIColor {
    /// Creates a `UIColor` from a shared `RGBColor` value.
    convenience init(rgbColor: RGBColor, alpha: CGFloat = 1.0) {
        self.init(
            red: CGFloat(rgbColor.red),
            green: CGFloat(rgbColor.green),
            blue: CGFloat(rgbColor.blue),
            alpha: alpha
        )
    }

    /// Creates a `UIColor` from a 6-character hex string (with or without leading `#`).
    convenience init(hex: String, alpha: CGFloat = 1.0) {
        self.init(rgbColor: RGBColor(hex: hex), alpha: alpha)
    }

    /// Returns a brightness-adjusted variant for metallic highlights and emissive accents.
    func adjustedBrightness(by factor: CGFloat, alpha: CGFloat? = nil) -> UIColor {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        guard getRed(&r, green: &g, blue: &b, alpha: &a) else {
            return self
        }
        return UIColor(
            red: min(max(r * factor, 0), 1),
            green: min(max(g * factor, 0), 1),
            blue: min(max(b * factor, 0), 1),
            alpha: alpha ?? a
        )
    }
}

public extension Color {
    /// Creates a SwiftUI `Color` from a shared `RGBColor` value.
    init(rgbColor: RGBColor, opacity: Double = 1.0) {
        self.init(red: rgbColor.red, green: rgbColor.green, blue: rgbColor.blue, opacity: opacity)
    }

    /// Creates a SwiftUI `Color` from a hex string (with or without leading `#`).
    init(hex: String, opacity: Double = 1.0) {
        self.init(rgbColor: RGBColor(hex: hex), opacity: opacity)
    }
}

// MARK: - Texture & Image Utilities

@MainActor
public enum SpatialTextureFactory {
    /// Converts a `UIImage` into a RealityKit `TextureResource` using safe visionOS 2.0 options.
    public static func makeTexture(
        from image: UIImage,
        semantic: TextureResource.Semantic = .color
    ) -> TextureResource? {
        guard let cgImage = image.cgImage else { return nil }
        let options = TextureResource.CreateOptions(semantic: semantic)
        return try? TextureResource(image: cgImage, options: options)
    }
}

// MARK: - Angle & Math Utilities

public enum SpatialMath {
    /// Normalizes an angle difference to `[-pi, pi]`.
    public static func shortestAngleDelta(from current: Float, to target: Float) -> Float {
        let diff = target - current
        return atan2(sin(diff), cos(diff))
    }

    /// Smoothly interpolates between two Euler angles along the shortest arc.
    public static func lerpAngle(from current: Float, to target: Float, factor: Float) -> Float {
        let clamped = min(max(factor, 0), 1)
        return current + shortestAngleDelta(from: current, to: target) * clamped
    }

    /// Computes RealityKit yaw (radians about `+Y`) so an entity whose local forward is `-Z`
    /// points along the given horizontal direction `(dx, dz)`.
    public static func yawForForwardMinusZ(dx: Float, dz: Float) -> Float {
        atan2(-dx, -dz)
    }

    /// Clamps a `Float` value to `[lower, upper]`.
    public static func clamp(_ value: Float, _ lower: Float, _ upper: Float) -> Float {
        min(max(value, lower), upper)
    }
}

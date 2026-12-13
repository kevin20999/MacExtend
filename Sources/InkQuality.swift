import CoreImage
import Foundation

enum InkMode: String, Codable, CaseIterable {
    case office = "彩墨办公"
    case reading = "黑白阅读"
    case fast = "快速交互"

    var preset: InkTuning {
        switch self {
        case .office: return InkTuning(contrast: 30, text: 45, saturation: 65, paper: 32, sharpness: 26)
        case .reading: return InkTuning(contrast: 45, text: 58, saturation: 0, paper: 55, sharpness: 32)
        case .fast: return InkTuning(contrast: 24, text: 22, saturation: 57, paper: 20, sharpness: 10)
        }
    }
}

struct InkTuning: Equatable, Codable {
    var contrast, text, saturation, paper, sharpness: Double
}

enum InkScale: Int, Codable, CaseIterable {
    case native = 1240, medium = 1100, large = 992

    func dimensions(landscape: Bool) -> CGSize {
        let long = CGFloat(rawValue), short = long * 0.75
        return landscape ? CGSize(width: long, height: short) : CGSize(width: short, height: long)
    }
}

struct InkQuality: Equatable, Codable {
    var mode = InkMode.office
    var scale = InkScale.native
    var refine = true
    private var profiles = [InkMode: InkTuning]()
    var tuning: InkTuning {
        get { profiles[mode] ?? mode.preset }
        set { profiles[mode] = newValue }
    }
    var fps: Int32 { mode == .fast ? 16 : 10 }
    func jpegQuality(still: Bool) -> Double {
        if still { return 0.98 }
        switch mode {
        case .office: return 0.91
        case .reading: return 0.94
        case .fast: return 0.78
        }
    }

    // Work in sRGB. Local contrast distinguishes light text strokes from
    // flat paper. Keep any gradient dither spatially fixed across frames.
    private static let kernel = CIColorKernel(source: """
        kernel vec4 ink(__sample pixel, __sample blurred, vec4 tune, float sharp) {
            vec3 weights = vec3(0.2126, 0.7152, 0.0722);
            vec3 rgb = clamp(pixel.rgb, 0.0, 1.0);
            float y = dot(rgb, weights);
            float edge = y - dot(blurred.rgb, weights);
            vec3 chroma = rgb - vec3(y);
            float color = max(max(abs(chroma.r), abs(chroma.g)), abs(chroma.b));
            float neutral = 1.0 - smoothstep(0.025, 0.19, color);
            float l = y + tune.x * y * (1.0 - y) * (2.0*y - 1.0);
            l += tune.w * neutral * smoothstep(0.77, 0.98, y) * (1.0 - y);
            l += sharp * clamp(edge, -0.10, 0.10);
            l -= tune.y * neutral * clamp(-edge, 0.0, 0.20);
            // Prefer separation of muted colors. Limit extra chroma near gamut edges.
            float sat = tune.z - max(0.0, tune.z - 1.0) * smoothstep(0.18, 0.50, color);
            vec2 p = mod(floor(destCoord()), 2.0);
            float pattern = p.x + p.y - 2.0 * p.x * p.y - 0.5;
            l += pattern * 0.012 * smoothstep(0.05, 0.25, y) * (1.0-smoothstep(0.75, 0.95, y));
            return vec4(clamp(vec3(l) + sat * chroma, 0.0, 1.0), 1.0);
        }
        """)

    func render(_ source: CIImage) -> CIImage? {
        let t = tuning
        let args = CIVector(x: t.contrast * 0.014, y: t.text * 0.014,
                            z: mode == .reading ? 0 : t.saturation * 0.02, w: t.paper * 0.014)
        let blur = source.clampedToExtent().applyingFilter("CIGaussianBlur",
            parameters: [kCIInputRadiusKey: 1.6]).cropped(to: source.extent)
        return Self.kernel?.apply(extent: source.extent, arguments: [source, blur, args, t.sharpness * 0.012])
    }
}

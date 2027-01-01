import UIKit

/// A tight keyboard can afford the dot simulation but not a Metal device, pipelines
/// and drawables alongside the resident speech model. Draw the same grid and palette
/// into a single small view, omitting the shader's glow.
@MainActor
final class KeyboardScopeCanvas: UIView {
    private let simulation: DotScopeSimulation
    private var isDark = true
    private var look: DotScopeLook = .ios

    init?(simulation: DotScopeSimulation) {
        guard KeyboardSpeechModel.usesKirinki,
              (KeyboardParakeetSettings().keyboardLimit ?? 0) < KeyboardParakeetBudget.requiredLimit else { return nil }
        self.simulation = simulation
        super.init(frame: .zero)
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func render(isDark: Bool, look: DotScopeLook) {
        self.isDark = isDark
        self.look = look
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let pose = simulation.pose
        let tuning = simulation.tuning
        let palette = switch look {
        case .ios: DotScopePalette.palette(isDark: isDark, pose: pose, saturation: tuning.saturation)
        case .strip: DotScopePalette.strip(isDark: isDark, pose: pose, saturation: tuning.saturation)
        }
        let columns = simulation.columns, rows = simulation.rows
        let pitch = CGFloat(tuning.spacing * pose.scale)
        let originX = bounds.midX - CGFloat(columns - 1) * pitch / 2
        let originY = bounds.midY - CGFloat(rows - 1) * pitch / 2
        for column in 0..<columns {
            let x = originX + CGFloat(column) * pitch
            let edge = min(x - CGFloat(pose.leadingInset), bounds.width - CGFloat(pose.trailingInset) - x)
            guard edge > 0 else { continue }
            let fade = min(1, Float(edge) / max(1, tuning.windowFade)) * pose.opacity
            for row in 0..<rows {
                let y = originY + CGFloat(row) * pitch
                let dot = simulation.dots[row * columns + column]
                let light = dot.x
                let color = palette.base + (palette.core - palette.base) * (light * light * dot.y)
                let alpha = (0.06 * pose.grid + 0.84 * light) * fade
                let r = pitch * CGFloat(0.23 + 0.17 * light)
                context.setFillColor(red: CGFloat(color.x), green: CGFloat(color.y),
                                     blue: CGFloat(color.z), alpha: CGFloat(alpha))
                context.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
            }
        }
    }
}

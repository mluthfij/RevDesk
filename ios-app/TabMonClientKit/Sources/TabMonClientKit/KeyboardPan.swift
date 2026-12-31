import Foundation

/// Vertical pan offset that lifts the video when the soft keyboard covers a tapped point in Touch mode.
public enum KeyboardPan {
    public static func clamp(_ pan: Double, limit: Double) -> Double {
        let bound = max(0, limit)
        return max(-bound, min(0, pan))
    }

    public static func target(tapY: Double, keyboardTop: Double, margin: Double, currentPan: Double, limit: Double) -> Double {
        guard keyboardTop > 0 else { return 0 }
        let safeBottom = keyboardTop - margin
        let shift = safeBottom - tapY
        let desired = currentPan + (shift < 0 ? shift : 0)
        return clamp(desired, limit: limit)
    }
}

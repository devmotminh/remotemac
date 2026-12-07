import CFreeRDP
import Foundation

/// One mouse event in remote desktop pixels.
public struct MouseEvent: Equatable {
    public enum Button: Equatable, CaseIterable {
        case left, right, middle, x1, x2
    }

    public enum Kind: Equatable {
        case move
        case button(Button, down: Bool)
        /// Vertical wheel in Windows wheel units (WHEEL_DELTA = 120 per notch).
        /// Positive scrolls up (away from the user), as on Windows.
        case wheel(delta: Int)
        /// Horizontal wheel in Windows wheel units. Positive scrolls right, as on Windows.
        case horizontalWheel(delta: Int)
    }

    public var kind: Kind
    /// Position in remote desktop pixels. Wheel events also carry it so the server can route
    /// the wheel to the window under the pointer.
    public var x: Int
    public var y: Int

    public init(kind: Kind, x: Int, y: Int) {
        self.kind = kind
        self.x = x
        self.y = y
    }
}

/// One pointer PDU as FreeRDP sends it.
struct PointerPDU: Equatable {
    /// TRUE for TS_POINTERX_EVENT (X1/X2 buttons), FALSE for TS_POINTER_EVENT.
    var extended: Bool
    var flags: UInt16
    var x: UInt16
    var y: UInt16
}

/// Maps `MouseEvent` to RDP pointer PDUs ([MS-RDPBCGR] 2.2.8.1.1.3.1.1.3 and .4).
enum PointerEncoder {
    /// One wheel PDU carries at most one notch here, so every PDU is a whole WHEEL_DELTA
    /// step (or the remainder), matching what Windows produces for a physical wheel.
    static let wheelStep = 120

    static func encode(_ event: MouseEvent, desktopWidth: Int, desktopHeight: Int) -> [PointerPDU] {
        let x = clamp(event.x, upper: desktopWidth)
        let y = clamp(event.y, upper: desktopHeight)

        switch event.kind {
        case .move:
            return [PointerPDU(extended: false, flags: UInt16(PTR_FLAGS_MOVE_VALUE), x: x, y: y)]

        case let .button(button, down):
            switch button {
            case .left, .right, .middle:
                var flags = buttonFlag(button)
                if down { flags |= PTR_FLAGS_DOWN_VALUE }
                return [PointerPDU(extended: false, flags: flags, x: x, y: y)]
            case .x1, .x2:
                var flags: UInt16 = button == .x1 ? PTR_XFLAGS_BUTTON1_VALUE : PTR_XFLAGS_BUTTON2_VALUE
                if down { flags |= PTR_XFLAGS_DOWN_VALUE }
                return [PointerPDU(extended: true, flags: flags, x: x, y: y)]
            }

        case let .wheel(delta):
            return wheelFlags(delta: delta, horizontal: false).map {
                PointerPDU(extended: false, flags: $0, x: x, y: y)
            }

        case let .horizontalWheel(delta):
            return wheelFlags(delta: delta, horizontal: true).map {
                PointerPDU(extended: false, flags: $0, x: x, y: y)
            }
        }
    }

    /// Splits a wheel delta into PDUs of at most `wheelStep` units each. The rotation is a
    /// 9-bit two's complement value in the low bits, with PTR_FLAGS_WHEEL_NEGATIVE (0x100) as
    /// its sign bit.
    static func wheelFlags(delta: Int, horizontal: Bool) -> [UInt16] {
        guard delta != 0 else { return [] }
        let base: UInt16 = horizontal ? PTR_FLAGS_HWHEEL_VALUE : PTR_FLAGS_WHEEL_VALUE
        var remaining = delta
        var result: [UInt16] = []
        while remaining != 0 {
            let step = remaining > 0 ? min(remaining, wheelStep) : max(remaining, -wheelStep)
            remaining -= step
            result.append(base | rotationBits(step))
        }
        return result
    }

    /// 9-bit two's complement encoding of `value` (-256...255).
    static func rotationBits(_ value: Int) -> UInt16 {
        precondition(value >= -256 && value <= 255, "wheel rotation out of range")
        return UInt16(truncatingIfNeeded: value) & UInt16(WheelRotationMask)
    }

    private static func buttonFlag(_ button: MouseEvent.Button) -> UInt16 {
        switch button {
        case .left: return PTR_FLAGS_BUTTON1_VALUE
        case .right: return PTR_FLAGS_BUTTON2_VALUE
        case .middle: return PTR_FLAGS_BUTTON3_VALUE
        case .x1, .x2: return 0
        }
    }

    private static func clamp(_ value: Int, upper: Int) -> UInt16 {
        let maxValue = max(0, min(upper - 1, Int(UInt16.max)))
        return UInt16(min(max(0, value), maxValue))
    }
}

/// Turns macOS scroll deltas into Windows wheel units, keeping the fractional remainder so
/// slow trackpad scrolls still add up to whole steps.
public struct WheelAccumulator: Equatable {
    /// Windows units per macOS point of a precise (trackpad / Magic Mouse) scroll.
    public static let unitsPerPoint = 4.0
    /// Windows units per line of a classic wheel scroll.
    public static let unitsPerLine = 120.0

    private var vertical = 0.0
    private var horizontal = 0.0

    public init() {}

    /// Adds one scroll event and returns the whole units to send, in Windows sign convention
    /// (positive = up / right).
    /// - Parameters:
    ///   - deltaX, deltaY: `NSEvent.scrollingDeltaX/Y`. AppKit reports content movement:
    ///     positive Y moves content down, which is a scroll up.
    ///   - precise: `NSEvent.hasPreciseScrollingDeltas`.
    public mutating func add(deltaX: Double, deltaY: Double, precise: Bool) -> (vertical: Int, horizontal: Int) {
        let factor = precise ? Self.unitsPerPoint : Self.unitsPerLine
        vertical += deltaY * factor
        // AppKit's positive X moves content right, which is a scroll left on Windows.
        horizontal += -deltaX * factor
        let v = vertical.rounded(.towardZero)
        let h = horizontal.rounded(.towardZero)
        vertical -= v
        horizontal -= h
        return (Int(v), Int(h))
    }

    /// Drops any partial step (e.g. when a scroll gesture ends or changes direction).
    public mutating func reset() {
        vertical = 0
        horizontal = 0
    }
}

// FreeRDP's pointer flag macros, typed for UInt16 arithmetic.
let PTR_FLAGS_MOVE_VALUE = UInt16(PTR_FLAGS_MOVE)
let PTR_FLAGS_DOWN_VALUE = UInt16(PTR_FLAGS_DOWN)
let PTR_FLAGS_BUTTON1_VALUE = UInt16(PTR_FLAGS_BUTTON1)
let PTR_FLAGS_BUTTON2_VALUE = UInt16(PTR_FLAGS_BUTTON2)
let PTR_FLAGS_BUTTON3_VALUE = UInt16(PTR_FLAGS_BUTTON3)
let PTR_FLAGS_WHEEL_VALUE = UInt16(PTR_FLAGS_WHEEL)
let PTR_FLAGS_HWHEEL_VALUE = UInt16(PTR_FLAGS_HWHEEL)
let PTR_FLAGS_WHEEL_NEGATIVE_VALUE = UInt16(PTR_FLAGS_WHEEL_NEGATIVE)
let PTR_XFLAGS_DOWN_VALUE = UInt16(PTR_XFLAGS_DOWN)
let PTR_XFLAGS_BUTTON1_VALUE = UInt16(PTR_XFLAGS_BUTTON1)
let PTR_XFLAGS_BUTTON2_VALUE = UInt16(PTR_XFLAGS_BUTTON2)

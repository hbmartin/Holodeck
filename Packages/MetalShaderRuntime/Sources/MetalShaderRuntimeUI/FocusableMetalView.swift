#if os(tvOS)
import MetalKit
import UIKit

/// An `MTKView` that can take focus, so a fullscreen shader can receive remote input.
open class FocusableMetalView: MTKView {
    /// Set to false while overlays should own focus.
    public var acceptsFocus = true
    open override var canBecomeFocused: Bool { acceptsFocus }
}
#endif

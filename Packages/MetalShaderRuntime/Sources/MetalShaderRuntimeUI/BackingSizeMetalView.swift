#if os(macOS)
import AppKit
import MetalKit

/// An `MTKView` that reports its size in backing pixels whenever its frame, window or
/// screen scale changes. Pass the size to ``MetalShaderRuntime/ShaderRenderer/resize(nativeSize:)``
/// for adaptive-resolution rendering.
open class BackingSizeMetalView: MTKView {
    /// Called with the backing-pixel size of the view's bounds.
    public var onBackingSizeChange: ((CGSize) -> Void)?

    open override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateBackingSize()
    }

    open override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingSize()
    }

    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBackingSize()
    }

    /// Reports the current backing-pixel size.
    public func updateBackingSize() { onBackingSizeChange?(convertToBacking(bounds).size) }
}
#endif

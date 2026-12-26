import Combine
import CoreGraphics
import UIKit

/// Carries decoded frames straight from a connection's `onFrame` callback to
/// the framebuffer view and the layout editor preview, without making the
/// picture part of SwiftUI state.
///
/// Before this, `ContentView` held the latest frame in `@State frameImage`.
/// At 60 fps that invalidated the entire body sixty times a second: every
/// closure on `FramebufferRepresentable` was rebuilt, `updateUIView` re-assigned
/// every view property, and the same `CGImage` was pushed to `CALayer.contents`
/// again even when no new frame had arrived. The frame now goes directly to
/// the layer on the main thread (which is where `onFrame` already lands), and
/// SwiftUI only re-renders for real state changes: connection state, settings,
/// panels and telemetry.
final class FrameRelay: ObservableObject {
    /// Latest decoded picture, or nil after a disconnect. Read by the editor
    /// preview and replayed to a freshly attached view.
    private(set) var image: CGImage?

    /// The view currently showing the stream. Weak: the representable owns the
    /// view and SwiftUI may recreate it (rotation, sheet dismissal, reconnect).
    private weak var view: FramebufferView?

    /// Called on the main thread by the connection for every decoded frame.
    func update(_ image: CGImage) {
        self.image = image
        view?.framebufferImage = image
        RemoteFrameHub.shared.update(image: image)
    }

    /// Drop the picture when a session ends, so the next connect screen never
    /// shows a stale desktop.
    func clear() {
        image = nil
        view?.framebufferImage = nil
        RemoteFrameHub.shared.clear()
    }

    /// Point the relay at the live view. Called from `makeUIView` (first
    /// appearance) and `updateUIView` (re-attach after a recreate), and
    /// immediately replays the current image so the view never starts blank
    /// while frames are arriving.
    func attach(_ view: FramebufferView) {
        self.view = view
        view.framebufferImage = image
    }
}

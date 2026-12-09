/// An image sampled from a live source at a whole second on its timeline.
package struct LiveVideoFrame: Sendable {
    package let second: Int
    package let image: MediaImage
}

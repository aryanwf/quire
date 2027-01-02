import UIKit
import UIKit.UIGestureRecognizerSubclass

struct StrokeSample {
    /// In the view that the recogniser belongs to.
    var place: CGPoint
    /// As in `UITouch.timestamp`.
    var time: TimeInterval
    /// 0 to 1, or -1 if it isn't known. Only a pencil tells.
    var force: Double
}

/// Follows one finger or pencil from the first touch on, with every position the screen has measured, also those between
/// two frames. Works on any view.
///
/// It recognises at once. If a second finger lands right after the first, both are meant for something else, and the stroke is
/// dropped.
final class StrokeCapture: UIGestureRecognizer {
    enum Phase {
        case began, moved, ended
        /// The system or the app ended it, for example for a call. What was drawn so far was meant.
        case interrupted
        /// A second finger came. Forget the stroke.
        case dropped
    }

    /// Called at once, not at the end of the event as targets are.
    var onPhase: ((Phase) -> Void)?
    /// Set to false to follow one finger whatever the others do.
    var isDroppedBySecondFinger = true
    /// Of this stroke, or the last one.
    private(set) var samples: [StrokeSample] = []
    /// Where the system expects the finger in the next frame. Only for showing.
    private(set) var predicted: [StrokeSample] = []
    /// The farthest the finger has been from where it began, in points of the screen.
    private(set) var reach: CGFloat = 0
    private var finger: UITouch?

    var isFollowing: Bool { finger != nil }
    /// Too far or too long for a second finger to change what this is.
    var isSettled: Bool { reach > 12 && duration > 0.3 }
    var duration: TimeInterval { (samples.last?.time ?? 0) - (samples.first?.time ?? 0) }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if finger != nil {
            if !secondFinger() { for touch in touches { ignore(touch, for: event) } }
            return
        }
        guard state == .possible, touches.count == 1, let first = touches.first else {
            state = .failed
            return
        }
        finger = first
        samples = []
        predicted = []
        reach = 0
        add(first, event)
        state = .began
        onPhase?(.began)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let finger, touches.contains(finger) else { return }
        add(finger, event)
        state = .changed
        onPhase?(.moved)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let finger, touches.contains(finger) else { return }
        add(finger, event)
        finish(.ended, state: .ended)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let finger, touches.contains(finger) else { return }
        finish(.interrupted, state: .cancelled)
    }

    /// Also called when the recogniser is switched off.
    override func reset() {
        super.reset()
        guard finger != nil else { return }
        finger = nil
        predicted = []
        onPhase?(.interrupted)
    }

    /// Ends the stroke here, as if the finger had left.
    func stop() {
        if finger != nil { finish(.interrupted, state: .cancelled) }
    }

    /// Another finger landed, perhaps where this recogniser doesn't look. Returns whether the stroke was dropped for it.
    @discardableResult
    func secondFinger() -> Bool {
        guard let finger, isDroppedBySecondFinger, finger.type != .pencil, !isSettled else { return false }
        finish(.dropped, state: .cancelled)
        return true
    }

    private func finish(_ phase: Phase, state end: UIGestureRecognizer.State) {
        finger = nil
        predicted = []
        state = end
        onPhase?(phase)
    }

    private func add(_ touch: UITouch, _ event: UIEvent) {
        for part in event.coalescedTouches(for: touch) ?? [touch] {
            let sample = sample(part)
            if let last = samples.last, last.place == sample.place {
                samples[samples.count - 1].time = sample.time
                samples[samples.count - 1].force = max(last.force, sample.force)
            } else {
                samples.append(sample)
            }
            if let first = samples.first { reach = max(reach, hypot(sample.place.x - first.place.x, sample.place.y - first.place.y)) }
        }
        predicted = (event.predictedTouches(for: touch) ?? []).map(sample)
    }

    private func sample(_ touch: UITouch) -> StrokeSample {
        let knowsForce = touch.type == .pencil && touch.maximumPossibleForce > 0
        return StrokeSample(
            place: touch.preciseLocation(in: view), time: touch.timestamp, force: knowsForce ? Double(touch.force / touch.maximumPossibleForce) : -1
        )
    }
}

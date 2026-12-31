import SwiftUI
import UIKit

/// Short, soft and without bounce. Under Reduce Motion everything becomes a brief fade.
enum Motion {
    static let settle = Animation.easeOut(duration: 0.25)
    static let reducedFade = Animation.easeInOut(duration: 0.15)

    static func resolve(_ animation: Animation, reduceMotion: Bool = UIAccessibility.isReduceMotionEnabled) -> Animation {
        reduceMotion ? reducedFade : animation
    }
}

@discardableResult
func withAppAnimation<Result>(_ animation: Animation = Motion.settle, _ body: () throws -> Result) rethrows -> Result {
    try withAnimation(Motion.resolve(animation), body)
}

private struct AppAnimation<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let animation: Animation
    let value: V

    func body(content: Content) -> some View {
        content.animation(Motion.resolve(animation, reduceMotion: reduceMotion), value: value)
    }
}

private struct AppTransition: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let transition: AnyTransition

    func body(content: Content) -> some View {
        content.transition(reduceMotion ? .opacity : transition)
    }
}

extension View {
    func appAnimation<V: Equatable>(_ animation: Animation = Motion.settle, value: V) -> some View {
        modifier(AppAnimation(animation: animation, value: value))
    }

    func appTransition(_ transition: AnyTransition) -> some View {
        modifier(AppTransition(transition: transition))
    }
}

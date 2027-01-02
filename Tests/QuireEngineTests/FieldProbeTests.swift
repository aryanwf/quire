#if canImport(UIKit) && !canImport(QuireCore)
import UIKit
import XCTest
@testable import Quire

private class Old: UITextField {
    var area = CGRect.zero { didSet { setNeedsLayout() } }
    override func textRect(forBounds bounds: CGRect) -> CGRect { area }
    override func editingRect(forBounds bounds: CGRect) -> CGRect { area }
}
private final class OldCaret: Old {
    override func caretRect(for position: UITextPosition) -> CGRect { super.caretRect(for: position) }
}
private final class OldKeys: Old {
    @objc private func goOn() {}
    @objc private func goBack() {}
    @objc private func end() {}
}

@MainActor
final class FieldProbeTests: XCTestCase {
    func testProbe() async throws {
        let font = UIFont(name: "Helvetica", size: 18)!, b = CGRect(x: 0, y: 0, width: 270, height: 30)
        let tall = CGRect(x: 3, y: -7, width: 264, height: 44), fit = CGRect(x: 3, y: 4, width: 264, height: 22)
        func old(_ type: Old.Type, _ area: CGRect) -> UITextField { let f = type.init(frame: b); f.area = area; return f }
        for typing in [false, true] {
            try await probe("plain", UITextField(frame: b), font, typing)
            try await probe("plain tall frame", UITextField(frame: tall), font, typing)
            try await probe("plain low frame", UITextField(frame: fit), font, typing)
            try await probe("rects tall", old(Old.self, tall), font, typing)
            try await probe("rects fit", old(Old.self, fit), font, typing)
            try await probe("rects are bounds", old(Old.self, b), font, typing)
            try await probe("caret", old(OldCaret.self, tall), font, typing)
            try await probe("commands", old(OldKeys.self, tall), font, typing)
            let line = FieldLine(); line.frame = tall
            try await probe("FieldLine", line, font, typing)
        }
    }

    private func probe(_ name: String, _ field: UITextField, _ font: UIFont, _ typing: Bool) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene); window.rootViewController = UIViewController(); window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let host = window.rootViewController!.view!; host.backgroundColor = .white
        let box = UIView(frame: CGRect(x: 10, y: 120, width: 270, height: 30)); host.addSubview(box); box.addSubview(field)
        field.font = font; field.textColor = .black; field.tintColor = .clear
        if typing { _ = field.becomeFirstResponder(); field.insertText("Hamburg") } else { field.text = "Hamburg" }
        try await Task.sleep(for: .milliseconds(500))
        let format = UIGraphicsImageRendererFormat(); format.scale = 2
        let image = UIGraphicsImageRenderer(bounds: host.bounds, format: format).image { _ in host.drawHierarchy(in: host.bounds, afterScreenUpdates: true) }.cgImage!
        var gray = [UInt8](repeating: 255, count: image.width * image.height), found = CGRect.null
        gray.withUnsafeMutableBytes { let c = CGContext(data: $0.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!; c.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height)) }
        for y in 160..<400 { for x in 0..<600 where gray[y * image.width + x] < 120 { found = found.union(CGRect(x: x, y: y, width: 1, height: 1)) } }
        print("MEASURED PROBE \(typing ? "typing" : "resting") \(name): \(found.isNull ? "NOTHING" : "\(found)")")
        print("TREE \(name)\n\((field as NSObject).value(forKey: "recursiveDescription") as? String ?? "?")\nENDTREE")
    }
}
#endif

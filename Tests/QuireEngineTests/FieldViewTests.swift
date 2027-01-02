#if canImport(UIKit) && !canImport(QuireCore)
import UIKit
import XCTest
@testable import Quire

/// What is typed in a field has to be seen, and in the place where the engine writes it: otherwise it jumps when the page takes over.
@MainActor
final class FieldViewTests: EngineTestCase {
    /// Of the screen for one of the page, and pixels for one of the screen.
    private let scale: CGFloat = 1.5, pixels: CGFloat = 2

    func testOneLine() async throws { try await compare("person.first", "Hamburg") }
    func testCells() async throws { try await compare("f1_3[0]", "HK204") }
    func testSeveralLines() async throws { try await compare("notes", "Hamburg\nHelsinki") }

    private func compare(_ name: String, _ text: String) async throws {
        let document = try await open("form.pdf")
        let form = try await document.form()
        let field = try XCTUnwrap(form.fields.first { $0.name == name })
        let typed = try await ink(typing: text, in: field)
        XCTAssertFalse(typed.isNull, "Nothing of the text is seen")

        let plan = try await document.plan([FieldChange(field: field, value: .text(text))], match: nil)
        _ = try await document.apply(plan, accepting: [])
        let page = try await document.renderPage(0, pixelWidth: Int(field.pageSize.width * scale * pixels))
        let factor = scale * pixels, area = CGRect(x: field.area.minX * factor, y: field.area.minY * factor, width: field.area.width * factor, height: field.area.height * factor)
        let written = ink(in: try XCTUnwrap(page.cropping(to: area.integral)))
        print("MEASURED \(name): typed \(typed), written \(written), in \(factor) pixels for a point")
        guard !typed.isNull else { return }
        // Half a point of the page. Both smooth their letters in their own way.
        XCTAssertEqual(typed.minX, written.minX, accuracy: 0.5 * factor, "left")
        XCTAssertEqual(typed.maxX, written.maxX, accuracy: 0.8 * factor, "right")
        XCTAssertEqual(typed.minY, written.minY, accuracy: 0.5 * factor, "top")
        XCTAssertEqual(typed.maxY, written.maxY, accuracy: 0.5 * factor, "bottom")
    }

    /// Typed on the real keyboard's way, in a real window.
    private func ink(typing text: String, in field: FormField) async throws -> CGRect {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.backgroundColor = .white
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let host = try XCTUnwrap(window.rootViewController?.view)
        host.backgroundColor = .white
        let view = FieldInputView(field: field, text: "", isText: true, fonts: FieldFonts())
        host.addSubview(view)
        let size = CGSize(width: field.area.width * scale, height: field.area.height * scale), corner = CGPoint(x: 10, y: 120)
        view.place(center: CGPoint(x: corner.x + size.width / 2, y: corner.y + size.height / 2), scale: scale, isResting: true)
        view.color(ink: .black, paper: .white, frame: .clear)
        view.isActive = true
        let input = try XCTUnwrap(view.input)
        XCTAssertTrue(input.becomeFirstResponder())
        input.insertText(text)
        view.restyle()
        try await Task.sleep(for: .milliseconds(600))

        let format = UIGraphicsImageRendererFormat()
        format.scale = pixels
        let picture = UIGraphicsImageRenderer(bounds: CGRect(origin: corner, size: size), format: format).image { _ in
            host.drawHierarchy(in: host.bounds, afterScreenUpdates: true)
        }
        let found = ink(in: try XCTUnwrap(picture.cgImage))
        if found.isNull { print("The field has “\(view.text)”, and looks like this:\n\(view.perform(Selector(("recursiveDescription")))?.takeUnretainedValue() ?? "")") }
        return found
    }

    /// The box of everything dark, in pixels.
    private func ink(in image: CGImage) -> CGRect {
        let width = image.width, height = image.height
        var gray = [UInt8](repeating: 255, count: width * height)
        gray.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var box = CGRect.null
        for y in 0..<height { for x in 0..<width where gray[y * width + x] < 120 { box = box.union(CGRect(x: x, y: y, width: 1, height: 1)) } }
        return box
    }
}
#endif

import XCTest
@testable import QuireCore

/// What a tap places, and what is forgotten when.
final class SignatureHandTests: XCTestCase {
    private func shape(_ size: Double = 10) throws -> SignatureShape {
        try SignatureShape(width: size, height: size / 4, steps: [.move(.zero), .line(CGPoint(x: size, y: 0)), .line(CGPoint(x: 0, y: size / 4)), .close])
    }

    private func saved(_ size: Double, _ kind: SavedSignature.Kind = .signature) throws -> SavedSignature {
        try SavedSignature(id: UUID(), date: Date(), kind: kind, shape: shape(size))
    }

    func testTheFirstTapAsksForADrawing() throws {
        var hand = SignatureHand()
        XCTAssertEqual(hand.next(savedCount: 0), .draw)
        hand.add(try shape(), kind: .signature)
        XCTAssertEqual(hand.next(savedCount: 0), .place(try shape()))
        hand.item = .initials
        XCTAssertEqual(hand.next(savedCount: 0), .draw)
        hand.item = .date
        XCTAssertEqual(hand.next(savedCount: 3), .date, "a date needs no one's permission")
    }

    func testSavedOnesAreAskedForOnceUntilTheAppGoesAway() throws {
        var hand = SignatureHand()
        let first = try saved(10), second = try saved(20)
        XCTAssertEqual(hand.next(savedCount: 2), .open)
        hand.opened(VaultContents(signatures: [first, second]))
        XCTAssertEqual(hand.next(savedCount: 2), .place(second.shape), "the newest")
        hand.choose(first.id)
        XCTAssertEqual(hand.next(savedCount: 2), .place(first.shape))
        hand.forgetOpened()
        XCTAssertEqual(hand.held, [])
        XCTAssertEqual(hand.next(savedCount: 2), .open)
        hand.opened(VaultContents(signatures: [first, second]))
        XCTAssertEqual(hand.next(savedCount: 2), .place(first.shape), "the choice itself is remembered")
    }

    func testWhatWasNeverSavedStaysUntilTheEnd() throws {
        var hand = SignatureHand()
        hand.add(try shape(7), kind: .signature)
        hand.forgetOpened()
        XCTAssertEqual(hand.next(savedCount: 1), .place(try shape(7)))
        hand.opened(VaultContents(signatures: [try saved(20)]))
        XCTAssertEqual(hand.held.count, 2)
        XCTAssertEqual(hand.next(savedCount: 1), .place(try shape(7)))
    }

    func testANewSavedOneIsForgottenLikeTheOthers() throws {
        var hand = SignatureHand()
        let id = UUID()
        hand.add(try shape(), kind: .initials, savedAs: id)
        XCTAssertEqual(hand.item, .initials)
        XCTAssertEqual(hand.next(savedCount: 1), .place(try shape()))
        hand.forgetOpened()
        XCTAssertEqual(hand.next(savedCount: 1), .open)
    }

    func testNoneOfThatKindOrNoneThatCanBeRead() throws {
        var hand = SignatureHand()
        hand.opened(VaultContents(signatures: [try saved(10)]))
        hand.item = .initials
        XCTAssertEqual(hand.next(savedCount: 1), .draw)
        let lost = UnreadableSignature(id: UUID(), reason: .keyGone)
        hand.opened(VaultContents(unreadable: [lost]))
        XCTAssertEqual(hand.next(savedCount: 1), .explain)
        hand.remove(lost.id)
        XCTAssertEqual(hand.next(savedCount: 0), .draw)
    }

    func testRemovingTheChosenOne() throws {
        var hand = SignatureHand()
        let first = try saved(10), second = try saved(20)
        hand.opened(VaultContents(signatures: [first, second]))
        hand.choose(first.id)
        hand.remove(first.id)
        XCTAssertEqual(hand.next(savedCount: 1), .place(second.shape))
        hand.choose(UUID())
        XCTAssertEqual(hand.current(.signature)?.id, second.id)
    }
}

final class SignaturePlacingTests: XCTestCase {
    private let letter = CGSize(width: 612, height: 792), shape = CGSize(width: 300, height: 90)

    func testItStandsWhereTheFingerWas() {
        for item in SignatureHand.Item.allCases {
            let place = SignaturePlacing.frame(of: shape, as: item, at: CGPoint(x: 300, y: 500), pageSize: letter, seenWidth: 612)
            XCTAssertEqual(place.center.x, 300, accuracy: 1e-6)
            XCTAssertEqual(place.center.y, 500, accuracy: 1e-6)
            XCTAssertEqual(place.angle, 0)
            XCTAssertEqual(place.size.width / place.size.height, 300.0 / 90, accuracy: 1e-6)
        }
        let place = SignaturePlacing.frame(of: shape, as: .signature, at: CGPoint(x: 300, y: 500), pageSize: letter, seenWidth: 612)
        XCTAssertEqual(place.size.width, 160, accuracy: 1e-6)
        XCTAssertEqual(SignaturePlacing.frame(of: shape, as: .date, at: .zero, pageSize: letter, seenWidth: 612).size.height, 9.5, accuracy: 1e-6)
    }

    func testAllOfItIsOnThePage() {
        for page in [letter, CGSize(width: 792, height: 612), CGSize(width: 226, height: 620), CGSize(width: 2384, height: 1684), CGSize(width: 60, height: 20)] {
            for shape in [shape, CGSize(width: 10, height: 400), CGSize(width: 5000, height: 20), CGSize(width: 0, height: 0)] {
                for item in SignatureHand.Item.allCases {
                    for (x, y) in [(0.0, 0.0), (1, 1), (0, 1), (0.5, 0.99), (-0.2, 1.3)] {
                        let point = CGPoint(x: page.width * x, y: page.height * y)
                        let box = SignaturePlacing.frame(of: shape, as: item, at: point, pageSize: page, seenWidth: page.width).bounds
                        XCTAssertTrue(CGRect(origin: .zero, size: page).insetBy(dx: -1e-6, dy: -1e-6).contains(box), "\(page) \(shape) \(item) \(box)")
                    }
                }
            }
        }
    }

    func testCloseUpItGetsSmaller() {
        func width(_ page: CGSize, _ seen: Double) -> Double {
            SignaturePlacing.frame(of: shape, as: .signature, at: CGPoint(x: 100, y: 100), pageSize: page, seenWidth: seen).size.width
        }
        XCTAssertEqual(width(letter, 306), 306 * 0.45, accuracy: 1e-6)
        XCTAssertEqual(width(letter, 100), 45, accuracy: 1e-6)
        XCTAssertGreaterThan(width(CGSize(width: 2384, height: 1684), 2384), 400, "a poster")
    }

    func testTheMarkHasTheShapeAsItIs() throws {
        let shape = try SignatureShape(width: 30, height: 10, steps: [.move(.zero), .curve(CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4), CGPoint(x: 30, y: 10)), .line(CGPoint(x: 0, y: 10)), .close])
        let place = Placement(CGRect(x: 10, y: 20, width: 60, height: 20)), date = Date(timeIntervalSince1970: 1_800_000_000)
        let mark = SignaturePlacing.mark(shape, text: "Signature", color: 0x16150F, at: place, date: date)
        XCTAssertEqual(mark.kind, .stamp)
        XCTAssertEqual(mark.placement, place)
        XCTAssertEqual(mark.shape?.size, CGSize(width: 30, height: 10))
        XCTAssertEqual(mark.shape?.steps, [.move(.zero), .curve(CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4), CGPoint(x: 30, y: 10)), .line(CGPoint(x: 0, y: 10)), .close])
        XCTAssertEqual(PageMark(new: mark).spoken(), "Stamp: Signature")
    }

    func testATapBesideThePageIsNotOnIt() {
        XCTAssertTrue(SignaturePlacing.isOnPage(CGPoint(x: -5, y: 10), pageSize: letter, slack: 10))
        XCTAssertFalse(SignaturePlacing.isOnPage(CGPoint(x: 100, y: 900), pageSize: letter, slack: 10))
    }
}

final class TurningTests: XCTestCase {
    private let rules = Placement.Rules(pageSize: CGSize(width: 600, height: 800), keepsProportions: true)
    private let place = Placement(CGRect(x: 200, y: 300, width: 160, height: 50))

    private func finger(_ degrees: Double, _ place: Placement, distance: Double = 90) -> CGPoint {
        CGPoint(x: place.center.x + distance * cos(degrees * .pi / 180), y: place.center.y + distance * sin(degrees * .pi / 180))
    }

    func testItTurnsAsFarAsTheFinger() throws {
        for start in [0.0, 30, -100] {
            let begun = Turning.set(place, to: start * .pi / 180, rules: rules)
            for way in [20.0, -35, 50] {
                let turned = try XCTUnwrap(Turning.turned(begun, from: finger(90, begun), to: finger(90 + way, begun, distance: 140), rules: rules))
                XCTAssertFalse(turned.isStraight)
                XCTAssertEqual(turned.placement.angle * 180 / .pi, start + way, accuracy: 1e-6)
                XCTAssertLessThan(MarkGeometry.distance(turned.placement.center, place.center), 1e-6)
                XCTAssertEqual(turned.placement.size, place.size)
            }
        }
    }

    func testItSnapsToLevelAndUpright() throws {
        for (way, straight) in [(3.0, 0.0), (-3.9, 0), (87, 90), (-92, -90), (178, 180)] {
            let turned = try XCTUnwrap(Turning.turned(place, from: finger(90, place), to: finger(90 + way, place), rules: rules))
            XCTAssertTrue(turned.isStraight, "\(way)")
            XCTAssertEqual(cos(turned.placement.angle), cos(straight * .pi / 180), accuracy: 1e-12)
            XCTAssertEqual(sin(turned.placement.angle), sin(straight * .pi / 180), accuracy: 1e-12)
        }
        let back = Turning.set(place, to: 0.05, rules: rules)
        let level = try XCTUnwrap(Turning.turned(back, from: finger(90, back), to: finger(88, back), rules: rules))
        XCTAssertEqual(level.placement.angle, 0, "exactly")
        XCTAssertFalse(try XCTUnwrap(Turning.turned(place, from: finger(90, place), to: finger(95, place), rules: rules)).isStraight)
        XCTAssertNil(Turning.turned(place, from: finger(90, place), to: place.center, rules: rules))
    }

    func testStepsForVoiceOver() {
        var now = place
        for expected in [5, 10, 15] {
            now = Turning.step(now, by: 5, rules: rules)
            XCTAssertEqual(Turning.degrees(now.angle), expected)
        }
        XCTAssertEqual(Turning.degrees(Turning.step(Turning.set(place, to: 0.15, rules: rules), by: 5, rules: rules).angle), 10, "8.6 degrees go to the next step")
        XCTAssertEqual(Turning.degrees(Turning.step(Turning.set(place, to: 0.15, rules: rules), by: -5, rules: rules).angle), 5)
        for _ in 0..<72 { now = Turning.step(now, by: -5, rules: rules) }
        XCTAssertEqual(Turning.degrees(now.angle), 15, "once around")
        XCTAssertEqual(Turning.spoken(0), "Straight")
        XCTAssertEqual(Turning.spoken(-.pi), "Upside down")
        XCTAssertEqual(Turning.spoken(.pi / 36), "5 degrees to the right")
        XCTAssertEqual(Turning.spoken(-.pi / 180), "1 degree to the left")
    }

    func testEnoughOfItStaysOnThePage() {
        let page = CGRect(x: 0, y: 0, width: 600, height: 800)
        for middle in [CGPoint(x: -50, y: 400), CGPoint(x: 590, y: 790), CGPoint(x: 300, y: 820)] {
            let start = Placement(CGRect(x: middle.x - 80, y: middle.y - 25, width: 160, height: 50)).kept(on: rules)
            for degrees in stride(from: -180.0, to: 180, by: 15) {
                let seen = Turning.set(start, to: degrees * .pi / 180, rules: rules).bounds.intersection(page)
                XCTAssertGreaterThan(min(seen.width, seen.height), 20, "\(middle) \(degrees)")
            }
        }
    }

    /// Whatever the size and the angle, a touch on the handle is for the handle alone.
    func testTheHandleTakesNoTouchFromTheFrame() throws {
        let screen = CGRect(x: 0, y: 0, width: 393, height: 700)
        for (width, height) in [(160.0, 50.0), (40, 12), (12, 12), (20, 90), (350, 300)] {
            for degrees in stride(from: 0.0, to: 360, by: 30) {
                let corners = Turning.set(Placement(CGRect(x: 190 - width / 2, y: 350 - height / 2, width: width, height: height)), to: degrees * .pi / 180,
                                          rules: Placement.Rules(pageSize: CGSize(width: 393, height: 700))).corners
                for side in Turning.Side.allCases {
                    let handle = try XCTUnwrap(Turning.handle(beside: PlacementGrip.frame(around: corners), in: screen, side: side))
                    XCTAssertEqual(handle.side, side)
                    for way in 0..<24 {
                        let touch = CGPoint(x: handle.place.x + Turning.reach * cos(Double(way) / 24 * 2 * .pi), y: handle.place.y + Turning.reach * sin(Double(way) / 24 * 2 * .pi))
                        XCTAssertNil(PlacementGrip.at(touch, corners: corners, canMove: true, canResize: true), "\(width) x \(height), \(degrees), \(side)")
                    }
                }
            }
        }
    }

    func testTheHandleIsWhereAFingerCanReachIt() throws {
        let free = CGRect(x: 0, y: 100, width: 393, height: 500)
        func side(_ rect: CGRect) -> Turning.Side? { Turning.handle(beside: rect.corners, in: free)?.side }
        XCTAssertEqual(side(CGRect(x: 100, y: 300, width: 100, height: 40)), .bottom)
        XCTAssertEqual(side(CGRect(x: 100, y: 550, width: 100, height: 40)), .top)
        XCTAssertEqual(side(CGRect(x: 100, y: 110, width: 100, height: 480)), .right)
        XCTAssertEqual(side(CGRect(x: 250, y: 110, width: 130, height: 480)), .left)
        XCTAssertNotNil(side(CGRect(x: -100, y: 0, width: 900, height: 900)), "there is always one")
        XCTAssertNil(Turning.handle(beside: [.zero, .zero], in: free))
        XCTAssertNil(Turning.handle(beside: [.zero, .zero, .zero, .zero], in: free))
    }
}

final class SigningWordsTests: TemporaryFolderTestCase {
    private let date = Date(timeIntervalSince1970: 1_798_848_000) // 2 January 2027
    private func texts(_ locale: String) -> [String] { SigningDate.candidates(for: date, locale: Locale(identifier: locale), timeZone: TimeZone(identifier: "UTC")!) }

    func testTheDateIsThatOfThePhone() {
        XCTAssertEqual(texts("en_US"), ["1/2/27", "2027-01-02"])
        XCTAssertEqual(texts("de_DE").first, "02.01.27")
        XCTAssertEqual(texts("en_GB").first, "02/01/2027")
        XCTAssertEqual(SigningDate.candidates(for: date, locale: Locale(identifier: "en_US"), timeZone: TimeZone(secondsFromGMT: -3600)!).first, "1/1/27")
    }

    func testOtherDigitsHaveASubstitute() {
        for locale in ["ar_EG", "fa_IR", "he_IL", "hi_IN@numbers=deva", "mr_IN", "ja_JP@calendar=japanese"] {
            let texts = texts(locale)
            XCTAssertTrue(texts.dropFirst().contains { text in text.unicodeScalars.allSatisfy { $0.isASCII } } || texts[0].allSatisfy(\.isASCII), "\(locale) \(texts)")
            XCTAssertFalse(texts.joined().unicodeScalars.contains { $0.properties.generalCategory == .format }, locale)
            XCTAssertEqual(Set(texts).count, texts.count)
        }
    }

    func testNamesAreTidied() {
        XCTAssertEqual(TypedName.cleaned("  Maren \n  Lindqvist "), "Maren Lindqvist")
        XCTAssertEqual(TypedName.cleaned(" \t "), "")
        XCTAssertEqual(TypedName.cleaned(String(repeating: "a", count: 500)).count, TypedName.longest)
    }

    func testTheNoticeComesOncePerDocument() throws {
        try write("%PDF", to: "first.pdf")
        try write("%PDF", to: "second.pdf")
        let store = WorkingCopyStore(root: folder.appendingPathComponent("library"))
        let first = try store.importDocument(at: folder.appendingPathComponent("first.pdf")), second = try store.importDocument(at: folder.appendingPathComponent("second.pdf"))
        XCTAssertEqual(SigningNotice(copy: first).take(), SigningNotice.sentence)
        XCTAssertNil(SigningNotice(copy: first).take())
        XCTAssertEqual(SigningNotice(copy: second).take(), SigningNotice.sentence)
    }
}

final class PadSpaceTests: XCTestCase {
    func testPointsGoInAndOut() {
        let ink = CGRect(x: -150, y: -80, width: 300, height: 100)
        for space in [PadSpace(size: CGSize(width: 340, height: 220)), PadSpace(size: CGSize(width: 200, height: 120), ink: ink)] {
            let point = CGPoint(x: 37, y: 91), back = space.place(of: space.ink(at: point))
            XCTAssertLessThan(MarkGeometry.distance(point, back), 1e-9)
            XCTAssertEqual(space.ink(at: space.origin), .zero)
        }
    }

    func testADrawingStaysInSightWhenThePaperChanges() {
        let wide = CGSize(width: 700, height: 200), ink = CGRect(x: -330, y: -120, width: 660, height: 170)
        XCTAssertEqual(PadSpace(size: wide, ink: CGRect(x: -100, y: -50, width: 200, height: 60)).scale, 1)
        for size in [wide, CGSize(width: 320, height: 230), CGSize(width: 320, height: 90)] {
            let space = PadSpace(size: size, ink: ink), paper = CGRect(origin: .zero, size: size)
            for corner in ink.corners { XCTAssertTrue(paper.insetBy(dx: 13.9, dy: 13.9).contains(space.place(of: corner)), "\(size)") }
        }
        XCTAssertEqual(PadSpace(size: .zero, ink: ink).scale, 1, "before the first layout")
    }

    func testAFinishedShapeFitsOnThePaper() {
        for size in [CGSize(width: 340, height: 220), CGSize(width: 700, height: 130)] {
            for shape in [CGSize(width: 300, height: 90), CGSize(width: 10, height: 900), CGSize(width: 9000, height: 20)] {
                let box = PadSpace(size: size).box(for: shape)
                XCTAssertTrue(CGRect(origin: .zero, size: size).contains(box), "\(size) \(shape) \(box)")
                XCTAssertEqual(box.width / box.height, shape.width / shape.height, accuracy: 1e-3 * shape.width / shape.height)
            }
        }
    }
}

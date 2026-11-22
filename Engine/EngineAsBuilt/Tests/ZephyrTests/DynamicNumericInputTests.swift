import XCTest
import CSDL3
@testable import ZephyrCore

/// DynamicNumericInput Enter/Escape contract: Enter with all buffers
/// empty must be `.ignored` so the owning command runs its own Enter
/// handling (Line/Polyline finalize); partial input must never be
/// discarded by Enter.
final class DynamicNumericInputTests: XCTestCase {

    func testEmptyEnterIsIgnored() {
        var input = DynamicNumericInput()
        guard case .ignored = input.handleKey(SDL_SCANCODE_RETURN) else {
            XCTFail("empty Enter must be .ignored, got \(input.handleKey(SDL_SCANCODE_RETURN))")
            return
        }
        guard case .ignored = input.handleKey(SDL_SCANCODE_KP_ENTER) else {
            XCTFail("empty numpad Enter must be .ignored")
            return
        }
    }

    func testEmptyEnterInAngleFieldIsIgnored() {
        var input = DynamicNumericInput()
        _ = input.handleKey(SDL_SCANCODE_TAB)
        XCTAssertEqual(input.activeField, .angle)
        guard case .ignored = input.handleKey(SDL_SCANCODE_RETURN) else {
            XCTFail("empty Enter in angle field must be .ignored")
            return
        }
    }

    func testEnterWithValueCommits() {
        var input = DynamicNumericInput()
        _ = input.handleKey(SDL_SCANCODE_1)
        _ = input.handleKey(SDL_SCANCODE_2)
        guard case .commitValue(let dist) = input.handleKey(SDL_SCANCODE_RETURN) else {
            XCTFail("Enter with 12 typed must commit")
            return
        }
        XCTAssertEqual(dist, 12)
    }

    func testEnterWithPartialInputPreservesIt() {
        var input = DynamicNumericInput()
        _ = input.handleKey(SDL_SCANCODE_MINUS)
        guard case .consumed = input.handleKey(SDL_SCANCODE_RETURN) else {
            XCTFail("Enter on invalid partial input must be .consumed")
            return
        }
        XCTAssertEqual(input.distanceBuffer, "-")
    }

    func testEscapeWithEmptyBuffersCancels() {
        var input = DynamicNumericInput()
        guard case .cancel = input.handleKey(SDL_SCANCODE_ESCAPE) else {
            XCTFail("Escape with empty buffers must be .cancel")
            return
        }
    }

    func testEscapeWithInputClearsIt() {
        var input = DynamicNumericInput()
        _ = input.handleKey(SDL_SCANCODE_5)
        guard case .consumed = input.handleKey(SDL_SCANCODE_ESCAPE) else {
            XCTFail("Escape with input must be .consumed")
            return
        }
        XCTAssertFalse(input.hasInput)
    }

    // MARK: - Space as a commit key

    func testEmptySpaceIsIgnored() {
        var input = DynamicNumericInput()
        guard case .ignored = input.handleKey(SDL_SCANCODE_SPACE) else {
            XCTFail("empty Space must be .ignored so the command keeps its own Space handling")
            return
        }
        _ = input.handleKey(SDL_SCANCODE_TAB)
        XCTAssertEqual(input.activeField, .angle)
        guard case .ignored = input.handleKey(SDL_SCANCODE_SPACE) else {
            XCTFail("empty Space in angle field must be .ignored")
            return
        }
    }

    func testSpaceWithValueCommits() {
        var input = DynamicNumericInput()
        _ = input.handleKey(SDL_SCANCODE_1)
        _ = input.handleKey(SDL_SCANCODE_2)
        guard case .commitValue(let dist) = input.handleKey(SDL_SCANCODE_SPACE) else {
            XCTFail("Space with 12 typed must commit")
            return
        }
        XCTAssertEqual(dist, 12)
    }

    func testSpaceWithPartialInputPreservesIt() {
        var input = DynamicNumericInput()
        _ = input.handleKey(SDL_SCANCODE_MINUS)
        guard case .consumed = input.handleKey(SDL_SCANCODE_SPACE) else {
            XCTFail("Space on invalid partial input must be .consumed")
            return
        }
        XCTAssertEqual(input.distanceBuffer, "-")
    }

    func testSpaceInAngleFieldCommitsAngle() {
        var input = DynamicNumericInput()
        _ = input.handleKey(SDL_SCANCODE_TAB)
        XCTAssertEqual(input.activeField, .angle)
        _ = input.handleKey(SDL_SCANCODE_4)
        _ = input.handleKey(SDL_SCANCODE_5)
        guard case .commitAngle(let deg) = input.handleKey(SDL_SCANCODE_SPACE) else {
            XCTFail("Space with 45 in the angle field must commit the angle")
            return
        }
        XCTAssertEqual(deg, 45)
        XCTAssertEqual(input.activeField, .distance)
    }

    // MARK: - Effective point (shared preview/commit resolver)

    func testEffectivePointClampsTypedDistance() {
        var input = DynamicNumericInput()
        _ = input.handleKey(SDL_SCANCODE_1)
        _ = input.handleKey(SDL_SCANCODE_0)
        let pt = input.effectivePoint(last: Vector3(x: 0, y: 0, z: 0), mouseWorldX: 3, mouseWorldY: 4)
        XCTAssertEqual(pt.x, 0.6 * 10, accuracy: 1e-9)
        XCTAssertEqual(pt.y, 0.8 * 10, accuracy: 1e-9)
    }

    func testEffectivePointTypedAngleWinsOverMouseDirection() {
        var input = DynamicNumericInput()
        _ = input.handleKey(SDL_SCANCODE_TAB) // angle field
        _ = input.handleKey(SDL_SCANCODE_4)
        _ = input.handleKey(SDL_SCANCODE_5)
        _ = input.handleKey(SDL_SCANCODE_RETURN) // locks 45deg, back to distance
        _ = input.handleKey(SDL_SCANCODE_1)
        _ = input.handleKey(SDL_SCANCODE_0)
        let pt = input.effectivePoint(last: Vector3(x: 0, y: 0, z: 0), mouseWorldX: 10, mouseWorldY: 0)
        XCTAssertEqual(pt.x, 10 * cos(Double.pi / 4), accuracy: 1e-9)
        XCTAssertEqual(pt.y, 10 * sin(Double.pi / 4), accuracy: 1e-9)
    }

    func testEffectivePointFallsBackToMouseWithoutInput() {
        let input = DynamicNumericInput()
        let pt = input.effectivePoint(last: Vector3(x: 1, y: 1, z: 0), mouseWorldX: 4, mouseWorldY: 5)
        XCTAssertEqual(pt.x, 4, accuracy: 1e-9)
        XCTAssertEqual(pt.y, 5, accuracy: 1e-9)
    }

    func testEffectivePointIgnoresPartialInput() {
        var input = DynamicNumericInput()
        _ = input.handleKey(SDL_SCANCODE_MINUS)
        let pt = input.effectivePoint(last: Vector3(x: 0, y: 0, z: 0), mouseWorldX: 3, mouseWorldY: 4)
        XCTAssertEqual(pt.x, 3, accuracy: 1e-9)
        XCTAssertEqual(pt.y, 4, accuracy: 1e-9)
    }
}

import XCTest
@testable import ZephyrCore

final class ListVirtualizationTests: XCTestCase {
    private func uniform(_ count: Int, height: Float) -> ([Float], Float) {
        let bottoms = (0..<count).map { Float($0 + 1) * height }
        return (bottoms, Float(count) * height)
    }

    func testEmptyListRendersNothing() {
        let r = ListVirtualization.visibleRange(
            itemCount: 0, itemBottom: { _ in 0 }, totalHeight: 0,
            scrollY: 0, viewHeight: 100)
        XCTAssertEqual(r.first, 0)
        XCTAssertEqual(r.last, 0)
        XCTAssertEqual(r.topSpacer, 0)
        XCTAssertEqual(r.bottomSpacer, 0)
    }

    func testUniformRowsAtTop() {
        let (bottoms, total) = uniform(10, height: 20)
        let r = ListVirtualization.visibleRange(
            itemCount: 10, itemBottom: { bottoms[$0] }, totalHeight: total,
            scrollY: 0, viewHeight: 100, overscanPixels: 0)
        // Window covers [0, 100): rows 0..<5 exactly, no spacers needed.
        XCTAssertEqual(r.first, 0)
        XCTAssertEqual(r.last, 5)
        XCTAssertEqual(r.topSpacer, 0)
        XCTAssertEqual(r.bottomSpacer, 100)
    }

    func testUniformRowsScrolled() {
        let (bottoms, total) = uniform(10, height: 20)
        let r = ListVirtualization.visibleRange(
            itemCount: 10, itemBottom: { bottoms[$0] }, totalHeight: total,
            scrollY: 100, viewHeight: 100, overscanPixels: 0)
        // Window covers [100, 200): rows 5..<10, top spacer 100, none below.
        XCTAssertEqual(r.first, 5)
        XCTAssertEqual(r.last, 10)
        XCTAssertEqual(r.topSpacer, 100)
        XCTAssertEqual(r.bottomSpacer, 0)
    }

    func testOverscanKeepsMarginRows() {
        let (bottoms, total) = uniform(30, height: 20)
        let r = ListVirtualization.visibleRange(
            itemCount: 30, itemBottom: { bottoms[$0] }, totalHeight: total,
            scrollY: 200, viewHeight: 100, overscanPixels: 40)
        // Window [200, 300) widens to [160, 340): rows 8..<17.
        XCTAssertEqual(r.first, 8)
        XCTAssertEqual(r.last, 17)
        XCTAssertEqual(r.topSpacer, 160)
        XCTAssertEqual(r.bottomSpacer, 260)
    }

    func testMixedHeights() {
        // Bottoms: 20, 20+14(header), then rows of 20.
        let bottoms: [Float] = [20, 34, 54, 74, 94]
        let r = ListVirtualization.visibleRange(
            itemCount: 5, itemBottom: { bottoms[$0] }, totalHeight: 94,
            scrollY: 30, viewHeight: 40, overscanPixels: 0)
        // Window [30, 70): item 1 (20-34) intersects, items 2,3 fully inside.
        XCTAssertEqual(r.first, 1)
        XCTAssertEqual(r.last, 4)
        XCTAssertEqual(r.topSpacer, 20)
        XCTAssertEqual(r.bottomSpacer, 20)
    }

    func testScrollBeyondEndShowsTail() {
        let (bottoms, total) = uniform(10, height: 20)
        let r = ListVirtualization.visibleRange(
            itemCount: 10, itemBottom: { bottoms[$0] }, totalHeight: total,
            scrollY: 10_000, viewHeight: 100, overscanPixels: 0)
        XCTAssertEqual(r.first, 10)
        XCTAssertEqual(r.last, 10)
        XCTAssertEqual(r.topSpacer, total)
        XCTAssertEqual(r.bottomSpacer, 0)
    }

    func testSpacersSumToHiddenHeight() {
        let (bottoms, total) = uniform(100, height: 26)
        let r = ListVirtualization.visibleRange(
            itemCount: 100, itemBottom: { bottoms[$0] }, totalHeight: total,
            scrollY: 500, viewHeight: 300, overscanPixels: 52)
        let rendered = r.last > r.first ? bottoms[r.last - 1] - (r.first == 0 ? 0 : bottoms[r.first - 1]) : 0
        XCTAssertEqual(r.topSpacer + rendered + r.bottomSpacer, total, accuracy: 0.01)
    }
}

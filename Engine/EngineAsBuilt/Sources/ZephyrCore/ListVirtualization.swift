import Foundation

// =========================================================================
// MARK: - ListVirtualization
//
// Manual visible-range virtualization for ImGui row lists (Layers panel,
// Blocks palette). Renders only the rows intersecting the scroll window
// plus an overscan margin, with ImGuiDummy spacers preserving the
// scrollbar. ImGuiListClipper is avoided on purpose: its C struct ABI
// does not round-trip on arm64e (see the Layers panel note).
//
// All math is pure (index ranges + spacer heights from cumulative bottom
// edges) so panels stay thin and this file carries the unit tests.
// Items may have mixed heights; the caller supplies each item's bottom
// edge and the list total. Heights are measured on a warmup frame (see
// callers) so no hardcoded header/row metrics live here.
// =========================================================================

public enum ListVirtualization: Sendable {
    /// Visible index range plus dummy spacer heights for one frame.
    ///
    /// - Parameters:
    ///   - itemCount: total items.
    ///   - itemBottom: bottom edge of item `i` (increasing).
    ///   - totalHeight: full content height (bottom of the last item).
    ///   - scrollY: current scroll offset (ImGuiGetScrollY).
    ///   - viewHeight: visible window height (ImGuiGetWindowHeight).
    ///   - overscanPixels: extra margin above/below the window that still
    ///     renders, so fast scrolls never show blank rows.
    /// - Returns: `first..<last` indices to render plus the top/bottom
    ///   dummy spacer heights. Empty list yields `0..<0` with zero spacers.
    public static func visibleRange(
        itemCount: Int,
        itemBottom: (Int) -> Float,
        totalHeight: Float,
        scrollY: Float,
        viewHeight: Float,
        overscanPixels: Float = 200
    ) -> (first: Int, last: Int, topSpacer: Float, bottomSpacer: Float) {
        guard itemCount > 0 else { return (0, 0, 0, 0) }
        let lo = scrollY - overscanPixels
        let hi = scrollY + viewHeight + overscanPixels
        // First index whose bottom edge passes the window top.
        var first = itemCount
        var a = 0
        var b = itemCount
        while a < b {
            let m = (a + b) / 2
            if itemBottom(m) > lo {
                b = m
            } else {
                a = m + 1
            }
        }
        first = a
        // First index whose top edge reaches the window bottom (exclusive
        // end). Top of item i is bottom of i - 1 (or 0).
        var last = itemCount
        a = first
        b = itemCount
        while a < b {
            let m = (a + b) / 2
            let top: Float = m == 0 ? 0 : itemBottom(m - 1)
            if top >= hi {
                b = m
            } else {
                a = m + 1
            }
        }
        last = a
        let topSpacer: Float = first == 0 ? 0 : (first == 1 ? itemBottom(0) : itemBottom(first - 1))
        let bottomEdge: Float = last == 0 ? 0 : itemBottom(last - 1)
        let bottomSpacer = max(0, totalHeight - bottomEdge)
        return (first, last, max(0, topSpacer), bottomSpacer)
    }
}

import AppKit
import YabaibyeCore

enum StageTiling {
    private static let preferences = UserDefaults(suiteName: "com.apple.WindowManager")
    static var enabled: Bool { preferences?.bool(forKey: "GloballyEnabled") == true }

    // WindowServer also reports the original window ID for a strip thumbnail.
    // AX retains the unscaled frame. Compare dimensions, allowing pixel rounding.
    static func isThumbnail(rendered: CGRect, actual: CGRect) -> Bool {
        rendered.width < actual.width * 0.8 && rendered.height < actual.height * 0.8
    }

    static func bounds(_ visible: CGRect, windowCount: Int) -> CGRect {
        guard windowCount == 1 else { return visible }
        // The strip overlays visibleFrame. Leave room for stacked previews even
        // while the strip is hidden, so revealing it doesn't trigger a resize.
        let inset = min(200, visible.width / 4)
        return CGRect(x: visible.minX + inset, y: visible.minY,
                      width: visible.width - inset, height: visible.height)
    }
}

/// macOS exposes no stable Stage ID in the visible window list. Keep recent
/// partitions by tiled membership within each Space, separate from its normal tree.
struct StageLayouts {
    private var recent: [UInt64: [TileLayout]] = [:]

    func layout(space: UInt64, ids: [String], fallback: TileLayout?) -> TileLayout {
        let members = Set(ids)
        let history = recent[space] ?? []
        var layout = history.first { Set($0.ids) == members }
            ?? history.first { !members.isDisjoint(with: $0.ids) }
            ?? fallback ?? TileLayout(ids: ids)
        layout.reconcile(ids)
        return layout
    }

    mutating func save(_ layout: TileLayout, space: UInt64) {
        guard !layout.ids.isEmpty, recent[space]?.first != layout else { return }
        let members = Set(layout.ids)
        var history = recent[space] ?? []
        history.removeAll { Set($0.ids) == members }
        recent[space] = [layout] + history.prefix(31)
    }
}

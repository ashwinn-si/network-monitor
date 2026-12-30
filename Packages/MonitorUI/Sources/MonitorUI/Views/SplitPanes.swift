import SwiftUI

/// Two panes with a draggable divider. SwiftUI's VSplitView decides its first heights by itself and
/// was seen giving the lower pane none; here they follow from the size alone, so both always show.
struct SplitPanes<Top: View, Bottom: View>: View {
    @Binding var fraction: Double
    var minTop: CGFloat
    var minBottom: CGFloat
    var showsBottom = true
    @ViewBuilder var top: Top
    @ViewBuilder var bottom: Bottom
    @State private var space = UUID()

    var body: some View {
        GeometryReader { area in
            let total = area.size.height
            let height = showsBottom ? SplitLayout.top(total: total, fraction: fraction, minTop: minTop, minBottom: minBottom) : total
            VStack(spacing: 0) {
                top.frame(height: height)
                if showsBottom {
                    Divider()
                        .overlay {
                            Color.clear.frame(height: 9).contentShape(Rectangle()).pointerStyle(.rowResize)
                                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(space)).onChanged { drag in
                                    guard total > 0 else { return }
                                    fraction = SplitLayout.top(total: total, fraction: drag.location.y / total, minTop: minTop, minBottom: minBottom) / total
                                })
                                .accessibilityElement().accessibilityLabel("Divider").accessibilityValue("\(Int(height / max(total, 1) * 100)) percent")
                                .accessibilityAdjustableAction { fraction = min(0.9, max(0.1, fraction + ($0 == .increment ? 0.05 : -0.05))) }
                        }
                        .zIndex(1)
                    bottom.frame(height: max(0, total - height - 1))
                }
            }
            .coordinateSpace(.named(space))
        }
    }
}

enum SplitLayout {
    /// Height of the upper pane. When there is no room for both minimums, they share in proportion.
    static func top(total: CGFloat, fraction: Double, minTop: CGFloat, minBottom: CGFloat) -> CGFloat {
        guard total > 0 else { return 0 }
        guard total >= minTop + minBottom else { return total * minTop / (minTop + minBottom) }
        return min(max(total * fraction, minTop), total - minBottom)
    }
}

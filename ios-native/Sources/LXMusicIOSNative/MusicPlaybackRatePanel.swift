#if canImport(UIKit)
import SwiftUI

/// 倍速面板（T3）：顶部大字当前值 + 横向档位胶囊 + 连续滑杆，纵向排布即 VoiceOver 焦点序。
/// 调整即时生效：滑杆拖动逐档、胶囊点按均直调 session.setPlaybackRate（T2 已保证任意
/// 播放状态落写引擎并持久化「music.playbackRate」，重启恢复），面板不另行写 UserDefaults。
struct MusicPlaybackRatePanel: View {
    let session: MusicSession
    let player: NativePlaybackEngine
    @State private var rate: Double = 1
    @ScaledMetric(relativeTo: .largeTitle) private var rateFontSize: CGFloat = 56
    @Environment(\.sizeCategory) private var size

    private static let presets: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

    /// 当前值按两位小数吸附：滑杆步进（0.05）的浮点尘埃不影响胶囊选中态与展示。
    private var snappedRate: Double { (rate * 100).rounded() / 100 }

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                Text(verbatim: "x\(Self.rateText(snappedRate))")
                    .font(.system(size: rateFontSize, weight: .bold, design: .rounded))
                    .accessibilityLabel("当前倍速 x\(Self.rateText(snappedRate))")
                presetCapsules
                rateSlider
            }.padding()
        }.navigationTitle("播放倍速")
            .onReceive(player.$rate.removeDuplicates()) { rate = $0 }
    }

    private var presetCapsules: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: size.isAccessibilityCategory ? 140 : 80))], spacing: 10) {
            ForEach(Self.presets, id: \.self) { value in presetCapsule(value) }
        }
    }

    private func presetCapsule(_ value: Double) -> some View {
        let selected = snappedRate == value
        return Button {
            session.setPlaybackRate(value)
        } label: {
            HStack {
                Text("x\(Self.rateText(value))")
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
                .font(selected ? .subheadline.bold() : .subheadline)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 44)
        }.buttonStyle(.bordered).tint(.primary)
            .accessibilityLabel("倍速 x\(Self.rateText(value))")
            .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private var rateSlider: some View {
        Slider(value: Binding(
            get: { rate },
            set: { session.setPlaybackRate($0) }
        ), in: 0.5...3.0, step: 0.05)
            .frame(minHeight: 44)
            .accessibilityLabel("播放倍速")
            .accessibilityValue("x\(Self.rateText(snappedRate))")
    }

    /// 展示文本：两位小数内去尾零（1.00→1、1.50→1.5、1.25→1.25）。
    static func rateText(_ value: Double) -> String {
        let formatted = String(format: "%.2f", value)
        if formatted.hasSuffix(".00") { return String(formatted.dropLast(3)) }
        if formatted.hasSuffix("0") { return String(formatted.dropLast(1)) }
        return formatted
    }
}
#endif

#if canImport(UIKit)
import SwiftUI

/// 站点列表选择器（FR-021 六站）：可见菜单（Picker 选项遍历 MusicStation.allCases）
/// 与 VoiceOver 命名切换动作（逐站显式 action，朗读名走 MusicStation.switchActionTitle
/// 与站点名同源）双通道同步覆盖六站。
struct MusicStationPicker: View {
    let name: String
    @Binding var station: MusicStation

    var body: some View {
        Picker(name, selection: $station) {
            ForEach(MusicStation.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu)
        .frame(minHeight: 44)
        .accessibilityLabel(Text(name))
        .accessibilityValue(Text(station.title))
        // 命名切换动作顺序与可见菜单一致（聚合居首，用户 2026-11-22 指令）；朗读名走
        // switchActionTitle 单点，六站全覆盖（离线断言见 AggregateSearchTests）。
        .accessibilityAction(named: Text(MusicStation.aggregate.switchActionTitle)) { station = .aggregate }
        .accessibilityAction(named: Text(MusicStation.kw.switchActionTitle)) { station = .kw }
        .accessibilityAction(named: Text(MusicStation.kg.switchActionTitle)) { station = .kg }
        .accessibilityAction(named: Text(MusicStation.tx.switchActionTitle)) { station = .tx }
        .accessibilityAction(named: Text(MusicStation.wy.switchActionTitle)) { station = .wy }
        .accessibilityAction(named: Text(MusicStation.mg.switchActionTitle)) { station = .mg }
    }
}
#endif

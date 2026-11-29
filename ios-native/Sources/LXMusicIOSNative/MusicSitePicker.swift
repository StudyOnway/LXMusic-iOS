#if canImport(UIKit)
import SwiftUI

/// 菜单与 VoiceOver 动作使用同一站点集合，首页排除聚合站。
struct MusicStationPicker: View {
    let name: String
    @Binding var station: MusicStation
    var includesAggregate = true

    private var stations: [MusicStation] { MusicStation.choices(includingAggregate: includesAggregate) }

    @ViewBuilder
    var body: some View {
        if #available(iOS 16.0, *) {
            menu.accessibilityActions {
                ForEach(stations, id: \.self) { destination in
                    Button(destination.switchActionTitle) { station = destination }
                }
            }
        } else {
            // iOS 15 没有动态动作构建器，仍按同一集合添加动作，避免名单漏站。
            stations.reduce(AnyView(menu)) { view, destination in
                AnyView(view.accessibilityAction(named: Text(destination.switchActionTitle)) {
                    station = destination
                })
            }
        }
    }

    private var menu: some View {
        Menu {
            Picker(name, selection: $station) {
                ForEach(stations, id: \.self) { Text($0.title).tag($0) }
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing: 8) {
                Text(name).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Text(station.title).fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.down")
                    .font(.footnote.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 8))
        }
        .foregroundStyle(.primary)
        .accessibilityLabel(Text(name))
        .accessibilityValue(Text(station.title))
    }
}
#endif

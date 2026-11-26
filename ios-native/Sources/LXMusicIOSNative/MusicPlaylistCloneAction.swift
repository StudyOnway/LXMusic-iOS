#if canImport(UIKit)
import SwiftUI

@available(iOS 15, *)
@MainActor
struct MusicPlaylistCloneAction: ViewModifier {
    let item: CatalogItem
    @StateObject private var model: MusicPlaylistImportModel
    @State private var failure: String?

    init(item: CatalogItem, catalog: NativeCatalog, store: MusicLibraryStore) {
        self.item = item
        _model = StateObject(wrappedValue: MusicPlaylistImportModel(catalog: catalog, store: store))
    }

    @ViewBuilder func body(content: Content) -> some View {
        if item.kind == .playlist {
            content
                .accessibilityAction(named: "克隆到本地") { clone() }
                .contextMenu { Button("克隆到本地") { clone() }.disabled(model.importing) }
                .onChange(of: model.phase) { phase in
                    switch phase {
                    case .done(let message): SystemAccessibilityAnnouncer().announce("已克隆到本地，\(message)")
                    case .failed(let message): failure = message
                    default: break
                    }
                }
                .musicPlaylistError($failure)
        } else { content }
    }

    private func clone() {
        guard !model.importing else { return }
        SystemAccessibilityAnnouncer().announce("正在克隆歌单：\(item.title)")
        model.startImport(item)
    }
}
#endif

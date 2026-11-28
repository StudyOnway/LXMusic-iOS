import Foundation

enum MusicSongInformation {
    static func parameters(_ item: CatalogItem) -> [(name: String, value: String)] {
        let fields = item.fields
        return [
            ("歌曲", item.title), ("站点", item.site.title), ("时长", fields["interval"] ?? ""),
            ("发行日期", fields["releaseDate"] ?? fields["publishTime"] ?? ""),
            ("碟号", fields["discNumber"] ?? ""), ("曲序", fields["trackNumber"] ?? ""),
            ("ISRC", fields["isrc"] ?? ""), ("作曲", fields["composerName"] ?? ""),
            ("唱片公司", fields["recordLabel"] ?? ""), ("版权", fields["copyright"] ?? "")
        ].filter { !$0.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

#if canImport(UIKit)
import SwiftUI

struct MusicSongInformationScreen: View {
    @EnvironmentObject private var session: MusicSession
    let item: CatalogItem

    var body: some View {
        Form {
            MusicAppleCatalogAccess(site: item.site) {
                MusicLoadView(key: "info:\(item.id)", load: { try await session.catalog.detail(item) }) { song in
                    ForEach(MusicSongInformation.parameters(song), id: \.name) { parameter in
                        valueRow(parameter.name, parameter.value)
                    }
                    if !song.subtitle.isEmpty {
                        if let artist = MusicAlbumArtistRoute.decide(fields: song.fields, site: song.site,
                                                                    artistName: song.subtitle) {
                            NavigationLink { CatalogDetailScreen(item: artist) } label: { valueRow("艺人", song.subtitle) }
                        } else { valueRow("艺人", song.subtitle) }
                    }
                    if !song.album.isEmpty {
                        if let id = song.fields["albumId"], !id.isEmpty {
                            NavigationLink {
                                CatalogDetailScreen(item: CatalogItem(site: song.site, kind: .album, key: id,
                                    title: song.album, subtitle: song.subtitle, artwork: song.artwork,
                                    fields: song.fields.filter { ["artistId", "storefront"].contains($0.key) }))
                            } label: { valueRow("专辑", song.album) }
                        } else { valueRow("专辑", song.album) }
                    }
                }
            }
        }.navigationTitle("歌曲信息").navigationBarTitleDisplayMode(.inline)
    }

    private func valueRow(_ name: String, _ value: String) -> some View {
        AdaptiveActionStack(spacing: 8) {
            Text(name).foregroundStyle(.secondary)
            Text(value).frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }
}
#endif

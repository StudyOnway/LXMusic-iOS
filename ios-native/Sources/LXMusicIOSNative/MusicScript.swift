import Foundation

struct MusicScriptError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct MusicScript: Identifiable, Codable, Sendable {
    let id: UUID
    let name, author, version, homepage, summary, origin, code: String
    static let byteLimit = 2 * 1024 * 1024

    static func preview(_ data: Data, origin: String) throws -> Self {
        guard data.count <= byteLimit else { throw MusicScriptError("脚本超过 2 MiB。") }
        guard let code = String(data: data, encoding: .utf8), !code.contains("\0") else {
            throw MusicScriptError("请选择 UTF-8 编码的 JavaScript 脚本。")
        }
        let text = code.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
        guard text.hasPrefix("/*"), let end = text.dropFirst(2).range(of: "*/"),
              !text[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MusicScriptError("未找到 LX 脚本说明或脚本正文。")
        }
        var tags = [String: String]()
        for line in text.dropFirst(2)[..<end.lowerBound].split(whereSeparator: \.isNewline) {
            let tag = line.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "*")))
            let parts = tag.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            if parts.count == 2 { tags[String(parts[0])] = String(parts[1].prefix(1024)) }
        }
        return Self(id: UUID(), name: tags["@name"] ?? "未命名音源", author: tags["@author"] ?? "",
                    version: tags["@version"] ?? "", homepage: tags["@homepage"] ?? "",
                    summary: tags["@description"] ?? "", origin: origin, code: code)
    }

    var scriptInfo: [String: Any] {
        ["id": id.uuidString, "name": name, "author": author, "version": version,
         "homepage": homepage, "description": summary, "script": code]
    }

    static func webURL(_ string: String) throws -> URL {
        guard let url = URL(string: string), ["http", "https"].contains(url.scheme?.lowercased()),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
            throw MusicScriptError("需要有效的 HTTP 或 HTTPS 地址。")
        }
        return url
    }

    static func read(_ url: URL, limit: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw MusicScriptError("文件或响应超过大小限制。") }
        return data
    }
}

enum MusicScriptWire {
    typealias Object = [String: Any]

    static func encode(_ object: Object) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    static func decode(_ text: String) throws -> Object {
        guard let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object else {
            throw MusicScriptError("脚本响应格式错误。")
        }
        return object
    }

    // LX mobile passes toOldMusicInfo(), not the catalog ID or a nested `track` object.
    static func musicInfo(_ item: CatalogItem) -> Object {
        let fields = item.fields
        var info: Object = fields
        info["name"] = item.title
        info["singer"] = item.subtitle
        info["source"] = item.site.rawValue
        info["songmid"] = fields["songmid"] ?? item.key
        info["albumName"] = item.album
        info["albumId"] = fields["albumId"] ?? ""
        info["img"] = item.artwork?.absoluteString ?? ""
        info["interval"] = fields["interval"] ?? ""
        info["typeUrl"] = Object()
        info["types"] = [Object]()
        info["_types"] = Object()
        for key in ["types", "_types"] {
            if let json = fields[key], let value = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
               (key == "types" ? value is [Object] : value is Object) { info[key] = value }
        }
        return info
    }
}

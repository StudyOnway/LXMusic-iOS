import Foundation

/// 音源自动更新判定结论（T8：FR-010/FR-011、AC-015/016/017）。
enum MusicScriptUpdateDecision {
    /// 可替换：新记录——名称/作者/版本/主页/简介以新脚本头为准，id 与导入来源沿用当前记录。
    case replace(MusicScript)
    /// 正文相同：不替换、不弹窗（BR-001）。
    case identical
    /// 下载或校验失败：回退既有「音源更新」弹窗（BR-002）。
    case fallback
}

/// 音源自动更新判定（home-tabs-source-refresh T8）：下载走链接导入同一通道与限额（store 的
/// `fetchUpdateBody`，FR-010），校验沿用导入规则（MusicScript.preview）。更新地址可能含密钥
/// （SPEC §12）：判定只输出结论，不携带地址与错误文案。
enum MusicScriptUpdate {
    /// 清晰入口（T9 接线）：给定当前记录与更新地址得三类结论之一。地址缺失、下载失败
    /// （超时/非 2xx/超限/传输错误）或校验失败一律回退（BR-002：任何失败不劣于现状）。
    @MainActor
    static func decide(current: MusicScript, link: String?, download: (String) async throws -> Data) async -> MusicScriptUpdateDecision {
        guard let link, let data = try? await download(link) else { return .fallback }
        return decide(current: current, data: data)
    }

    /// 正文判定：校验失败（超限/非 UTF-8/含 NUL/无脚本头）→回退；正文相同→不替换；否则可替换
    ///——preview 每次生成新 UUID，可替换记录按当前记录的 id 与导入来源重建（AC-015）。
    static func decide(current: MusicScript, data: Data) -> MusicScriptUpdateDecision {
        guard let parsed = try? MusicScript.preview(data, origin: current.origin) else { return .fallback }
        guard parsed.code != current.code else { return .identical }
        return .replace(MusicScript(id: current.id, name: parsed.name, author: parsed.author, version: parsed.version,
                                    homepage: parsed.homepage, summary: parsed.summary, origin: current.origin, code: parsed.code))
    }
}

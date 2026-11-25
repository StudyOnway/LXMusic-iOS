#if canImport(CommonCrypto) && canImport(JavaScriptCore)
import Foundation
import LXUserApiEngine

/// Swift 宿主驱动 UserApi 引擎的接口（RN 侧 NativeModules.UserApiModule 的对应物，
/// UserApiModule.java 三方法 + api-action 事件）。JS 面契约不变（BR-001/FR-001）：
/// loadScript/sendAction/destroy、api-action 信封三形状、requestKey 配对、preload 注入方式
/// 与 src/utils/nativeModules/userApi.ts 及 upstream-user-api-spec.md §1/§2 逐字一致。
///
/// 线程约定（规约 §6）：方法在主线程调用；`onScriptAction` 由引擎在主队列回调。
public final class UserApiEngineHost {
    private var engine: LXUserApiEngine?

    /// api-action 事件回调。信封三形状（upstream-user-api-spec.md §2，与 RN 事件一致）：
    /// - `{ action, data }`（data 为 JSON 字符串）
    /// - `{ action: "log", type, log }`（无 data 字段）
    /// - `{ action: "init", errorMessage, data }`（data 为硬编码失败 JSON）
    public var onScriptAction: (([String: Any]) -> Void)?

    public init() {}

    /// loadScript（UserApiModule.java:50-67）：已有环境先 destroy（重建 = 先毁后建，规约 §3.4）。
    /// `scriptInfo` 字段：id/name/description/version/author/homepage/script（规约 §1.1）。
    public func loadScript(scriptInfo: [String: Any]) {
        destroy()
        let handler: LXUserApiEventHandler = { [weak self] body in
            guard let self else { return }
            self.onScriptAction?(body)
        }
        let engine = LXUserApiEngine(scriptInfo: scriptInfo, handler: handler)
        self.engine = engine
        engine.start()
    }

    /// sendAction（UserApiModule.java:69-79）：`info` 恒为 JSON 字符串（规约 §1.2）；
    /// 无环境/已销毁时引擎侧丢弃（≡ Android 返回 false 语义）。
    public func sendAction(action: String, info: String) {
        engine?.sendAction(action, info: info)
    }

    /// destroy（UserApiModule.java:81-88，规避上游 destroy 缺陷，规约 §1.3 注）。
    public func destroy() {
        guard let engine else { return }
        self.engine = nil
        engine.invalidateAndTeardown()
    }
}
#endif

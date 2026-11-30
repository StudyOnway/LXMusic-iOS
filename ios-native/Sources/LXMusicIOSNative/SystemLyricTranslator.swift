// MARK: - iOS 18 系统离线翻译（T9/FR-305 实现侧）：Translation 框架只能在
//        canImport(Translation) 门控文件里触碰（Linux 测试编译不到该框架）；运行时
//        再按 iOS 18 可用性门控（部署目标 iOS 15）。协议与调度见 LyricTranslation.swift。
#if canImport(UIKit) && canImport(Translation)
import Foundation
import SwiftUI
// SDK TranslationSession predates Sendable; the nonisolated consumer uses it serially.
@preconcurrency import Translation

/// iOS 18+ 系统离线翻译网关：Translation 框架的会话只能由视图 `.translationTask`
/// 闭包提供（不能自行构造），因此网关持有请求队列——`translate` 入队挂起，视图侧
/// `run(session:)` 持续出队调用，直到任务取消（视图消失）。目标语言固定简体中文，
/// 源语言由系统自动识别（Configuration source = nil）。
@available(iOS 18.0, *)
@MainActor
final class SystemLyricTranslator: LyricTranslator {
    private struct Pending {
        let text: String
        let continuation: CheckedContinuation<String, Error>
    }

    private var queue: [UUID] = []
    private var pending: [UUID: Pending] = [:]

    nonisolated init() {}

    nonisolated func isAvailable() async -> Bool { true }

    func translate(_ text: String) async throws -> String {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending[id] = Pending(text: text, continuation: continuation)
                queue.append(id)
            }
        } onCancel: {
            Task { @MainActor in
                self.pending.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
                self.queue.removeAll { $0 == id }
            }
        }
    }

    // TranslationSession is not Sendable; only this nonisolated consumer owns it.
    nonisolated func run(session: sending TranslationSession) async {
        while !Task.isCancelled {
            guard let (id, text) = await nextRequest() else {
                try? await Task.sleep(nanoseconds: 50_000_000)
                continue
            }
            do {
                let response = try await session.translate(text)
                await complete(id, result: .success(response.targetText))
            } catch {
                await complete(id, result: .failure(error))
            }
        }
        await cancelPending()
    }

    private func nextRequest() -> (UUID, String)? {
        while !queue.isEmpty {
            let id = queue.removeFirst()
            if let request = pending[id] { return (id, request.text) }
        }
        return nil
    }

    private func complete(_ id: UUID, result: Result<String, Error>) {
        pending.removeValue(forKey: id)?.continuation.resume(with: result)
    }

    private func cancelPending() {
        for request in pending.values { request.continuation.resume(throwing: CancellationError()) }
        pending.removeAll(); queue.removeAll()
    }

}

/// 系统翻译会话宿主（仅 iOS 18+ 且注入了系统网关时由 LyricsTranslationHook 挂载）：
/// 页面出现即建立简体中文翻译配置，translationTask 把系统会话接入网关消费循环。
@available(iOS 18.0, *)
struct SystemLyricTranslationHost<Content: View>: View {
    let gateway: SystemLyricTranslator
    @ViewBuilder let content: () -> Content
    @State private var configuration: TranslationSession.Configuration?

    var body: some View {
        content()
            .translationTask(configuration) { session in
                await gateway.run(session: session)
            }
            .onAppear {
                if configuration == nil {
                    configuration = TranslationSession.Configuration(
                        source: nil, target: Locale.Language(identifier: "zh-Hans"))
                }
            }
    }
}
#endif

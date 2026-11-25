import Foundation

/// 播放页进度时间格式化（FR-017，纯函数，Linux 可测）：
/// 不足 1 小时统一 m:ss（0:05、1:05、3:05、59:59），满 1 小时兜底 h:mm:ss（1:01:01）；
/// 亚秒四舍五入到整秒（引擎 0.25s tick 尘埃不进入显示），负值钳到 0。
public func formatPlaybackTime(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.rounded()))
    if total >= 3600 {
        return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }
    return String(format: "%d:%02d", total / 60, total % 60)
}

/// 进度条 VoiceOver 读法（FR-018，纯函数；T3 Apple Music 版式）：
/// 「已播 X 分 X 秒，剩余 Y 分 Y 秒，共 Z 分 Z 秒」——剩余为绝对值读法
/// （时长减已播、负值钳到 0），按整分+秒朗读（满 1 小时为「61 分 1 秒」式
/// 总分钟数），负值输入钳到 0。
public func playbackProgressAccessibilityValue(position: Double, duration: Double) -> String {
    let played = max(0, Int(position.rounded()))
    let total = max(0, Int(duration.rounded()))
    let remaining = max(0, total - played)
    return "已播 \(played / 60) 分 \(played % 60) 秒，剩余 \(remaining / 60) 分 \(remaining % 60) 秒，共 \(total / 60) 分 \(total % 60) 秒"
}

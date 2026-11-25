import Foundation

/// 播放页剩余时间格式化（Apple Music 版式，进度条右侧消费；纯函数，Linux 可测）：
/// 不足 1 小时为 -m:ss，满 1 小时兜底 -h:mm:ss；与 formatPlaybackTime 同精度
/// （四舍五入到整秒）；position 超前 duration 或负输入钳到 -0:00。
public func formatRemainingPlaybackTime(position: Double, duration: Double) -> String {
    let position = max(0, position), duration = max(0, duration)
    let remaining = max(0, Int((duration - position).rounded()))
    return "-" + formatPlaybackTime(Double(remaining))
}

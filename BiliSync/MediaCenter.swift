import Foundation
import MediaPlayer
import UIKit

/**
 * 系统媒体中心（锁屏 / 控制中心 / 灵动岛 / 蓝牙 / 系统空间「正在播放」）
 * - 激活 AVAudioSession(.playback, .moviePlayback)，让系统认作视频播放而非静音音频
 * - 写入 MPNowPlayingInfoCenter.nowPlayingInfo（标题/时长/进度/倍速/封面/媒体类型=视频）
 * - 注册 MPRemoteCommandCenter，支持锁屏与控制中心的播放/暂停/快进快退/拖动进度/切倍速
 * - 配合 Info.plist 的 UIBackgroundModes=audio 保持后台播放
 */
final class MediaCenter {
    static let shared = MediaCenter()

    private var artworkCache: [String: MPMediaItemArtwork] = [:]
    private var lastCoverURL: String = ""
    private var lastTitle: String = ""
    private var setupDone = false

    private init() {}

    /// App 启动时调用一次：激活音频会话 + 注册远程控制命令
    func setup() {
        guard !setupDone else { return }
        setupDone = true
        activateAudioSession()
        registerRemoteCommands()
    }

    private func activateAudioSession() {
        do {
            let ses = AVAudioSession.sharedInstance()
            try ses.setCategory(.playback, mode: .moviePlayback, options: [.allowBluetooth, .allowBluetoothA2DP])
            try ses.setActive(true)
        } catch {
            // 音频会话激活失败不阻断播放，仅影响系统媒体中心显示
        }
    }

    private func registerRemoteCommands() {
        let cc = MPRemoteCommandCenter.shared()

        cc.playCommand.addTarget { [weak self] _ in
            self?.setPlaying(true)
            return .success
        }
        cc.pauseCommand.addTarget { [weak self] _ in
            self?.setPlaying(false)
            return .success
        }
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.setPlaying(!PlayerEngine.shared.isPlaying)
            return .success
        }
        cc.skipForwardCommand.preferredIntervals = [10]
        cc.skipForwardCommand.addTarget { [weak self] _ in
            self?.seekBy(10)
            return .success
        }
        cc.skipBackwardCommand.preferredIntervals = [10]
        cc.skipBackwardCommand.addTarget { [weak self] _ in
            self?.seekBy(-10)
            return .success
        }
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self?.seekTo(e.positionTime)
            return .success
        }
        cc.changePlaybackRateCommand.supportedPlaybackRates = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]
        cc.changePlaybackRateCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
            PlayerEngine.shared.setSpeed(e.playbackRate)
            AppState.shared.userSpeed = e.playbackRate
            SyncController.shared.sendSpeed(e.playbackRate)
            return .success
        }
    }

    private func setPlaying(_ playing: Bool) {
        PlayerEngine.shared.setPaused(!playing)
        AppState.shared.paused = !playing
        SyncController.shared.noteLocalAction()
        pushState(playing: playing)
    }

    private func seekBy(_ delta: Double) {
        let target = max(0, PlayerEngine.shared.position + delta)
        seekTo(target)
    }

    private func seekTo(_ sec: Double) {
        PlayerEngine.shared.seek(sec)
        AppState.shared.posSec = sec
        SyncController.shared.reportState(true)
    }

    /// 播放进度/状态变化时刷新系统媒体中心（由 PlayerEngine 定时与状态回调驱动）
    func update(title: String, cover: String, pos: Double, dur: Double, rate: Float, playing: Bool) {
        let info = MPNowPlayingInfoCenter.default()
        var dict: [String: Any] = [
            MPMediaItemPropertyTitle: title.isEmpty ? "BiliSync" : title,
            MPMediaItemPropertyArtist: "BiliSync",
            MPMediaItemPropertyMediaType: MPMediaType.movie.rawValue,
            MPMediaItemPropertyPlaybackDuration: max(0, dur),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, pos),
            MPNowPlayingInfoPropertyPlaybackRate: playing ? rate : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: rate
        ]
        if let art = artwork(for: cover) {
            dict[MPMediaItemPropertyArtwork] = art
        }
        info.nowPlayingInfo = dict
        if #available(iOS 16.0, *) {
            info.playbackState = playing ? .playing : .paused
        }
    }

    /// 仅刷新播放状态（远程命令回调后用）
    private func pushState(playing: Bool) {
        guard var dict = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        dict[MPNowPlayingInfoPropertyPlaybackRate] = playing ? AppState.shared.userSpeed : 0
        dict[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, PlayerEngine.shared.position)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = dict
        if #available(iOS 16.0, *) {
            MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
        }
    }

    /// 退出播放器/停播时清空系统媒体中心
    func clear() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        if #available(iOS 16.0, *) {
            MPNowPlayingInfoCenter.default().playbackState = .stopped
        }
        lastCoverURL = ""
        lastTitle = ""
    }

    private func artwork(for urlString: String) -> MPMediaItemArtwork? {
        guard !urlString.isEmpty, let url = URL(string: urlString) else { return nil }
        if let cached = artworkCache[urlString] { return cached }
        // 只在封面 URL 变化时异步拉取一次，避免每 0.25s 重复下载
        guard urlString != lastCoverURL else { return nil }
        lastCoverURL = urlString
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self = self, let data = data, let img = UIImage(data: data) else { return }
            let art = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
            self.artworkCache[urlString] = art
            // 拉到封面后补写一次，让锁屏/控制中心显示封面
            if var dict = MPNowPlayingInfoCenter.default().nowPlayingInfo, self.lastCoverURL == urlString {
                dict[MPMediaItemPropertyArtwork] = art
                MPNowPlayingInfoCenter.default().nowPlayingInfo = dict
            }
        }.resume()
        return nil
    }
}

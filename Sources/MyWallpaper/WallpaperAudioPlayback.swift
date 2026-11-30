@preconcurrency import AVFoundation

/// One audio timeline for the wallpaper, independent of desktop window visibility.
@MainActor
final class WallpaperAudioPlayback {
    let player: AVQueuePlayer
    private let looper: AVPlayerLooper
    private let onFailure: @MainActor (String?) -> Void
    private var observations: [NSKeyValueObservation] = []
    private var itemObservation: NSKeyValueObservation?
    private var playbackEnabled = false
    private var disposed = false

    /// Exclude video decoding and preserve the original loop duration, including silence.
    static func prepare(asset: AVAsset, duration: CMTime) async throws -> AVComposition? {
        defer { withExtendedLifetime(asset) {} }
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let fullRange = CMTimeRange(start: .zero, duration: duration)
        for track in tracks {
            try Task.checkCancellation()
            // Do not mix alternative (for example, different language) soundtracks.
            guard try await track.load(.isEnabled) else { continue }
            let range = CMTimeRangeGetIntersection(try await track.load(.timeRange), otherRange: fullRange)
            guard range.isValid, !range.isEmpty else { continue }
            let composition = AVMutableComposition()
            guard let audioTrack = composition.addMutableTrack(withMediaType: .audio,
                                                               preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try audioTrack.insertTimeRange(range, of: track, at: range.start)
            audioTrack.preferredVolume = try await track.load(.preferredVolume)
            if CMTimeCompare(composition.duration, duration) < 0 {
                // AVFoundation trims trailing empty edits. A short, explicitly
                // silenced sample at the end keeps the full video loop duration.
                let paddingDuration = CMTimeMinimum(CMTime(seconds: 0.01, preferredTimescale: 44_100),
                    CMTimeMinimum(range.duration, CMTimeSubtract(duration, composition.duration)))
                guard let padding = composition.addMutableTrack(withMediaType: .audio,
                                                                 preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                try padding.insertTimeRange(CMTimeRange(start: CMTimeSubtract(range.end, paddingDuration),
                    duration: paddingDuration), of: track, at: CMTimeSubtract(duration, paddingDuration))
                padding.preferredVolume = 0
            }
            try Task.checkCancellation()
            return composition.copy() as? AVComposition
        }
        try Task.checkCancellation()
        return nil
    }

    init(asset: AVAsset, settings: WallpaperAudioSettings,
         onFailure: @escaping @MainActor (String?) -> Void) {
        self.onFailure = onFailure
        player = AVQueuePlayer()
        player.preventsDisplaySleepDuringVideoPlayback = false
        settings.apply(to: player)
        let item = AVPlayerItem(asset: asset)
        if let composition = asset as? AVComposition {
            let mix = AVMutableAudioMix()
            mix.inputParameters = composition.tracks.map { track in
                let parameters = AVMutableAudioMixInputParameters(track: track)
                parameters.setVolume(track.preferredVolume, at: .zero)
                return parameters
            }
            item.audioMix = mix
        }
        looper = AVPlayerLooper(player: player, templateItem: item)
        observations.append(player.observe(\.status, options: [.initial, .new]) { [weak self] player, _ in
            guard player.status == .failed else { return }
            let detail = player.error?.localizedDescription
            Task { @MainActor [weak self] in self?.fail(detail) }
        })
        observations.append(looper.observe(\.status, options: [.initial, .new]) { [weak self] looper, _ in
            guard looper.status == .failed else { return }
            let detail = looper.error?.localizedDescription
            Task { @MainActor [weak self] in self?.fail(detail) }
        })
        observations.append(player.observe(\.currentItem, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.observeCurrentItem() }
        })
    }

    func configureAudio(_ settings: WallpaperAudioSettings) {
        guard !disposed else { return }
        settings.apply(to: player)
    }

    func setPlaybackEnabled(_ enabled: Bool) {
        guard !disposed, playbackEnabled != enabled else { return }
        playbackEnabled = enabled
        enabled ? player.play() : player.pause()
    }

    func dispose() {
        guard !disposed else { return }
        disposed = true
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        itemObservation?.invalidate()
        itemObservation = nil
        player.pause()
        looper.disableLooping()
        player.removeAllItems()
    }

    private func observeCurrentItem() {
        guard !disposed else { return }
        itemObservation?.invalidate()
        itemObservation = player.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let detail = item.error?.localizedDescription
            Task { @MainActor [weak self] in self?.fail(detail) }
        }
    }

    private func fail(_ detail: String?) {
        guard !disposed else { return }
        onFailure(detail)
    }
}

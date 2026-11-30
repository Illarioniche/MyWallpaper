@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import MyWallpaper

/// Actual AVFoundation playback with zero-valued samples: no windows, user
/// preferences, or audible test sounds are needed to verify the shared timeline.
@Suite(.serialized)
@MainActor
struct WallpaperAudioPlaybackTests {
    @Test
    func preparingAudioKeepsTheFullVideoLoopDuration() async throws {
        let fixture = try SilentAudioFixture(duration: 0.5)
        defer { fixture.remove() }
        let duration = CMTime(seconds: 2, preferredTimescale: 600)
        let prepared = try await WallpaperAudioPlayback.prepare(asset: fixture.asset, duration: duration)
        let composition = try #require(prepared)
        let audioTracks = try await composition.loadTracks(withMediaType: .audio)
        let videoTracks = try await composition.loadTracks(withMediaType: .video)
        let actualDuration = try await composition.load(.duration)
        #expect(audioTracks.filter { $0.preferredVolume > 0 }.count == 1)
        #expect(audioTracks.filter { $0.preferredVolume == 0 }.count == 1,
                "A silent tail anchor preserves the video's loop boundary.")
        #expect(videoTracks.isEmpty, "The shared player must not decode another copy of the video.")
        #expect(CMTimeCompare(actualDuration, duration) == 0,
                "A short soundtrack must not repeat before its video's loop boundary.")
    }

    @Test
    func playbackWaitsThroughTrailingSilenceBeforeLooping() async throws {
        let fixture = try SilentAudioFixture(duration: 0.2)
        defer { fixture.remove() }
        let prepared = try await WallpaperAudioPlayback.prepare(asset: fixture.asset,
            duration: CMTime(seconds: 1.2, preferredTimescale: 600))
        let composition = try #require(prepared)
        let playback = WallpaperAudioPlayback(asset: composition,
            settings: WallpaperAudioSettings(isMuted: true, volume: 0.5)) { detail in
                Issue.record("Unexpected audio playback error: \(detail ?? "no details")")
            }
        defer { playback.dispose() }
        try await eventually { playback.player.currentItem != nil }
        // Capture before starting: accepting a later loop item could conceal an early restart.
        let firstItem = try #require(playback.player.currentItem)
        let mix = try #require(firstItem.audioMix)
        #expect(mix.inputParameters.count == 2)
        var silentTracks = 0
        for parameters in mix.inputParameters {
            var start: Float = -1
            var end: Float = -1
            var range = CMTimeRange.invalid
            if parameters.getVolumeRamp(for: .zero, startVolume: &start, endVolume: &end, timeRange: &range),
               start == 0, end == 0 { silentTracks += 1 }
        }
        #expect(silentTracks == 1, "The tail anchor must be muted in the looper's copied item.")
        playback.setPlaybackEnabled(true)
        try await eventually { playback.player.timeControlStatus == .playing }
        let started = ContinuousClock.now
        let firstObservedTime = playback.player.currentTime().seconds
        try await eventually { playback.player.currentTime().seconds > 0.5 }
        #expect(playback.player.currentItem === firstItem,
                "The 0.2-second soundtrack must stay in its first item during the padded silence.")
        try await eventually {
            playback.player.currentItem != nil && playback.player.currentItem !== firstItem
                && playback.player.timeControlStatus == .playing
        }
        #expect(ContinuousClock.now - started >= .seconds(max(0, 1.05 - firstObservedTime)),
                "The next loop must wait for the full 1.2-second video duration, not just its audio samples.")
    }

    @Test
    func anAssetWithoutAudioDoesNotCreateAPlaybackSource() async throws {
        let prepared = try await WallpaperAudioPlayback.prepare(
            asset: AVMutableComposition(), duration: CMTime(seconds: 2, preferredTimescale: 600))
        #expect(prepared == nil)
    }

    @Test
    func preparingAudioPreservesItsDelayedStart() async throws {
        let fixture = try SilentAudioFixture(duration: 0.5)
        defer { fixture.remove() }
        let source = fixture.asset
        defer { withExtendedLifetime(source) {} }
        let sourceTracks = try await source.loadTracks(withMediaType: .audio)
        let sourceTrack = try #require(sourceTracks.first)
        let asset = AVMutableComposition()
        let delayedTrack = try #require(asset.addMutableTrack(withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid))
        let delay = CMTime(seconds: 0.75, preferredTimescale: 600)
        try delayedTrack.insertTimeRange(CMTimeRange(start: .zero,
            duration: CMTime(seconds: 0.5, preferredTimescale: 600)), of: sourceTrack, at: delay)
        let prepared = try await WallpaperAudioPlayback.prepare(asset: asset,
            duration: CMTime(seconds: 2, preferredTimescale: 600))
        let composition = try #require(prepared)
        let tracks = try await composition.loadTracks(withMediaType: .audio)
        let track = try #require(tracks.first)
        let firstAudio = try #require(track.segments.first { !$0.isEmpty })
        #expect(CMTimeCompare(firstAudio.timeMapping.target.start, delay) == 0,
                "Extracting audio must preserve silence before a delayed soundtrack.")
    }

    @Test
    func mutingAndUnmutingPreserveTheAdvancingSharedTimeline() async throws {
        let fixture = try SilentAudioFixture(duration: 10)
        defer { fixture.remove() }
        let playback = try await makePlayback(fixture, muted: false)
        defer { playback.dispose() }
        playback.setPlaybackEnabled(true)
        try await eventually {
            playback.player.timeControlStatus == .playing && playback.player.currentTime().seconds > 0.2
        }
        let player = playback.player
        let item = try #require(player.currentItem)
        let beforeMute = player.currentTime().seconds
        playback.configureAudio(WallpaperAudioSettings(isMuted: true, volume: 0.6))
        #expect(player.isMuted && player.volume == 0.6)
        try await eventually { player.currentTime().seconds > beforeMute + 0.15 }
        let beforeUnmute = player.currentTime().seconds
        playback.configureAudio(WallpaperAudioSettings(isMuted: false, volume: 0.6))
        playback.setPlaybackEnabled(true)
        playback.setPlaybackEnabled(true)
        #expect(!player.isMuted && player.volume == 0.6)
        #expect(playback.player === player && player.currentItem === item)
        #expect(player.currentTime().seconds >= beforeUnmute - 0.02,
                "Unmute must not restart or seek the soundtrack.")
        try await eventually { player.currentTime().seconds > beforeUnmute + 0.15 }
    }

    @Test
    func globalPauseSurvivesAudioChangesAndResumesFromTheSamePosition() async throws {
        let fixture = try SilentAudioFixture(duration: 10)
        defer { fixture.remove() }
        let playback = try await makePlayback(fixture, muted: false)
        defer { playback.dispose() }
        playback.setPlaybackEnabled(true)
        try await eventually { playback.player.currentTime().seconds > 0.2 }
        playback.setPlaybackEnabled(false)
        try await eventually { playback.player.timeControlStatus == .paused }
        let pausedPosition = playback.player.currentTime().seconds
        let item = try #require(playback.player.currentItem)
        playback.configureAudio(WallpaperAudioSettings(isMuted: true, volume: 0.3))
        playback.configureAudio(WallpaperAudioSettings(isMuted: false, volume: 0.8))
        playback.setPlaybackEnabled(false)
        try await Task.sleep(for: .milliseconds(150))
        #expect(playback.player.timeControlStatus == .paused)
        #expect(abs(playback.player.currentTime().seconds - pausedPosition) < 0.03)
        #expect(playback.player.currentItem === item)
        #expect(!playback.player.isMuted && playback.player.volume == 0.8)
        playback.setPlaybackEnabled(true)
        try await eventually { playback.player.currentTime().seconds > pausedPosition + 0.15 }
    }

    @Test
    func coverageKeepsOneTimelineUntilEveryDisplayIsHiddenThenResumesIt() async throws {
        let fixture = try SilentAudioFixture(duration: 10)
        defer { fixture.remove() }
        let playback = try await makePlayback(fixture, muted: false)
        defer { playback.dispose() }
        let player = playback.player
        try await eventually { player.currentItem != nil }
        let firstItem = try #require(player.currentItem)
        func applyCoverage(_ coveredDisplays: [Bool]) {
            playback.setPlaybackEnabled(WallpaperEngine.audioPlaybackAllowed(
                playbackEnabled: true, pauseWhenCovered: true, coveredDisplays: coveredDisplays))
        }

        applyCoverage([false, false])
        try await eventually { player.timeControlStatus == .playing && player.currentTime().seconds > 0.2 }
        let beforeCoveringPrimary = player.currentTime().seconds
        applyCoverage([true, false])
        playback.configureAudio(WallpaperAudioSettings(isMuted: true, volume: 0.5))
        try await eventually { player.currentTime().seconds > beforeCoveringPrimary + 0.15 }
        let beforeUnmute = player.currentTime().seconds
        playback.configureAudio(WallpaperAudioSettings(isMuted: false, volume: 0.5))
        #expect(!player.isMuted)
        #expect(playback.player === player && player.currentItem === firstItem)
        #expect(player.currentTime().seconds >= beforeUnmute - 0.02)
        try await eventually { player.currentTime().seconds > beforeUnmute + 0.15 }

        applyCoverage([true, true])
        try await eventually { player.timeControlStatus == .paused }
        let pausedPosition = player.currentTime().seconds
        playback.configureAudio(WallpaperAudioSettings(isMuted: true, volume: 0.5))
        playback.configureAudio(WallpaperAudioSettings(isMuted: false, volume: 0.5))
        try await Task.sleep(for: .milliseconds(150))
        #expect(player.timeControlStatus == .paused,
                "Unmute must not override smart pause when every display is hidden.")
        #expect(abs(player.currentTime().seconds - pausedPosition) < 0.03)

        applyCoverage([false, true])
        #expect(playback.player === player && player.currentItem === firstItem)
        #expect(player.currentTime().seconds >= pausedPosition - 0.02,
                "Uncovering the other screen must resume the shared position instead of restarting it.")
        try await eventually { player.timeControlStatus == .playing && player.currentTime().seconds > pausedPosition + 0.15 }
        #expect(!player.isMuted)
    }

    @Test
    func sharedAudioPolicyHonorsGlobalPausesAndSmartPausePreference() {
        let cases: [(String, Bool, Bool, [Bool], Bool)] = [
            ("Both visible", true, true, [false, false], true),
            ("Only secondary visible", true, true, [true, false], true),
            ("Only primary visible", true, true, [false, true], true),
            ("Every display hidden", true, true, [true, true], false),
            ("Smart pause disabled", true, false, [true, true], true),
            ("Global pause with visible displays", false, true, [false, false], false),
            ("Global pause with smart pause disabled", false, false, [false, true], false),
            ("No displays", true, true, [], false),
            ("No displays with smart pause disabled", true, false, [], false)
        ]
        for (name, playbackEnabled, pauseWhenCovered, coveredDisplays, expected) in cases {
            #expect(WallpaperEngine.audioPlaybackAllowed(playbackEnabled: playbackEnabled,
                pauseWhenCovered: pauseWhenCovered, coveredDisplays: coveredDisplays) == expected,
                "\(name)")
        }
    }

    @Test
    func audioLoopsAndKeepsItsMuteSettingAcrossItems() async throws {
        let fixture = try SilentAudioFixture(duration: 0.3)
        defer { fixture.remove() }
        let playback = try await makePlayback(fixture, muted: true)
        defer { playback.dispose() }
        playback.setPlaybackEnabled(true)
        try await eventually { playback.player.timeControlStatus == .playing }
        let firstItem = try #require(playback.player.currentItem)
        try await eventually {
            playback.player.currentItem != nil && playback.player.currentItem !== firstItem
                && playback.player.timeControlStatus == .playing
        }
        #expect(playback.player.isMuted)
        #expect(playback.player.volume == 0.5)
        playback.configureAudio(WallpaperAudioSettings(isMuted: false, volume: 0.7))
        let secondItem = try #require(playback.player.currentItem)
        try await eventually {
            playback.player.currentItem != nil && playback.player.currentItem !== secondItem
                && playback.player.timeControlStatus == .playing
        }
        #expect(!playback.player.isMuted && playback.player.volume == 0.7)
    }

    @Test
    func disposingStopsPlaybackAndRejectsLateResume() async throws {
        let fixture = try SilentAudioFixture(duration: 10)
        defer { fixture.remove() }
        let playback = try await makePlayback(fixture, muted: true)
        defer { playback.dispose() }
        playback.setPlaybackEnabled(true)
        try await eventually { playback.player.timeControlStatus == .playing }
        playback.dispose()
        playback.setPlaybackEnabled(true)
        playback.configureAudio(WallpaperAudioSettings(isMuted: false, volume: 1))
        try await Task.sleep(for: .milliseconds(100))
        #expect(playback.player.currentItem == nil)
        #expect(playback.player.items().isEmpty)
        #expect(playback.player.timeControlStatus == .paused)
        #expect(playback.player.rate == 0)
    }

    private func makePlayback(_ fixture: SilentAudioFixture, muted: Bool) async throws -> WallpaperAudioPlayback {
        let asset = fixture.asset
        let duration = try await asset.load(.duration)
        let prepared = try await WallpaperAudioPlayback.prepare(asset: asset, duration: duration)
        let composition = try #require(prepared)
        return WallpaperAudioPlayback(asset: composition,
            settings: WallpaperAudioSettings(isMuted: muted, volume: 0.5)) { detail in
                Issue.record("Unexpected audio playback error: \(detail ?? "no details")")
            }
    }

    private func eventually(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { throw AudioTestTimeout() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private struct AudioTestTimeout: Error {}

private struct SilentAudioFixture {
    let url: URL
    var asset: AVURLAsset { AVURLAsset(url: url) }

    init(duration: Double) throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("WallpaperAudioPlaybackTests-\(UUID().uuidString).wav")
        let rate: UInt32 = 44_100
        let byteCount = UInt32(Double(rate) * duration) * 2
        var data = Data()
        func text(_ value: String) { data.append(contentsOf: value.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        text("RIFF"); number(UInt32(36) + byteCount); text("WAVE")
        text("fmt "); number(UInt32(16)); number(UInt16(1)); number(UInt16(1))
        number(rate); number(rate * 2); number(UInt16(2)); number(UInt16(16))
        text("data"); number(byteCount)
        data.append(Data(count: Int(byteCount)))
        try data.write(to: url)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

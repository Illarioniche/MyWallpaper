import AVFoundation
import Testing
@testable import MyWallpaper

@Suite
@MainActor
struct WallpaperAudioTests {
    @Test
    func finiteVolumeIsClampedWithoutChangingValidLevels() {
        let cases: [(Float, Float)] = [(-2, 0), (0, 0), (0.25, 0.25), (0.8, 0.8), (1, 1), (3, 1)]
        for (input, expected) in cases {
            #expect(WallpaperAudioSettings(volume: input).volume == expected)
        }
    }

    @Test(arguments: [Float.nan, .infinity, -.infinity])
    func nonfiniteVolumeRestoresTheDefault(_ value: Float) {
        let settings = WallpaperAudioSettings(isMuted: true, volume: value)
        #expect(settings.volume == 1)
        #expect(settings.isMuted, "Invalid input must not unmute the user's wallpaper.")
    }

    @Test
    func changingVolumeAndMutingAreIndependent() {
        let player = AVQueuePlayer()
        WallpaperAudioSettings(isMuted: true, volume: 0.25).apply(to: player)
        #expect(player.isMuted)
        #expect(player.volume == 0.25)

        WallpaperAudioSettings(isMuted: true, volume: 0.8).apply(to: player)
        #expect(player.isMuted, "Moving the slider must not turn sound on.")
        #expect(player.volume == 0.8)

        WallpaperAudioSettings(isMuted: false, volume: 0.8).apply(to: player)
        #expect(!player.isMuted)
        #expect(player.volume == 0.8, "Unmuting restores the selected level.")

        WallpaperAudioSettings(isMuted: false, volume: 0).apply(to: player)
        #expect(!player.isMuted, "Zero volume is distinct from the mute preference.")
        #expect(player.volume == 0)
        #expect(player.currentItem == nil)
        #expect(player.rate == 0)
        #expect(player.timeControlStatus == .paused)
    }

    @Test
    func invalidVolumeIsNormalizedBeforeReachingTheAudioPlayer() {
        let player = AVQueuePlayer()
        WallpaperAudioSettings(isMuted: false, volume: .nan).apply(to: player)
        #expect(player.volume == 1)
        #expect(!player.isMuted)
        #expect(player.currentItem == nil && player.rate == 0)
    }
}

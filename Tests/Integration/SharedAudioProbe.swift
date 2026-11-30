import AppKit
@preconcurrency import AVFoundation

@main
enum SharedAudioProbe {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = SharedAudioDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

private struct AudioProbeFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
private final class SharedAudioDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            do { try await run(); print("PASS: shared audio survives coverage, mute and display changes; pause, replacement and stop clean up"); exit(0) }
            catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
        }
    }

    private func run() async throws {
        let screens = NSScreen.screens
        try require(!screens.isEmpty, "An active macOS graphical session is required.")
        let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".build/shared-audio-probe")
        let scratch = output.appendingPathComponent("temp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fixtures = try await makeFixtures(in: scratch)
        let engine = WallpaperEngine()
        var covers: [NSWindow] = []
        defer { engine.stop(); covers.forEach { $0.orderOut(nil); $0.close() } }
        func configure(_ muted: Bool, target: DisplayTarget = .all, covered: Bool = true) {
            engine.configure(target: target, scaling: .fill, isMuted: muted, pauseWhenCovered: covered, volume: 0.5)
        }
        configure(true, covered: false)
        try await engine.load(url: fixtures.audioVideo)
        engine.setPlaybackEnabled(true)
        guard let audio = engine.audioPlayback else { throw AudioProbeFailure(message: "No shared audio player.") }
        let player = audio.player
        try await wait("initial audio and video playback") { player.timeControlStatus == .playing && engine.isPlaying }
        guard let item = player.currentItem else { throw AudioProbeFailure(message: "No shared audio item.") }
        try require(visualPlayers.count == screens.count && visualPlayers.allSatisfy(\.isMuted), "Every visual player must remain muted.")
        // Begin away from zero so a reset is observable; the fixture lasts 20 seconds.
        let sought = await player.seek(to: CMTime(seconds: 2, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try require(sought, "Could not establish an audio position.")
        covers.append(makeCover(screens[0].visibleFrame))
        covers[0].orderFrontRegardless()
        configure(false)
        try await wait("primary display coverage") { engine.occludedDisplayCount >= 1 }
        if screens.count > 1 && !engine.isPausedForOcclusion {
            try await advancing(player)
            print("PASS: shared audio continues while the primary display is covered and another remains visible")
        } else {
            print("SKIP: partial-coverage playback needs another visible desktop")
        }
        for screen in screens.dropFirst() {
            let cover = makeCover(screen.visibleFrame); covers.append(cover); cover.orderFrontRegardless()
        }
        try await wait("all video and audio paused by coverage") {
            engine.isPausedForOcclusion && !engine.isPlaying && player.timeControlStatus == .paused
        }
        let beforeMute = player.currentTime().seconds
        configure(true)
        try require(player.isMuted, "Mute did not reach the shared player.")
        configure(false)
        try require(!player.isMuted && player.volume == 0.5, "Unmute did not restore the shared audio level.")
        try await Task.sleep(for: .milliseconds(250))
        try require(player.currentItem === item && player.timeControlStatus == .paused
                    && abs(player.currentTime().seconds - beforeMute) < 0.03,
                    "Mute/unmute resumed or moved audio while all displays were covered.")
        covers.forEach { $0.orderOut(nil) }
        // Other applications may still hide the real desktop; do not move their windows.
        for _ in 0..<30 {
            if engine.isPlaying { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        if engine.isPlaying {
            try await advancing(player)
            print("PASS: uncovering a desktop resumes the existing audio timeline")
        } else {
            try require(player.timeControlStatus == .paused, "Audio resumed while every desktop remained hidden.")
            print("SKIP: automatic uncover resume; other applications still cover the desktops")
        }
        configure(false, covered: false)
        try await advancing(player)
        try require(player.currentItem === item && player.currentTime().seconds >= beforeMute,
                    "Resuming after coverage reset the shared audio timeline.")
        let activePosition = player.currentTime().seconds
        configure(true, covered: false)
        try await advancing(player)
        configure(false, covered: false)
        try require(!player.isMuted && player.currentItem === item && player.currentTime().seconds >= activePosition,
                    "Muting/unmuting active audio reset its timeline.")
        for target in [DisplayTarget.main, .all] {
            let position = player.currentTime().seconds
            configure(false, target: target, covered: false)
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
            try await Task.sleep(for: .milliseconds(150))
            try require(engine.audioPlayback === audio && player.currentItem === item && player.currentTime().seconds >= position,
                        "Rebuilding display surfaces replaced or rewound shared audio.")
            try require(visualPlayers.allSatisfy(\.isMuted), "Display reconfiguration enabled duplicate audio.")
        }
        engine.setPlaybackEnabled(false)
        try await wait("global pause") { player.timeControlStatus == .paused }
        let paused = player.currentTime().seconds
        configure(true, covered: false); configure(false, covered: false)
        try await Task.sleep(for: .milliseconds(250))
        try require(player.timeControlStatus == .paused && abs(player.currentTime().seconds - paused) < 0.03,
                    "Audio settings resumed or moved globally paused audio.")
        engine.setPlaybackEnabled(true)
        try await advancing(player)
        let invalid = scratch.appendingPathComponent("invalid.txt")
        try Data("not video".utf8).write(to: invalid)
        var rejected = false
        do { try await engine.load(url: invalid) } catch { rejected = true }
        try require(rejected && engine.audioPlayback === audio && player.currentItem === item, "Failed replacement disrupted shared audio.")
        try await advancing(player)
        try await engine.load(url: fixtures.videoOnly)
        try require(engine.audioPlayback == nil && player.items().isEmpty && player.rate == 0,
                    "A video without sound retained the previous soundtrack.")
        engine.stop()
        try require(!engine.hasWallpaper && engine.audioPlayback == nil && visualPlayers.isEmpty, "Stop left playback alive.")
        print("PASS: tested \(screens.count) display(s), including fully covered desktops; fixtures contain only silence")
    }

    private var visualPlayers: [AVPlayer] {
        let desktopLevel = Int(CGWindowLevelForKey(.desktopWindow)) + 1
        func player(in layer: CALayer) -> AVPlayer? {
            if let video = layer as? AVPlayerLayer { return video.player }
            return layer.sublayers?.compactMap { player(in: $0) }.first
        }
        return NSApp.windows.filter { $0.isVisible && $0.level.rawValue == desktopLevel }
            .compactMap { $0.contentView?.layer }.compactMap { player(in: $0) }
    }

    private func advancing(_ player: AVPlayer) async throws {
        let position = player.currentTime().seconds
        try await wait("continuous shared audio") { player.timeControlStatus == .playing && player.currentTime().seconds > position + 0.15 }
    }

    private func wait(_ label: String, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            try require(Date() < deadline, "Timed out: \(label)")
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw AudioProbeFailure(message: message) }
    }

    private func makeCover(_ frame: NSRect) -> NSWindow {
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = .normal; window.isOpaque = true; window.backgroundColor = .darkGray
        window.hasShadow = false; window.ignoresMouseEvents = true; window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        return window
    }

    private func makeFixtures(in folder: URL) async throws -> (audioVideo: URL, videoOnly: URL) {
        let video = folder.appendingPathComponent("video-only.mov")
        let writer = try AVAssetWriter(outputURL: video, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 32, AVVideoHeightKey: 32])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB, kCVPixelBufferWidthKey as String: 32, kCVPixelBufferHeightKey as String: 32])
        writer.add(input)
        try require(writer.startWriting(), "Fixture video writer failed to start.")
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        try require(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32ARGB, nil, &buffer) == kCVReturnSuccess, "Fixture pixel buffer allocation failed.")
        guard let buffer else { throw AudioProbeFailure(message: "Missing pixel buffer.") }
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 0x44, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        for frame in 0..<40 {
            try await wait("fixture writer readiness") { input.isReadyForMoreMediaData }
            try require(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 2)), "Fixture frame write failed.")
        }
        input.markAsFinished(); writer.endSession(atSourceTime: CMTime(seconds: 20, preferredTimescale: 600))
        await writer.finishWriting()
        try require(writer.status == .completed, "Fixture video writer failed: \(writer.error?.localizedDescription ?? "unknown")")
        let audio = folder.appendingPathComponent("silence.wav")
        let bytes: UInt32 = 44_100 * 2 * 20
        var wav = Data()
        func text(_ value: String) { wav.append(contentsOf: value.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) { var value = value.littleEndian; withUnsafeBytes(of: &value) { wav.append(contentsOf: $0) } }
        text("RIFF"); number(bytes + 36); text("WAVEfmt "); number(UInt32(16)); number(UInt16(1)); number(UInt16(1))
        number(UInt32(44_100)); number(UInt32(88_200)); number(UInt16(2)); number(UInt16(16)); text("data"); number(bytes)
        wav.append(Data(count: Int(bytes))); try wav.write(to: audio)
        let composition = AVMutableComposition()
        for (url, type) in [(video, AVMediaType.video), (audio, AVMediaType.audio)] {
            let source = AVURLAsset(url: url)
            guard let track = try await source.loadTracks(withMediaType: type).first,
                  let destination = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw AudioProbeFailure(message: "Missing fixture media track.")
            }
            try destination.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: 20, preferredTimescale: 600)), of: track, at: .zero)
        }
        let mixed = folder.appendingPathComponent("silent-audiovisual.mov")
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw AudioProbeFailure(message: "Cannot create fixture exporter.")
        }
        export.outputURL = mixed; export.outputFileType = .mov
        await export.export()
        try require(export.status == .completed, "Fixture export failed: \(export.error?.localizedDescription ?? "unknown")")
        return (mixed, video)
    }
}

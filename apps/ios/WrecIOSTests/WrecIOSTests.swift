import XCTest
import WrecMuxer
@testable import WrecIOS

final class WrecIOSTests: XCTestCase {
    func testPairingPayloadParsesLanAndTailscale() {
        let uri = "wrec://pair?code=482910&port=7420&host=MacBook%20Pro&lan=192.168.1.42&ts=100.84.10.2"
        let parsed = PairingPayload.parse(uri: uri)
        XCTAssertEqual(parsed?.code, "482910")
        XCTAssertEqual(parsed?.port, 7420)
        XCTAssertEqual(parsed?.hostName, "MacBook Pro")
        XCTAssertEqual(parsed?.lanIP, "192.168.1.42")
        XCTAssertEqual(parsed?.tailscaleIP, "100.84.10.2")
    }

    func testPairingPayloadRejectsInvalidScheme() {
        XCTAssertNil(PairingPayload.parse(uri: "https://example.com?code=123456"))
        XCTAssertNil(PairingPayload.parse(uri: "wrec://pair?port=7420"))
    }

    func testLiveStateMmapRoundTrip() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wrec-mmap-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LiveStateStore(containerURL: dir)
        let original = LiveBroadcastSnapshot(
            version: 1,
            phase: .recording,
            startedAtMs: 1_700_000_000_000,
            updatedAtMs: 1_700_000_012_000,
            elapsedSecs: 12,
            outputBytes: 4_194_304,
            videoFrames: 720,
            droppedFrames: 1,
            audioPackets: 512,
            fragmentsFlushed: 6,
            bitrateKbps: 2800,
            rssKb: 14_131,
            width: 1920,
            height: 1080
        )
        store.write(original)
        let readBack = store.read()
        XCTAssertEqual(readBack, original)
        XCTAssertEqual(readBack.rssMb, 14_131.0 / 1024.0, accuracy: 0.01)
    }

    func testSettingsDefaultsAndPresetCaps() {
        var s = RecorderSettings()
        XCTAssertEqual(s.resolution, .r1080p)
        XCTAssertEqual(s.fps, .fps30)
        XCTAssertEqual(s.quality, .high)

        s.quality = .efficient
        s.applyPresetLimits()
        XCTAssertEqual(s.resolution, .r720p)
        XCTAssertEqual(s.fps, .fps30)

        // Explicitly choosing 60 FPS or Native lifts preset to High so the choice sticks.
        s.setFps(.fps60)
        XCTAssertEqual(s.fps, .fps60)
        XCTAssertEqual(s.quality, .high)

        s.quality = .balanced
        s.applyPresetLimits()
        XCTAssertEqual(s.fps, .fps30)
        s.setResolution(.native)
        XCTAssertEqual(s.resolution, .native)
        XCTAssertEqual(s.quality, .high)
    }

    func testRustMuxerCFFICreatesValidFragmentedMovFromSwift() throws {
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wrec-swift-ffi-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: outURL) }

        var cfg = WrecMuxerConfig(
            width: 1280,
            height: 720,
            video_timescale: 90_000,
            video_codec: WREC_VIDEO_CODEC_H264,
            rotation_degrees: 0,
            has_audio: true,
            audio_sample_rate: 48_000,
            audio_channels: 2,
            has_mic: true,
            mic_sample_rate: 48_000,
            mic_channels: 1,
            fragment_duration_ms: 1_000
        )
        let muxer = outURL.path.withCString { wrec_muxer_create($0, &cfg) }
        XCTAssertNotNil(muxer)

        let avcc: [UInt8] = [
            0x01, 0x42, 0xC0, 0x1E, 0xFF, 0xE1, 0x00, 0x17,
            0x67, 0x42, 0xC0, 0x1E, 0xD9, 0x00, 0xA0, 0x47,
            0xFE, 0xC8, 0x00, 0x00, 0x03, 0x00, 0x08, 0x00,
            0x00, 0x03, 0x01, 0xE0, 0x78, 0xB1, 0x75, 0x01,
            0x00, 0x04, 0x68, 0xCE, 0x3C, 0x80
        ]
        XCTAssertEqual(wrec_muxer_set_video_config(muxer, avcc, avcc.count), 0)

        var idr: [UInt8] = [0x00, 0x00, 0x00, 0x10, 0x65]
        idr.append(contentsOf: [UInt8](repeating: 0xAA, count: 15))
        let aac = [UInt8](repeating: 0x21, count: 128)

        for i in 0..<60 {
            let pts = Int64(i) * 3000
            XCTAssertEqual(wrec_muxer_write_video(muxer, idr, idr.count, pts, pts, 3000, i % 30 == 0), 0)
            XCTAssertEqual(wrec_muxer_write_audio(muxer, aac, aac.count, Int64(i) * 1024, 1024), 0)
        }

        var stats = WrecMuxerStats()
        wrec_muxer_stats(muxer, &stats)
        XCTAssertEqual(stats.video_frames, 60)
        XCTAssertEqual(stats.audio_packets, 60)
        XCTAssertEqual(wrec_muxer_finish(muxer), 0)

        let data = try Data(contentsOf: outURL)
        XCTAssertGreaterThan(data.count, 1000)
        // Verify ISO BMFF 'ftyp' header at offset 4.
        XCTAssertEqual(String(data: data[4..<8], encoding: .ascii), "ftyp")
    }
}

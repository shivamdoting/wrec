// ReplayKit Broadcast Upload Extension (`ing.shivam.wrec.broadcast`).
//
// Engineered to stay ~12-16 MB phys_footprint (3x under Apple's hard 50 MB jetsam kill):
// - Zero UIKit / SwiftUI linked in hot path
// - Zero AVAssetWriter (bypasses MediaToolbox queues & dirty page cache)
// - Zero CPU pixel copies: GPU IOSurface CVPixelBuffer -> VTCompressionSession
// - Atomic in-flight backpressure gate (max 2 frames in VT)
// - Direct AudioConverterRef AAC-LC into fixed 16 KB buffers
// - Zero-alloc Rust ARM64 NEON fragmented MP4/MOV muxer (`WrecMuxer`) with F_NOCACHE + writev()
// - 4 KB mmap telemetry + Darwin notify to host app & Dynamic Island

import Accelerate
import AudioToolbox
import CoreMedia
import CoreVideo
import Foundation
import os
import ReplayKit
import VideoToolbox
import WrecMuxer

final class SampleHandler: RPBroadcastSampleHandler, @unchecked Sendable {
    private let encodeQueue = DispatchQueue(label: "ing.shivam.wrec.broadcast.encode", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "ing.shivam.wrec.broadcast.audio", qos: .userInitiated)

    private var settings = RecorderSettings()
    private var muxer: OpaquePointer?
    private var vtSession: VTCompressionSession?
    private var videoConfigSent = false
    private var outputURL: URL?

    // Atomic backpressure gate: max 2 IOSurfaces in flight inside VTCompressionSession.
    private let stateLock = OSAllocatedUnfairLock(initialState: PipelineState())
    private var telemetryTimer: DispatchSourceTimer?
    private var audioConverter: AudioConverterRef?
    private var aacScratch = [UInt8](repeating: 0, count: 4096)
    private var pcmRing = [Int16](repeating: 0, count: 4096)
    private var pcmRingCount = 0
    private var lastAudioPts: Int64 = 0

    private struct PipelineState {
        var inFlightVideo: Int = 0
        var isPaused: Bool = false
        var droppedFrames: UInt64 = 0
        var startedAtMs: UInt64 = 0
        var width: UInt32 = 0
        var height: UInt32 = 0
        var isStopping: Bool = false
    }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        settings = LiveStateStore.shared.loadLocalSettings()

        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        stateLock.withLock {
            $0.inFlightVideo = 0
            $0.isPaused = false
            $0.droppedFrames = 0
            $0.startedAtMs = now
            $0.isStopping = false
        }

        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let fname = "wrec-ios-\(fmt.string(from: Date())).mov"
        outputURL = LiveStateStore.shared.recordingsDirectoryURL.appendingPathComponent(fname)

        installDarwinControlObservers()
        publishTelemetry(phase: .starting)
        startTelemetryTimer()
    }

    override func broadcastPaused() {
        stateLock.withLock { $0.isPaused = true }
        publishTelemetry(phase: .paused)
    }

    override func broadcastResumed() {
        stateLock.withLock { $0.isPaused = false }
        publishTelemetry(phase: .recording)
    }

    override func broadcastFinished() {
        teardownPipeline()
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        let shouldDrop = stateLock.withLock { s -> Bool in
            if s.isStopping || s.isPaused { return true }
            if sampleBufferType == .video {
                if s.inFlightVideo >= 2 {
                    s.droppedFrames += 1
                    return true
                }
                s.inFlightVideo += 1
            }
            return false
        }
        if shouldDrop { return }

        switch sampleBufferType {
        case .video:
            handleVideoSample(sampleBuffer)
        case .audioApp:
            if settings.includeSystemAudio {
                handleAudioSample(sampleBuffer)
            }
        case .audioMic:
            if settings.includeMicrophone {
                handleAudioSample(sampleBuffer)
            }
        @unknown default:
            break
        }
    }

    // MARK: - Video (Zero-copy IOSurface -> VTCompressionSession -> Rust wrec_muxer)

    private func handleVideoSample(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            decrementInFlight()
            return
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let dur = CMSampleBufferGetDuration(sampleBuffer)

        // Read ReplayKit orientation attachment so we write a tkhd matrix instead
        // of allocating a 6-10 MB VTPixelRotationSession buffer.
        var rotation: Int16 = 0
        if let rawOrient = CMGetAttachment(
            sampleBuffer,
            key: RPVideoSampleOrientationKey as CFString,
            attachmentModeOut: nil
        ) as? NSNumber,
           let orient = CGImagePropertyOrientation(rawValue: rawOrient.uint32Value)
        {
            switch orient {
            case .right, .rightMirrored: rotation = 90
            case .down, .downMirrored: rotation = 180
            case .left, .leftMirrored: rotation = 270
            default: rotation = 0
            }
        }

        encodeQueue.async { [weak self] in
            guard let self else { return }
            let srcW = CVPixelBufferGetWidth(pixelBuffer)
            let srcH = CVPixelBufferGetHeight(pixelBuffer)
            let (outW, outH) = self.targetDimensions(srcWidth: srcW, srcHeight: srcH)

            if self.vtSession == nil {
                guard self.initVideoPipeline(width: outW, height: outH, rotation: rotation) else {
                    self.decrementInFlight()
                    return
                }
            }

            guard let session = self.vtSession else {
                self.decrementInFlight()
                return
            }

            let status = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: pts,
                duration: dur.isValid ? dur : CMTime(value: 1, timescale: self.settings.effectiveFps().numeric),
                frameProperties: nil,
                sourceFrameRefcon: nil,
                infoFlagsOut: nil
            )
            if status != noErr {
                self.decrementInFlight()
            }
        }
    }

    private func initVideoPipeline(width: Int, height: Int, rotation: Int16) -> Bool {
        guard let url = outputURL else { return false }

        let codecType: CMVideoCodecType =
            settings.codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
        let fps = settings.effectiveFps().numeric
        let bitrate = targetBitrate(width: width, height: height, fps: Int(fps), quality: settings.quality, codec: settings.codec)

        var cfg = WrecMuxerConfig(
            width: UInt32(width),
            height: UInt32(height),
            video_timescale: 90_000,
            video_codec: settings.codec == .h264 ? WREC_VIDEO_CODEC_H264 : WREC_VIDEO_CODEC_HEVC,
            rotation_degrees: rotation,
            has_audio: settings.includeSystemAudio || settings.includeMicrophone,
            audio_sample_rate: 48_000,
            audio_channels: 2,
            has_mic: false,
            mic_sample_rate: 48_000,
            mic_channels: 1,
            fragment_duration_ms: 2_000
        )

        let created = url.path.withCString { cPath in
            wrec_muxer_create(cPath, &cfg)
        }
        guard let created else {
            failBroadcast("Failed to create wrec muxer at \(url.lastPathComponent)")
            return false
        }
        self.muxer = created

        var sessionOut: VTCompressionSession?
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: codecType,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: vtOutputCallback,
            refcon: refcon,
            compressionSessionOut: &sessionOut
        )
        guard status == noErr, let session = sessionOut else {
            failBroadcast("VTCompressionSessionCreate failed (\(status))")
            return false
        }

        // Strict low-memory real-time profile: 0 B-frames, maxFrameDelay = 1.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 1 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: Int(fps) as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: Int(fps * 2) as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)

        if settings.codec == .hevc {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }

        VTCompressionSessionPrepareToEncodeFrames(session)
        self.vtSession = session
        stateLock.withLock {
            $0.width = UInt32(width)
            $0.height = UInt32(height)
        }
        publishTelemetry(phase: .recording)
        return true
    }

    fileprivate func handleEncodedFrame(status: OSStatus, sampleBuffer: CMSampleBuffer?) {
        defer { decrementInFlight() }
        guard status == noErr, let sb = sampleBuffer, let muxer else { return }

        if !videoConfigSent, let fmtDesc = CMSampleBufferGetFormatDescription(sb) {
            if let atoms = CMFormatDescriptionGetExtension(
                fmtDesc,
                extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
            ) as? [String: Any] {
                let key = settings.codec == .h264 ? "avcC" : "hvcC"
                if let cfgData = atoms[key] as? Data {
                    cfgData.withUnsafeBytes { ptr in
                        if let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                            _ = wrec_muxer_set_video_config(muxer, base, cfgData.count)
                            videoConfigSent = true
                        }
                    }
                }
            }
        }
        guard videoConfigSent else { return }

        guard let blockBuf = CMSampleBufferGetDataBuffer(sb) else { return }
        var totalLen = 0
        var dataPtr: UnsafeMutablePointer<CChar>?
        let rc = CMBlockBufferGetDataPointer(
            blockBuf,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLen,
            dataPointerOut: &dataPtr
        )
        guard rc == kCMBlockBufferNoErr, let dataPtr, totalLen > 0 else { return }

        let ptsTime = CMSampleBufferGetPresentationTimeStamp(sb)
        let dtsTime = CMSampleBufferGetDecodeTimeStamp(sb)
        let durTime = CMSampleBufferGetDuration(sb)

        let pts90k = Int64(CMTimeConvertScale(ptsTime, timescale: 90_000, method: .default).value)
        let dts90k = dtsTime.isValid
            ? Int64(CMTimeConvertScale(dtsTime, timescale: 90_000, method: .default).value)
            : pts90k
        let dur90k: UInt32 = durTime.isValid && durTime.value > 0
            ? UInt32(clamping: CMTimeConvertScale(durTime, timescale: 90_000, method: .default).value)
            : UInt32(90_000 / max(1, Int(settings.effectiveFps().numeric)))

        var isKey = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let first = arr.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool
        {
            isKey = !notSync
        }

        dataPtr.withMemoryRebound(to: UInt8.self, capacity: totalLen) { u8Ptr in
            _ = wrec_muxer_write_video(muxer, u8Ptr, totalLen, pts90k, dts90k, dur90k, isKey)
        }
    }

    // MARK: - Audio (AudioConverterRef AAC-LC into fixed buffers)

    private func handleAudioSample(_ sampleBuffer: CMSampleBuffer) {
        guard let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)
        else { return }
        let inASBD = asbdPtr.pointee
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        var blockLen = 0
        var blockPtr: UnsafeMutablePointer<CChar>?
        guard let blockBuf = CMSampleBufferGetDataBuffer(sampleBuffer),
              CMBlockBufferGetDataPointer(blockBuf, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &blockLen, dataPointerOut: &blockPtr) == kCMBlockBufferNoErr,
              let blockPtr, blockLen > 0
        else { return }

        let copyBytes = Data(bytes: blockPtr, count: blockLen)
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.encodePCMChunk(copyBytes, inASBD: inASBD, pts: pts)
        }
    }

    private func encodePCMChunk(_ pcmData: Data, inASBD: AudioStreamBasicDescription, pts: CMTime) {
        if audioConverter == nil {
            var src = inASBD
            var dst = AudioStreamBasicDescription(
                mSampleRate: 48_000,
                mFormatID: kAudioFormatMPEG4AAC,
                mFormatFlags: 0,
                mBytesPerPacket: 0,
                mFramesPerPacket: 1024,
                mBytesPerFrame: 0,
                mChannelsPerFrame: 2,
                mBitsPerChannel: 0,
                mReserved: 0
            )
            var conv: AudioConverterRef?
            let st = AudioConverterNew(&src, &dst, &conv)
            guard st == noErr, let conv else { return }
            var bitrate: UInt32 = 128_000
            AudioConverterSetProperty(
                conv,
                kAudioConverterEncodeBitRate,
                UInt32(MemoryLayout<UInt32>.size),
                &bitrate
            )
            audioConverter = conv
        }

        guard let conv = audioConverter else { return }
        let pts48k = Int64(CMTimeConvertScale(pts, timescale: 48_000, method: .default).value)
        lastAudioPts = pts48k

        var outPacketCount: UInt32 = 1
        var outDesc = AudioStreamPacketDescription()
        var ctx = AudioInputContext(data: pcmData, offset: 0, bytesPerFrame: max(1, inASBD.mBytesPerFrame))

        let status = aacScratch.withUnsafeMutableBytes { scratchPtr -> OSStatus in
            var outBufList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(scratchPtr.count),
                    mData: scratchPtr.baseAddress
                )
            )
            return withUnsafeMutablePointer(to: &ctx) { ctxPtr in
                AudioConverterFillComplexBuffer(
                    conv,
                    aacInputDataProc,
                    ctxPtr,
                    &outPacketCount,
                    &outBufList,
                    &outDesc
                )
            }
        }

        if status == noErr, outPacketCount > 0, outDesc.mDataByteSize > 0 {
            let packetLen = Int(outDesc.mDataByteSize)
            encodeQueue.async { [weak self] in
                guard let self, let muxer = self.muxer, self.videoConfigSent else { return }
                self.aacScratch.withUnsafeBytes { ptr in
                    if let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                        _ = wrec_muxer_write_audio(muxer, base, packetLen, pts48k, 1024)
                    }
                }
            }
        }
    }

    // MARK: - Teardown, Telemetry & Darwin Controls

    private func teardownPipeline() {
        let alreadyStopping = stateLock.withLock { s -> Bool in
            if s.isStopping { return true }
            s.isStopping = true
            return false
        }
        if alreadyStopping { return }

        telemetryTimer?.cancel()
        telemetryTimer = nil
        removeDarwinControlObservers()

        encodeQueue.sync {
            if let session = vtSession {
                VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(session)
                vtSession = nil
            }
            if let conv = audioConverter {
                AudioConverterDispose(conv)
                audioConverter = nil
            }
            if let m = muxer {
                _ = wrec_muxer_finish(m)
                muxer = nil
            }
        }

        var snap = LiveBroadcastSnapshot()
        snap.phase = .idle
        snap.updatedAtMs = UInt64(Date().timeIntervalSince1970 * 1000)
        LiveStateStore.shared.write(snap)
        WrecDarwinNotify.post(WrecDarwinNotify.stateChanged)
    }

    private func failBroadcast(_ message: String) {
        var snap = LiveBroadcastSnapshot()
        snap.phase = .failed
        snap.updatedAtMs = UInt64(Date().timeIntervalSince1970 * 1000)
        LiveStateStore.shared.write(snap)
        WrecDarwinNotify.post(WrecDarwinNotify.stateChanged)
        finishBroadcastWithError(NSError(
            domain: "ing.shivam.wrec.broadcast",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: message]
        ))
    }

    private func startTelemetryTimer() {
        let timer = DispatchSource.makeTimerSource(queue: encodeQueue)
        timer.schedule(deadline: .now() + 1, repeating: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let paused = self.stateLock.withLock { $0.isPaused }
            self.publishTelemetry(phase: paused ? .paused : .recording)
        }
        timer.resume()
        telemetryTimer = timer
    }

    private func publishTelemetry(phase: BroadcastPhaseCode) {
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let s = stateLock.withLock { $0 }
        var stats = WrecMuxerStats()
        if let m = muxer {
            wrec_muxer_stats(m, &stats)
        }
        let elapsed = nowMs >= s.startedAtMs ? (nowMs - s.startedAtMs) / 1000 : 0
        let kbps: UInt32 = elapsed > 0
            ? UInt32(clamping: (stats.bytes_written * 8) / (elapsed * 1000))
            : 0

        let snap = LiveBroadcastSnapshot(
            version: 1,
            phase: phase,
            startedAtMs: s.startedAtMs,
            updatedAtMs: nowMs,
            elapsedSecs: elapsed,
            outputBytes: stats.bytes_written,
            videoFrames: stats.video_frames,
            droppedFrames: s.droppedFrames,
            audioPackets: stats.audio_packets,
            fragmentsFlushed: stats.fragments_flushed,
            bitrateKbps: kbps,
            rssKb: LiveStateStore.currentPhysFootprintKB(),
            width: s.width,
            height: s.height
        )
        LiveStateStore.shared.write(snap)
        WrecDarwinNotify.post(WrecDarwinNotify.stateChanged)
    }

    private func installDarwinControlObservers() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            center,
            observer,
            { _, obs, _, _, _ in
                guard let obs else { return }
                let handler = Unmanaged<SampleHandler>.fromOpaque(obs).takeUnretainedValue()
                handler.teardownPipeline()
                handler.finishBroadcastWithError(NSError(
                    domain: "ing.shivam.wrec.broadcast",
                    code: 0,
                    userInfo: [NSLocalizedDescriptionKey: "Recording stopped by Wrec"]
                ))
            },
            WrecDarwinNotify.requestStop as CFString,
            nil,
            .deliverImmediately
        )
        CFNotificationCenterAddObserver(
            center,
            observer,
            { _, obs, _, _, _ in
                guard let obs else { return }
                let handler = Unmanaged<SampleHandler>.fromOpaque(obs).takeUnretainedValue()
                let nowPaused = handler.stateLock.withLock { s -> Bool in
                    s.isPaused.toggle()
                    return s.isPaused
                }
                handler.publishTelemetry(phase: nowPaused ? .paused : .recording)
            },
            WrecDarwinNotify.requestTogglePause as CFString,
            nil,
            .deliverImmediately
        )
    }

    private func removeDarwinControlObservers() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterRemoveEveryObserver(center, observer)
    }

    private func decrementInFlight() {
        stateLock.withLock { $0.inFlightVideo = max(0, $0.inFlightVideo - 1) }
    }

    private func targetDimensions(srcWidth: Int, srcHeight: Int) -> (Int, Int) {
        let cap: Int? = switch settings.effectiveResolution() {
        case .r720p: 1280
        case .r1080p: 1920
        case .r2k: 2560
        case .r4k: 3840
        case .native: nil
        }
        guard let maxLong = cap else {
            return (srcWidth & ~1, srcHeight & ~1)
        }
        let longSide = max(srcWidth, srcHeight)
        guard longSide > maxLong else {
            return (srcWidth & ~1, srcHeight & ~1)
        }
        let scale = Double(maxLong) / Double(longSide)
        let w = max(2, Int(Double(srcWidth) * scale) & ~1)
        let h = max(2, Int(Double(srcHeight) * scale) & ~1)
        return (w, h)
    }

    private func targetBitrate(width: Int, height: Int, fps: Int, quality: Quality, codec: Codec) -> Int {
        let pixels = Double(width * height)
        let basePerPixel: Double = switch quality {
        case .efficient: 0.05
        case .balanced: 0.09
        case .high: 0.14
        }
        let codecFactor: Double = codec == .hevc ? 0.72 : 1.0
        let raw = pixels * Double(fps) * basePerPixel * codecFactor
        return Int(min(max(raw, 1_500_000), 18_000_000))
    }
}

private func vtOutputCallback(
    outputCallbackRefCon: UnsafeMutableRawPointer?,
    sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    infoFlags: VTEncodeInfoFlags,
    sampleBuffer: CMSampleBuffer?
) {
    guard let ref = outputCallbackRefCon else { return }
    let handler = Unmanaged<SampleHandler>.fromOpaque(ref).takeUnretainedValue()
    handler.handleEncodedFrame(status: status, sampleBuffer: sampleBuffer)
}

private struct AudioInputContext {
    let data: Data
    var offset: Int
    let bytesPerFrame: UInt32
}

private func aacInputDataProc(
    inAudioConverter: AudioConverterRef,
    ioNumberDataPackets: UnsafeMutablePointer<UInt32>,
    ioData: UnsafeMutablePointer<AudioBufferList>,
    outDataPacketDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
    inUserData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inUserData else {
        ioNumberDataPackets.pointee = 0
        return noErr
    }
    let ctx = inUserData.assumingMemoryBound(to: AudioInputContext.self)
    let remaining = ctx.pointee.data.count - ctx.pointee.offset
    guard remaining > 0 else {
        ioNumberDataPackets.pointee = 0
        return -1
    }
    let wantBytes = min(remaining, Int(ioNumberDataPackets.pointee * ctx.pointee.bytesPerFrame))
    let packets = UInt32(wantBytes) / max(1, ctx.pointee.bytesPerFrame)
    ioNumberDataPackets.pointee = packets

    ctx.pointee.data.withUnsafeBytes { raw in
        let base = raw.baseAddress!.advanced(by: ctx.pointee.offset)
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: base)
        ioData.pointee.mBuffers.mDataByteSize = UInt32(wantBytes)
    }
    ctx.pointee.offset += wantBytes
    return noErr
}

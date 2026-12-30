import AVFoundation
import CoreMedia
import CoreVideo
import VideoToolbox

/// Writes a compact MP4 derivative of a recording for Agent Toolkit paste
/// targets. The source is only read: the screen master, the session package,
/// and any Studio export are never modified. Hardware HEVC is preferred with
/// screen-content tuning (a 3-second keyframe budget, no frame reordering,
/// and roughly 2 Mbps at 1080p), H.264 is the compatibility fallback, audio
/// is re-encoded to low-bitrate AAC or dropped, and the MP4 is written with
/// faststart for network use.
enum AgentVideoTranscoder {
    struct Result: Sendable {
        let url: URL
        let originalBytes: Int
        let compactBytes: Int
        let codec: String
        let droppedDuplicateFrames: Int
    }

    enum Failure: Error {
        case missingVideo, cannotConfigure, failed, stalled
    }

    /// `allowsDuplicateSkipping` is only for untouched masters. A derivative
    /// rendered by the Studio compositor must pass false: a frame whose pixels
    /// repeat can still carry a cursor, zoom, subtitle, or camera change that
    /// the compositor schedules between frames, so edited derivatives keep
    /// every frame. When skipping is allowed, a pixel-exact repeat is dropped
    /// and the final frame of each run is kept so the terminal duration is
    /// preserved exactly.
    nonisolated static func transcode(_ source: URL, in directory: URL,
                                      destination: URL? = nil,
                                      allowsDuplicateSkipping: Bool = true) async throws -> Result {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.missingVideo }
        let originalBytes = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let duration = try await asset.load(.duration)
        let scale = min(1, 1920 / max(size.width, size.height), 1080 / min(size.width, size.height))
        let width = max(2, Int(size.width * scale) / 2 * 2)
        let height = max(2, Int(size.height * scale) / 2 * 2)
        let audioTrack = try await asset.loadTracks(withMediaType: .audio).first

        for codec in [AVVideoCodecType.hevc, .h264] {
            for includeAudio in audioTrack == nil ? [false] : [true, false] {
                try Task.checkCancellation()
                let target = destination
                    ?? directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
                try? FileManager.default.removeItem(at: target)
                do {
                    let written = try await write(asset: asset, track: track, audioTrack: audioTrack,
                                                  includeAudio: includeAudio, size: (width, height),
                                                  transform: transform, duration: duration, codec: codec,
                                                  destination: target,
                                                  allowsDuplicateSkipping: allowsDuplicateSkipping)
                    return Result(url: target, originalBytes: originalBytes, compactBytes: written.compactBytes,
                                  codec: codec.rawValue, droppedDuplicateFrames: written.droppedDuplicateFrames)
                } catch {
                    try? FileManager.default.removeItem(at: target)
                    if error is CancellationError { throw error }
                }
            }
        }
        throw Failure.failed
    }

    private nonisolated static func write(
        asset: AVAsset, track: AVAssetTrack, audioTrack: AVAssetTrack?, includeAudio: Bool,
        size: (Int, Int), transform: CGAffineTransform, duration: CMTime,
        codec: AVVideoCodecType, destination: URL, allowsDuplicateSkipping: Bool
    ) async throws -> (compactBytes: Int, droppedDuplicateFrames: Int) {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.cannotConfigure }
        reader.add(output)

        var audioOutput: AVAssetReaderTrackOutput?
        if includeAudio, let audioTrack {
            let candidate = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
                AVFormatIDKey as String: kAudioFormatLinearPCM,
            ])
            candidate.alwaysCopiesSampleData = false
            if reader.canAdd(candidate) {
                reader.add(candidate)
                audioOutput = candidate
            }
        }

        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        var settings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: size.0,
            AVVideoHeightKey: size.1,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
            AVVideoCompressionPropertiesKey: [
                // Screen-content tuning: short keyframes so seeks and agent
                // frame picks stay sharp, no reordering, and a ~2 Mbps budget
                // at 1080p scaled by area.
                AVVideoAverageBitRateKey: max(300_000, Int(2_000_000 * Double(size.0 * size.1) / 2_073_600)),
                AVVideoMaxKeyFrameIntervalDurationKey: 3,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ]
        if codec == .hevc {
            settings[AVVideoEncoderSpecificationKey] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true,
            ]
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.transform = transform
        guard writer.canAdd(input) else { throw Failure.cannotConfigure }
        writer.add(input)

        var audioInput: AVAssetWriterInput?
        if audioOutput != nil, let audioTrack {
            let candidate = AVAssetWriterInput(mediaType: .audio,
                                               outputSettings: try await Self.audioSettings(for: audioTrack))
            if writer.canAdd(candidate) {
                writer.add(candidate)
                audioInput = candidate
            }
        }

        guard writer.startWriting(), reader.startReading() else { throw writer.error ?? reader.error ?? Failure.failed }
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }
        writer.startSession(atSourceTime: .zero)

        // Audio is small at this bitrate: drain it up front, then re-encode
        // the burst while the video loop runs. Per-input order is what the
        // writer requires, so this interleave is safe.
        if let audioOutput, let audioInput {
            while let sample = audioOutput.copyNextSampleBuffer() {
                try Task.checkCancellation()
                try await append(sample, to: audioInput, writer: writer)
            }
            audioInput.markAsFinished()
        }

        var previous: CMSampleBuffer?
        var terminal: CMSampleBuffer?
        var dropped = 0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            if allowsDuplicateSkipping, let previous, equalPixels(previous, sample) {
                terminal = sample
                dropped += 1
                continue
            }
            terminal = nil
            try await append(sample, to: input, writer: writer)
            previous = sample
        }
        // Keeping the last frame of a dropped run preserves the exact
        // terminal duration; VFR timestamps make the preceding frames span it.
        if let terminal { try await append(terminal, to: input, writer: writer) }
        guard reader.status == .completed else { throw reader.error ?? Failure.failed }
        if duration.isNumeric { writer.endSession(atSourceTime: duration) }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.failed }

        let compact = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        return (compactBytes: compact, droppedDuplicateFrames: dropped)
    }

    /// AAC at 64–96 kbps, with the source's own sample rate and channel count
    /// so the writer input can be configured before any buffer is appended.
    nonisolated private static func audioSettings(for track: AVAssetTrack) async throws -> [String: Any] {
        var sampleRate = 48_000.0
        var channels = 1
        if let description = try await track.load(.formatDescriptions).first,
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description) {
            if asbd.pointee.mSampleRate > 0 { sampleRate = asbd.pointee.mSampleRate }
            if asbd.pointee.mChannelsPerFrame > 0 { channels = Int(asbd.pointee.mChannelsPerFrame) }
        }
        return [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: 80_000,
        ]
    }

    nonisolated private static func append(_ sample: CMSampleBuffer, to input: AVAssetWriterInput,
                                           writer: AVAssetWriter) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else { throw writer.error ?? Failure.failed }
            guard ContinuousClock.now < deadline else { throw Failure.stalled }
            try await Task.sleep(for: .milliseconds(4))
        }
        guard input.append(sample) else { throw writer.error ?? Failure.failed }
    }

    /// Pixel-exact comparison of two frames. A sampled row hash rejects
    /// differences quickly; only matching hashes run the full stride-aware
    /// row comparison, so a "repeat" verdict is always byte-exact.
    nonisolated private static func equalPixels(_ lhs: CMSampleBuffer, _ rhs: CMSampleBuffer) -> Bool {
        guard let first = CMSampleBufferGetImageBuffer(lhs), let second = CMSampleBufferGetImageBuffer(rhs),
              CVPixelBufferGetWidth(first) == CVPixelBufferGetWidth(second),
              CVPixelBufferGetHeight(first) == CVPixelBufferGetHeight(second),
              CVPixelBufferGetBytesPerRow(first) == CVPixelBufferGetBytesPerRow(second),
              CVPixelBufferLockBaseAddress(first, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(first, .readOnly) }
        guard CVPixelBufferLockBaseAddress(second, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(second, .readOnly) }
        guard let a = CVPixelBufferGetBaseAddress(first), let b = CVPixelBufferGetBaseAddress(second) else {
            return false
        }

        let width = CVPixelBufferGetWidth(first)
        let height = CVPixelBufferGetHeight(first)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(first)
        let rowBytes = width * 4
        if sampledSignature(a, bytesPerRow: bytesPerRow, height: height)
            != sampledSignature(b, bytesPerRow: bytesPerRow, height: height) {
            return false
        }
        if bytesPerRow == rowBytes {
            return memcmp(a, b, rowBytes * height) == 0
        }
        for row in 0..<height {
            if memcmp(a.advanced(by: row * bytesPerRow), b.advanced(by: row * bytesPerRow), rowBytes) != 0 {
                return false
            }
        }
        return true
    }

    private nonisolated static func sampledSignature(_ base: UnsafeMutableRawPointer,
                                                     bytesPerRow: Int, height: Int) -> UInt64 {
        let prime: UInt64 = 0x100000001b3
        var hash: UInt64 = 0xcbf29ce484222325
        for row in stride(from: 0, to: height, by: max(1, height / 32)) {
            let rowBase = base.advanced(by: row * bytesPerRow)
            let rowBytes = min(bytesPerRow, 2048)
            let step = max(1, rowBytes / 64)
            for index in 0..<64 {
                hash = (hash ^ UInt64(rowBase.load(fromByteOffset: index * step, as: UInt8.self))) &* prime
            }
        }
        return hash
    }
}

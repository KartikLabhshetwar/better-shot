import AVFoundation
import AVFAudio
import CoreVideo

@main
struct AgentVideoCheck {
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // 1. Untouched master, no audio: duplicate frames collapse, the
        //    terminal frame survives, and the derivative is far smaller.
        let silent = directory.appendingPathComponent("synthetic.mov")
        try await fixture(silent, withAudio: false)
        let compact = try await AgentVideoTranscoder.transcode(silent, in: directory,
                                                               allowsDuplicateSkipping: true)
        let asset = AVURLAsset(url: compact.url)
        let duration = try await asset.load(.duration)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        precondition(abs(duration.seconds - 2) < 0.04, "Duration was \(duration.seconds)")
        precondition(audio.isEmpty)
        precondition(compact.compactBytes > 0 && compact.compactBytes < compact.originalBytes)
        precondition(compact.droppedDuplicateFrames == 58)
        precondition(compact.codec == AVVideoCodecType.hevc.rawValue, "Codec was \(compact.codec)")
        let silentFrames = try await frameCount(of: asset)
        precondition(silentFrames == 3, "Frames were \(silentFrames)")
        let silentBytes = try silent.resourceValues(forKeys: [.fileSizeKey]).fileSize
        precondition(silentBytes == compact.originalBytes)

        // 2. Edited-derivative policy: every frame is kept, because pixel
        //    repeats can still carry compositor state changes.
        let kept = try await AgentVideoTranscoder.transcode(silent, in: directory,
                                                            allowsDuplicateSkipping: false)
        let keptAsset = AVURLAsset(url: kept.url)
        let keptFrames = try await frameCount(of: keptAsset)
        precondition(keptFrames == 60)
        precondition(kept.droppedDuplicateFrames == 0)

        // 3. A master with audio keeps a low-bitrate AAC track.
        let narrated = directory.appendingPathComponent("narrated.mov")
        try await fixture(narrated, withAudio: true)
        let withAudio = try await AgentVideoTranscoder.transcode(narrated, in: directory,
                                                                 allowsDuplicateSkipping: true)
        let audioAsset = AVURLAsset(url: withAudio.url)
        let audioTracks = try await audioAsset.loadTracks(withMediaType: .audio)
        precondition(!audioTracks.isEmpty, "The compact derivative lost its audio track")
        if let track = audioTracks.first {
            let audioDuration = try await track.load(.timeRange).duration
            precondition(abs(audioDuration.seconds - 2) < 0.2, "Audio duration was \(audioDuration.seconds)")
            // Silence collapses far below the 80 kbps target, so only cap it.
            let rate = try await track.load(.estimatedDataRate)
            precondition(rate < 200_000, "Audio data rate was \(rate)")
        }
        let narratedBytes = try narrated.resourceValues(forKeys: [.fileSizeKey]).fileSize
        precondition(narratedBytes == withAudio.originalBytes)

        print("Synthetic master \(compact.originalBytes) → \(compact.compactBytes) bytes (\(compact.codec), no audio), "
              + "60 → \(silentFrames) frames with duplicate skipping, 60 frames without; "
              + "narrated master \(withAudio.originalBytes) → \(withAudio.compactBytes) bytes keeps AAC audio.")
    }

    private static func frameCount(of asset: AVAsset) async throws -> Int {
        let track = try await asset.loadTracks(withMediaType: .video).first!
        let reader = try AVAssetReader(asset: asset)
        // Decoding (rather than passthrough) counts real frames only:
        // passthrough also emits the empty boundary samples the muxer writes.
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(output)
        precondition(reader.startReading())
        var frames = 0
        while output.copyNextSampleBuffer() != nil { frames += 1 }
        precondition(reader.status == .completed)
        return frames
    }

    /// 60 ProRes frames: 30 identical gray frames, then 30 identical lighter
    /// frames. With audio, two seconds of silence are muxed in through a
    /// passthrough composition, which is how a real master carries narration.
    private static func fixture(_ url: URL, withAudio: Bool) async throws {
        let width = 640
        let height = 360
        let video = url.deletingPathExtension().appendingPathExtension(withAudio ? "video.mov" : "mov")
        let writer = try AVAssetWriter(outputURL: video, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.proRes422,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        writer.add(input)
        precondition(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for index in 0..<60 {
            while !input.isReadyForMoreMediaData {
                if let error = writer.error { throw error }
                try await Task.sleep(for: .milliseconds(5))
            }
            var buffer: CVPixelBuffer?
            precondition(CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer) == kCVReturnSuccess)
            let pixelBuffer = buffer!
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            memset(CVPixelBufferGetBaseAddress(pixelBuffer), index < 30 ? 60 : 190,
                   CVPixelBufferGetBytesPerRow(pixelBuffer) * height)
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            precondition(adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: Int64(index), timescale: 30)))
        }
        writer.endSession(atSourceTime: CMTime(value: 2, timescale: 1))
        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
        guard withAudio else {
            precondition(video.standardizedFileURL == url.standardizedFileURL)
            return
        }

        // Write two seconds of silence as AAC, then mux it with the video
        // through a passthrough export so the source is a normal .mov.
        // The audio file is scoped so it finalizes before the composition reads it.
        let audioURL = url.deletingPathExtension().appendingPathExtension("silence.m4a")
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        do {
            let file = try AVAudioFile(forWriting: audioURL, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 96_000,
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000)!
            buffer.frameLength = 96_000
            try file.write(from: buffer)
        }

        let videoAsset = AVURLAsset(url: video)
        let audioAsset = AVURLAsset(url: audioURL)
        let composition = AVMutableComposition()
        let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first!
        let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first!
        let compositionVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        let compositionAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try compositionVideo.insertTimeRange(
            CMTimeRange(start: .zero, duration: try await videoAsset.load(.duration)),
            of: videoTrack, at: .zero)
        try compositionAudio.insertTimeRange(
            CMTimeRange(start: .zero, duration: try await audioAsset.load(.duration)),
            of: audioTrack, at: .zero)

        let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)!
        export.outputURL = url
        export.outputFileType = .mov
        await export.export()
        precondition(export.status == .completed, "Passthrough export status was \(export.status)")
    }
}

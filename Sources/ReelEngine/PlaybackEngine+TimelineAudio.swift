import AVFoundation
import CReelDeps
import ReelCore

/// Parameter copies survive the probe reader. Each feed owns its own seekable input.
package struct ExternalAudioInput: Sendable {
    let url: URL
    let parameters: CodecParameters
    package let origin: MediaTime
    package var index: Int { parameters.streamIndex }

    @concurrent
    package static func open(_ url: URL, track: Int?) async throws -> Self {
        let interrupt = ReadInterrupt()
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let reader = try MediaSource(url: url, interrupt: interrupt, trackLog: false)
                guard let index = track ?? reader.audioStreamIndex, let stream = reader.stream(index),
                      let codecpar = stream.pointee.codecpar,
                      codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO else {
                    throw EngineError.noPlayableStream
                }
                let parameters = try CodecParameters(copying: stream)
                let origin = MediaTime(ffmpeg: stream.pointee.start_time, timeBase: stream.pointee.time_base)
                try Task.checkCancellation()
                return Self(url: url, parameters: parameters, origin: origin ?? reader.startTime ?? .zero)
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            interrupt.abort()
        }
    }
}

extension PlaybackEngine {
    func detachAudioOutput() async {
        audioEventsTask?.cancel()
        audioEventsTask = nil
        let output = shared.audioOutput.withLock { current in
            defer { current = nil }
            return current
        }
        await output?.detach(from: synchronizer)
    }

    /// Replace just the audio feed. Never seek the video demuxer or advance its generation.
    package func replaceAudio(track: Int?, external: ExternalAudioInput? = nil, delay: MediaTime = .zero) async throws {
        guard var current = session else { throw EngineError.notOpen }
        if let track, !current.tracks.audio.contains(where: { $0.streamIndex == track }) {
            throw EngineError.noPlayableStream
        }
        if external == nil, let audio = current.audio, audio.externalURL == nil, let track {
            await selectAudioTrack(track)
            guard session?.audio?.streamIndex == track else { throw EngineError.noPlayableStream }
            return
        }
        let consumer = audioConsumerTask
        let previous = current.audio
        var replacement: AudioSession?
        if let index = external?.index ?? track {
            guard var audio = makeAudioSession(current.demuxer, streamIndex: index, external: external?.parameters)
            else { throw EngineError.noPlayableStream }
            audio.externalURL = external?.url
            replacement = audio
        } else {
            consumer?.cancel()
            audioConsumerTask = nil
        }
        audioDelay = delay
        current.audio = replacement
        current.tracks.selectedAudio = track
        current.info.audioStreamIndex = track
        session = current
        emitTracks()
        if replacement != nil { await attachAudioIfNeeded() }
        await restartAudio(replaced: previous, oldConsumer: consumer)
        if replacement == nil, session?.audio == nil {
            shared.lastAudioEnd.withLock { $0 = nil }
            shared.audioEnded.store(true, ordering: .releasing)
            await detachAudioOutput()
        }
    }
}

extension PacedAudioFeeder {
    func runExternal(_ url: URL, generation: UInt64, from target: MediaTime) async {
        let interrupt = ReadInterrupt()
        await withTaskCancellationHandler {
            func stale() -> Bool { Task.isCancelled || !shared.isCurrent(generation) }
            do {
                let reader = try MediaSource(url: url, interrupt: interrupt, trackLog: false)
                let start = target - thread.preroll
                if start > (reader.startTime ?? .zero) {
                    try reader.seek(toKeyframe: start)
                }
                while !stale(), let packet = try reader.readPacket() {
                    guard packet.streamIndex == streamIndex else { continue }
                    if let time = packet.time {
                        if time + packet.duration < start { continue }
                        guard await waitUntilDue(time, target: target, stale: stale) else { return }
                    }
                    if !stale() { thread.submit(packet, generation: generation) }
                }
            } catch {
                if !stale() { shared.damage.record(.audio, at: target) }
            }
            if !stale() { thread.finish(generation: generation) }
        } onCancel: {
            interrupt.abort()
        }
    }
}

extension DecodedAudioBuffer {
    package static func burst(samples: [Float], channels: Int, rate: Int, format: CMAudioFormatDescription) throws -> Self {
        let frames = samples.count / channels
        let ready = try samples.withUnsafeBufferPointer {
            try AudioSampleBufferFactory.make(samples: $0, frames: frames, formatDescription: format, presentationTime: .zero)
        }
        return Self(sampleBuffer: ready, startSample: 0, frameCount: frames, sampleRate: rate, channelCount: channels)
    }
}

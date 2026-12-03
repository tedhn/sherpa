import AudioToolbox
import AVFoundation
import Foundation
import os

private nonisolated let logger = Logger(subsystem: "my.rooftop.sherpa", category: "voice")

nonisolated enum Voice {
    struct Endpoint: Equatable, Sendable {
        static let production = URL(string: "https://tts.us.assemblyai.com/v1/speech")!

        let url: URL
        let key: String?
    }

    enum Failure: Error, Equatable, Sendable {
        case noAPIKey
        case refused(status: Int, detail: String)
        case transport(String)
        case output(String)
        case decode(String)

        var logFields: String {
            switch self {
            case .noAPIKey: "reason=noAPIKey"
            case .refused(let status, let detail): "reason=refused status=\(status) detail=\(detail)"
            case .transport(let detail): "reason=transport detail=\(detail)"
            case .output(let detail): "reason=output detail=\(detail)"
            case .decode(let detail): "reason=decode detail=\(detail)"
            }
        }
    }

    static let sampleRate = 24_000
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1, interleaved: false)!

    static func request(_ text: String, to endpoint: Endpoint) throws(Failure) -> URLRequest {
        guard let key = endpoint.key, !key.isEmpty else { throw .noAPIKey }
        let body: [String: Any] = [
            "text": text,
            "model_id": "assemblyai-tts-1",
            "encoding": "mp3",
            "stream": true,
        ]
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try! JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        return request
    }

    static func failure(status: Int, body: Data) -> Failure {
        let detail = (try? JSONDecoder().decode(WireError.self, from: body)).map { "\($0.code): \($0.message)" }
            ?? String(decoding: body.prefix(200), as: UTF8.self)
        return .refused(status: status, detail: detail)
    }

    struct Playback: Equatable, Sendable {
        enum Phase: Equatable, Sendable { case filling, playing }
        enum Action: Equatable, Sendable { case play, pause }

        static let headStart = sampleRate / 2

        private(set) var phase = Phase.filling
        private(set) var queued = 0
        private(set) var stalls = 0

        // Called before the frames go to the player: a player left running dry would start them at once.
        mutating func scheduled(_ frames: Int) -> Action? {
            var action: Action?
            if phase == .playing && queued == 0 {
                phase = .filling
                stalls += 1
                action = .pause
            }
            queued += frames
            if phase == .filling && queued >= Self.headStart {
                phase = .playing
                action = .play
            }
            return action
        }

        mutating func played(_ frames: Int) {
            queued -= frames
        }

        mutating func ended() -> Action? {
            guard phase == .filling else { return nil }
            phase = .playing
            return .play
        }
    }

    final class Decoder {
        private var stream: AudioFileStreamID?
        private var converter: AVAudioConverter?
        private var packets = Data()
        private var descriptions: [AudioStreamPacketDescription] = []
        private var failure: Failure?

        init() throws(Failure) {
            let status = AudioFileStreamOpen(Unmanaged.passUnretained(self).toOpaque(), { client, stream, property, _ in
                guard property == kAudioFileStreamProperty_ReadyToProducePackets else { return }
                Unmanaged<Decoder>.fromOpaque(client).takeUnretainedValue().ready(stream)
            }, { client, byteCount, packetCount, bytes, descriptions in
                Unmanaged<Decoder>.fromOpaque(client).takeUnretainedValue().received(byteCount, packetCount, bytes, descriptions)
            }, kAudioFileMP3Type, &stream)
            guard status == noErr else { throw .decode("open \(status)") }
        }

        deinit {
            if let stream { AudioFileStreamClose(stream) }
        }

        func feed(_ bytes: Data) throws(Failure) -> [AVAudioPCMBuffer] {
            guard !bytes.isEmpty, let stream else { return [] }
            let status = bytes.withUnsafeBytes { AudioFileStreamParseBytes(stream, UInt32($0.count), $0.baseAddress, []) }
            guard status == noErr else { throw .decode("parse \(status)") }
            if let failure { throw failure }
            return try convert(ending: false)
        }

        func finish() throws(Failure) -> [AVAudioPCMBuffer] {
            guard converter != nil else { throw .decode("no MP3 frames") }
            return try convert(ending: true)
        }

        private func ready(_ stream: AudioFileStreamID) {
            var description = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            let status = AudioFileStreamGetProperty(stream, kAudioFileStreamProperty_DataFormat, &size, &description)
            guard status == noErr, let input = AVAudioFormat(streamDescription: &description),
                  let converter = AVAudioConverter(from: input, to: format)
            else {
                failure = .decode("no converter for format \(description.mFormatID) at \(description.mSampleRate) Hz")
                return
            }
            self.converter = converter
        }

        private func received(_ byteCount: UInt32, _ packetCount: UInt32, _ bytes: UnsafeRawPointer, _ found: UnsafeMutablePointer<AudioStreamPacketDescription>?) {
            guard let found else {
                failure = .decode("packets without descriptions")
                return
            }
            let base = Int64(packets.count)
            packets.append(bytes.assumingMemoryBound(to: UInt8.self), count: Int(byteCount))
            for var description in UnsafeBufferPointer(start: found, count: Int(packetCount)) {
                description.mStartOffset += base
                descriptions.append(description)
            }
        }

        private func takeInput(_ format: AVAudioFormat) -> AVAudioCompressedBuffer? {
            guard !descriptions.isEmpty else { return nil }
            let input = AVAudioCompressedBuffer(
                format: format,
                packetCapacity: AVAudioPacketCount(descriptions.count),
                maximumPacketSize: Int(descriptions.map(\.mDataByteSize).max()!)
            )
            packets.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: packets.count)
            input.packetDescriptions!.update(from: descriptions, count: descriptions.count)
            input.packetCount = AVAudioPacketCount(descriptions.count)
            input.byteLength = UInt32(packets.count)
            packets.removeAll(keepingCapacity: true)
            descriptions.removeAll(keepingCapacity: true)
            return input
        }

        private func convert(ending: Bool) throws(Failure) -> [AVAudioPCMBuffer] {
            guard let converter else { return [] }
            // Read before converting: the converter holds its lock while it calls the input block.
            let inputFormat = converter.inputFormat
            var buffers: [AVAudioPCMBuffer] = []
            while true {
                let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
                var error: NSError?
                let status = converter.convert(to: output, error: &error) { _, inputStatus in
                    if let input = self.takeInput(inputFormat) {
                        inputStatus.pointee = .haveData
                        return input
                    }
                    inputStatus.pointee = ending ? .endOfStream : .noDataNow
                    return nil
                }
                if output.frameLength > 0 { buffers.append(output) }
                switch status {
                case .haveData: continue
                case .inputRanDry, .endOfStream: return buffers
                case .error: throw .decode(error?.localizedDescription ?? "convert")
                @unknown default: throw .decode("convert status \(status.rawValue)")
                }
            }
        }
    }

    private struct WireError: Decodable {
        let code: String
        let message: String
    }
}

final class Speaker {
    // About 0.1 s of the 64 kbps stream, so the first sound waits on little.
    private static let chunk = 800

    private let endpoint: Voice.Endpoint
    private let urlSession: URLSession
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()

    init(endpoint: Voice.Endpoint, urlSession: URLSession) {
        self.endpoint = endpoint
        self.urlSession = urlSession
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: Voice.format)
    }

    func speak(_ text: String, utterance: Int) async {
        let started = ContinuousClock.now
        let ms = { Int((started.duration(to: .now) / .milliseconds(1)).rounded()) }
        logger.notice("voice asking utterance=\(utterance) chars=\(text.count)")
        var first: Int?
        var frames = 0
        var stalls = 0
        do {
            let request = try Voice.request(text, to: endpoint)
            let (stream, response) = try await urlSession.bytes(for: request)
            if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
                var body = Data()
                for try await byte in stream { body.append(byte) }
                throw Voice.failure(status: status, body: body)
            }
            let decoder = try Voice.Decoder()
            let (played, playedFinish) = AsyncStream.makeStream(of: Void.self)
            let playback = OSAllocatedUnfairLock(initialState: Voice.Playback())
            var scheduled = 0
            var pending = Data()
            func perform(_ action: Voice.Playback.Action?) throws {
                switch action {
                case .play:
                    if first == nil {
                        first = ms()
                        do {
                            if !engine.isRunning { try engine.start() }
                        } catch {
                            throw Voice.Failure.output(error.localizedDescription)
                        }
                    }
                    player.play()
                case .pause:
                    player.pause()
                case nil:
                    break
                }
            }
            func schedule(_ buffers: [AVAudioPCMBuffer]) throws {
                guard !Task.isCancelled else { throw CancellationError() }
                for buffer in buffers {
                    let length = Int(buffer.frameLength)
                    try perform(playback.withLock { $0.scheduled(length) })
                    player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
                        playback.withLock { $0.played(length) }
                        playedFinish.yield()
                    }
                    scheduled += 1
                    frames += length
                }
            }
            for try await byte in stream {
                pending.append(byte)
                if pending.count == Self.chunk {
                    try schedule(decoder.feed(pending))
                    pending.removeAll(keepingCapacity: true)
                }
            }
            try schedule(decoder.feed(pending))
            try schedule(decoder.finish())
            try perform(playback.withLock { $0.ended() })
            stalls = playback.withLock(\.stalls)
            for await _ in played.prefix(scheduled) {}
        } catch {
            if !Task.isCancelled {
                let failure = (error as? Voice.Failure) ?? .transport(error.localizedDescription)
                logger.error("voice failed utterance=\(utterance) ms=\(ms()) \(failure.logFields, privacy: .public)")
                player.stop()
                engine.stop()
                return
            }
        }
        if Task.isCancelled {
            let played = player.lastRenderTime.flatMap(player.playerTime(forNodeTime:)).map { Double($0.sampleTime) / Double(Voice.sampleRate) } ?? 0
            player.stop()
            engine.stop()
            logger.notice("""
                voice stopped utterance=\(utterance) ms=\(ms()) played=\(String(format: "%.3f", played), privacy: .public) \
                audio=\(String(format: "%.3f", Double(frames) / Double(Voice.sampleRate)), privacy: .public)
                """)
            return
        }
        player.stop()
        engine.stop()
        if let first {
            logger.notice("voice spoke utterance=\(utterance) first=\(first) ms=\(ms()) audio=\(String(format: "%.3f", Double(frames) / Double(Voice.sampleRate)), privacy: .public) stalls=\(stalls)")
        }
    }
}

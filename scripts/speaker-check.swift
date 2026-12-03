import AVFoundation
import Foundation

@main
enum SpeakerCheck {
    nonisolated(unsafe) static var failures = 0

    static func expect(_ ok: Bool, _ what: String) {
        print(ok ? "  ok   \(what)" : "  FAIL \(what)")
        if !ok { failures += 1 }
    }

    static let endpoint = Voice.Endpoint(url: URL(string: "https://example.test/v1/speech")!, key: "k-123")

    static func main() async {
        if CommandLine.arguments.contains("--live") {
            await live()
            return
        }
        checkRequest()
        checkFailure()
        checkDecoder()
        checkPlayback()
        exit(failures == 0 ? 0 : 1)
    }

    static func checkRequest() {
        print("request")
        let request = try? Voice.request("Hello, there.", to: endpoint)
        let body = String(decoding: request?.httpBody ?? Data(), as: UTF8.self)
        expect(
            body == #"{"encoding":"mp3","model_id":"assemblyai-tts-1","stream":true,"text":"Hello, there."}"#,
            "the body carries the text, model, mp3 encoding and stream true, got \(body)"
        )
        expect(request?.url?.absoluteString == "https://example.test/v1/speech", "the request goes to the endpoint, got \(request?.url?.absoluteString ?? "nil")")
        expect(request?.httpMethod == "POST", "the request is a POST")
        expect(request?.value(forHTTPHeaderField: "Authorization") == "k-123", "the key goes bare in Authorization")
        expect(request?.value(forHTTPHeaderField: "Content-Type") == "application/json", "the body is declared as JSON")
        let slashes = try? Voice.request("a/b", to: endpoint)
        expect(String(decoding: slashes?.httpBody ?? Data(), as: UTF8.self).hasSuffix(#""text":"a/b"}"#), "a slash in the text is not escaped")
        expect(Voice.Endpoint.production.absoluteString == "https://tts.us.assemblyai.com/v1/speech", "production points at the US speech endpoint")
        for key in [nil, ""] as [String?] {
            var failure: Voice.Failure?
            do { _ = try Voice.request("x", to: Voice.Endpoint(url: endpoint.url, key: key)) } catch { failure = error }
            expect(failure == .noAPIKey, "a key of \(key.map { "'\($0)'" } ?? "nil") is noAPIKey, got \(String(describing: failure))")
        }
    }

    static func checkFailure() {
        print("failure")
        let unauthorized = Data(#"{"code":"unauthorized","message":"Invalid API key"}"#.utf8)
        expect(
            Voice.failure(status: 401, body: unauthorized) == .refused(status: 401, detail: "unauthorized: Invalid API key"),
            "the documented 401 body reads as code and message, got \(Voice.failure(status: 401, body: unauthorized))"
        )
        expect(
            Voice.failure(status: 502, body: Data("Bad Gateway".utf8)) == .refused(status: 502, detail: "Bad Gateway"),
            "a non-JSON 502 body falls back to its text"
        )
        let long = Data(String(repeating: "x", count: 300).utf8)
        expect(
            Voice.failure(status: 500, body: long) == .refused(status: 500, detail: String(repeating: "x", count: 200)),
            "a long fallback body is cut at 200 bytes"
        )
        expect(Voice.Failure.noAPIKey.logFields == "reason=noAPIKey", "noAPIKey fields")
        expect(Voice.Failure.refused(status: 401, detail: "d").logFields == "reason=refused status=401 detail=d", "refused fields")
        expect(Voice.Failure.transport("cut").logFields == "reason=transport detail=cut", "transport fields")
        expect(Voice.Failure.output("no device").logFields == "reason=output detail=no device", "output fields")
        expect(Voice.Failure.decode("parse 1").logFields == "reason=decode detail=parse 1", "decode fields")
    }

    static let fixtures = URL(fileURLWithPath: "scripts/fixtures")

    static func decode(_ mp3: Data, piece: Int) throws(Voice.Failure) -> [AVAudioPCMBuffer] {
        let decoder = try Voice.Decoder()
        var buffers: [AVAudioPCMBuffer] = []
        for start in stride(from: 0, to: mp3.count, by: piece) {
            buffers += try decoder.feed(mp3[start..<min(start + piece, mp3.count)])
        }
        return try buffers + decoder.finish()
    }

    static func samples(_ buffers: [AVAudioPCMBuffer]) -> [Float] {
        buffers.flatMap { buffer in UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)) }
    }

    static func checkDecoder() {
        print("decoder")
        let sine = try! Data(contentsOf: fixtures.appending(path: "sine-440-24k.mp3"))
        let whole = try? decode(sine, piece: sine.count)
        let decoded = samples(whole ?? [])
        expect(
            decoded.count == 13_248,
            "0.5 s of 24 kHz sine decodes to 13248 frames, 12000 plus LAME's start delay and padding out to 23 whole 576-frame packets, got \(decoded.count)"
        )
        expect(whole?.allSatisfy { $0.format == Voice.format } == true, "every buffer is 24 kHz mono Float32")
        let peak = decoded.map(abs).max() ?? 0
        expect((0.45...0.55).contains(peak), "the 0.5 amplitude sine peaks near 0.5, got \(peak)")
        let early = samples((try? Voice.Decoder().feed(sine.prefix(800))) ?? [])
        expect(early.count == 1775, "the first 800 bytes play before the rest arrive, 4 packets of 576 less the decoder's 529-frame delay, got \(early.count)")
        expect(samples((try? decode(sine, piece: 100)) ?? []) == decoded, "100-byte pieces decode to the same \(decoded.count) samples as the whole file")

        let resampled = samples((try? decode(Data(contentsOf: fixtures.appending(path: "sine-440-44k.mp3")), piece: 800)) ?? [])
        expect(
            resampled.count == 13_166,
            "a 44.1 kHz MP3 is resampled, its 21 packets of 1152 frames are 24192 frames or 13166 at 24 kHz, got \(resampled.count)"
        )
        expect((0.45...0.55).contains(resampled.map(abs).max() ?? 0), "the resampled sine still peaks near 0.5")

        let silence = samples((try? decode(Data(contentsOf: fixtures.appending(path: "silence-24k.mp3")), piece: 800)) ?? [])
        expect(silence.count == 13_248 && silence.allSatisfy { $0 == 0 }, "the silent fixture decodes to 13248 zero samples, got \(silence.count)")

        var failure: Voice.Failure?
        do { _ = try decode(Data(String(repeating: "<html>not audio</html>", count: 50).utf8), piece: 800) } catch { failure = error }
        expect(failure == .decode("no MP3 frames"), "bytes that hold no MP3 frame fail at the end, got \(String(describing: failure))")
    }

    static func checkPlayback() {
        print("playback")
        var playback = Voice.Playback()
        let filling = (0..<5).map { _ in playback.scheduled(2304) }
        expect(filling == [nil, nil, nil, nil, nil], "11520 queued frames do not start playback, got \(filling)")
        let crossing = playback.scheduled(2304)
        expect(crossing == .play, "the buffer that brings the queue to 13824 frames starts playback, got \(String(describing: crossing))")
        expect(playback.scheduled(2304) == nil, "more audio while playing needs no action")

        playback.played(16_128)
        let dry = playback.scheduled(2304)
        expect(dry == .pause && playback.stalls == 1, "audio after the queue drained mid-stream pauses first and counts one stall, got \(String(describing: dry)) stalls=\(playback.stalls)")
        let refilling = (0..<4).map { _ in playback.scheduled(2304) }
        expect(refilling == [nil, nil, nil, nil] && playback.stalls == 1, "the pause holds through 11520 frames with no second stall, got \(refilling) stalls=\(playback.stalls)")
        let resumed = playback.scheduled(2304)
        expect(resumed == .play, "13824 queued frames resume playback, got \(String(describing: resumed))")

        let ended = playback.ended()
        playback.played(13_824)
        expect(ended == nil && playback.stalls == 1 && playback.queued == 0, "the drain after the stream ends is no stall, got \(String(describing: ended)) stalls=\(playback.stalls) queued=\(playback.queued)")

        var edge = Voice.Playback()
        let boundary = [edge.scheduled(11_999), edge.scheduled(1)]
        expect(boundary == [nil, .play], "11999 frames wait and the 12000th starts playback, got \(boundary)")

        var short = Voice.Playback()
        let early = [short.scheduled(4000), short.scheduled(4000)]
        let shortEnd = short.ended()
        expect(early == [nil, nil] && shortEnd == .play, "an answer of 8000 frames plays when the stream ends, got \(early) then \(String(describing: shortEnd))")

        var cut = Voice.Playback()
        _ = (0..<6).map { _ in cut.scheduled(2304) }
        cut.played(13_824)
        _ = cut.scheduled(2304)
        let cutEnd = cut.ended()
        expect(cutEnd == .play && cut.stalls == 1, "a stream that ends during a rebuffer plays what it has, got \(String(describing: cutEnd)) stalls=\(cut.stalls)")
    }

    static func live() async {
        let found = Process()
        let output = Pipe()
        found.executableURL = URL(fileURLWithPath: "/usr/bin/sed")
        found.arguments = ["-n", "s/^ASSEMBLYAI_API_KEY *= *//p", "Config/Secrets.xcconfig"]
        found.standardOutput = output
        try? found.run()
        found.waitUntilExit()
        let key = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            print("skip no ASSEMBLYAI_API_KEY in Config/Secrets.xcconfig")
            exit(0)
        }
        let text = "Your screen shows a spreadsheet with three columns, and the cursor is on the total."
        do {
            let request = try Voice.request(text, to: Voice.Endpoint(url: Voice.Endpoint.production, key: key))
            let started = ContinuousClock.now
            let ms = { Int((started.duration(to: .now) / .milliseconds(1)).rounded()) }
            let (stream, response) = try await URLSession.shared.bytes(for: request)
            let first = ms()
            let http = response as? HTTPURLResponse
            expect(http?.statusCode == 200, "status is 200, got \(http?.statusCode ?? 0)")
            expect(
                http?.value(forHTTPHeaderField: "Content-Type") == "audio/mpeg",
                "content-type is audio/mpeg, got \(http?.value(forHTTPHeaderField: "Content-Type") ?? "nil")"
            )
            let decoder = try Voice.Decoder()
            var pending = Data()
            var frames = 0
            for try await byte in stream {
                pending.append(byte)
                if pending.count == 800 {
                    frames += try decoder.feed(pending).reduce(0) { $0 + Int($1.frameLength) }
                    pending.removeAll(keepingCapacity: true)
                }
            }
            frames += try (decoder.feed(pending) + decoder.finish()).reduce(0) { $0 + Int($1.frameLength) }
            let total = ms()
            let seconds = Double(frames) / Double(Voice.sampleRate)
            expect(seconds > 2, "the sentence decodes to more than 2 s of audio, got \(seconds)")
            print("  first byte \(first) ms, total \(total) ms, \(String(format: "%.3f", seconds)) s decoded, \(String(format: "%.2f", seconds / (Double(total - first) / 1000)))x real time")
        } catch {
            print("  FAIL \(error)")
            exit(1)
        }
        exit(failures == 0 ? 0 : 1)
    }
}

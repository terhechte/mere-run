import ArgumentParser
import Foundation
import MediaIO
import MereRunCore

struct VisionWatch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "watch",
        abstract: "Watch a video file, camera, or network stream with MIRAGE and emit timestamped JSON Lines."
    )

    @Argument(help: "Path to a recorded video. Supply exactly one video, --camera, or --stream.")
    var video: String?

    @Option(help: "Camera index (0 for the first camera).")
    var camera: Int?

    @Option(help: "Live HTTP(S), RTSP(S), or RTMP(S) video URL. Requires FFmpeg.")
    var stream: String?

    @Option(help: "Stop before this whole second on the live source's timeline.")
    var durationSeconds: Int?

    @Option(name: [.customShort("m"), .long], help: "Local Kyutai MIRAGE Qwen3.5 checkpoint directory.")
    var model: String

    @Option(help: "User question or instruction to send during the video.")
    var prompt: String

    @Option(help: "Send the prompt at this second. Defaults to the start, or the last file frame with --force-reply.")
    var at: Int?

    @Flag(help: "Disallow silence on the frame that receives the prompt.")
    var forceReply = false

    @Option(help: "Maximum generated tokens per frame, including structural tokens.")
    var maxNewTokens = 64

    @Option(help: "Add this bias to the model's speak logit.")
    var speakBias: Float = 0

    func validate() throws {
        guard [video != nil, camera != nil, stream != nil].filter({ $0 }).count == 1 else {
            throw ValidationError("Supply exactly one video path, --camera, or --stream.")
        }
        guard camera.map({ $0 >= 0 }) ?? true else {
            throw ValidationError("--camera must be greater than or equal to zero.")
        }
        if let stream {
            _ = try networkURL(stream)
        }
        if let durationSeconds {
            guard video == nil, durationSeconds > 0 else {
                throw ValidationError("--duration-seconds must be positive and requires --camera or --stream.")
            }
            guard at.map({ $0 < durationSeconds }) ?? true else {
                throw ValidationError("--at must be earlier than --duration-seconds.")
            }
        }
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError("--prompt must contain text.")
        }
        guard at.map({ $0 >= 0 }) ?? true else {
            throw ValidationError("--at must be greater than or equal to zero.")
        }
        guard maxNewTokens > 0, speakBias.isFinite else {
            throw ValidationError("--max-new-tokens must be positive and --speak-bias must be finite.")
        }
    }

    func run() async throws {
        #if os(macOS)
        if let video {
            let frames = try await AppleVideoSecondFrames(url: URL(fileURLWithPath: video))
            let promptSecond = at ?? (forceReply ? frames.count - 1 : 0)
            guard promptSecond < frames.count else { throw ValidationError("--at is outside the video timeline.") }
            let session = try loadSession()
            let encoder = JSONEncoder()
            for second in 0..<frames.count {
                try Task.checkCancellation()
                let frame = try await frames.frame(at: second)
                try observe(frame, at: second, sendPrompt: second == promptSecond, session: session, encoder: encoder)
            }
        } else if let camera {
            let session = try loadSession()
            let source = try await AppleCameraSecondFrames.open(cameraIndex: camera)
            defer { withExtendedLifetime(source) {} }
            try await watchLive(source.frames, session: session)
        } else if let stream {
            let session = try loadSession()
            let source = try FFmpegNetworkSecondFrames(url: networkURL(stream))
            defer { withExtendedLifetime(source) {} }
            try await watchLive(source.frames, session: session)
        }
        #else
        throw ValidationError("vision watch requires AVFoundation on macOS.")
        #endif
    }

    private func networkURL(_ value: String) throws -> URL {
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
              ["http", "https", "rtsp", "rtsps", "rtmp", "rtmps"].contains(scheme),
              let host = url.host, !host.isEmpty else {
            throw ValidationError("--stream requires an HTTP(S), RTSP(S), or RTMP(S) URL.")
        }
        return url
    }

    #if os(macOS)
    private func loadSession() throws -> MirageSession {
        try MLXBundleSupport.ensureAvailable(quiet: false)
        return try MirageSession(checkpointURL: URL(fileURLWithPath: model, isDirectory: true))
    }

    private func watchLive(
        _ frames: AsyncThrowingStream<LiveVideoFrame, Error>, session: MirageSession
    ) async throws {
        let encoder = JSONEncoder()
        let promptSecond = at ?? 0
        var sentPrompt = false
        for try await sample in frames {
            if let durationSeconds, sample.second >= durationSeconds { break }
            let sendPrompt = !sentPrompt && sample.second >= promptSecond
            try observe(sample.image, at: sample.second, sendPrompt: sendPrompt, session: session, encoder: encoder)
            sentPrompt = sentPrompt || sendPrompt
        }
        try Task.checkCancellation()
        guard sentPrompt else { throw ValidationError("The live source ended before the prompt could be sent.") }
    }

    private func observe(
        _ frame: MediaImage, at second: Int, sendPrompt: Bool, session: MirageSession, encoder: JSONEncoder
    ) throws {
        let text = try session.observe(
            frame, at: Double(second), userMessage: sendPrompt ? prompt : nil,
            maxNewTokens: maxNewTokens, speakBias: speakBias, forceReply: forceReply && sendPrompt
        )
        if !text.isEmpty {
            let line = try encoder.encode(Reply(seconds: second, text: text))
            try FileHandle.standardOutput.write(contentsOf: line + Data([0x0A]))
        }
    }
    #endif

    private struct Reply: Encodable {
        let seconds: Int
        let text: String
    }
}

#if os(macOS)
import Foundation
import Synchronization

/// Decodes a network feed incrementally and drains the pipe even while inference is busy.
package final class FFmpegNetworkSecondFrames {
    package let frames: AsyncThrowingStream<LiveVideoFrame, Error>
    private let process: Process
    private let reader = DispatchGroup()

    package init(url: URL) throws {
        let process = Process()
        let pipe = Pipe()
        let errors = Pipe()
        process.executableURL = try FFmpegProcess.resolveTool(MediaTool.ffmpegPath)
        process.standardOutput = pipe
        process.standardError = errors
        process.arguments = Self.arguments(url: url)
        try process.run()
        self.process = process

        let (frames, continuation) = AsyncThrowingStream.makeStream(
            of: LiveVideoFrame.self, throwing: Error.self, bufferingPolicy: .bufferingNewest(1)
        )
        self.frames = frames

        let diagnostics = Mutex(Data())
        let stderrReader = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: stderrReader) {
            let input = errors.fileHandleForReading
            defer { try? input.close() }
            while let chunk = try? input.read(upToCount: 4096), !chunk.isEmpty {
                diagnostics.withLock { tail in
                    tail.append(chunk)
                    if tail.count > 8192 { tail.removeFirst(tail.count - 8192) }
                }
            }
        }

        DispatchQueue.global(qos: .userInitiated).async(group: reader) {
            let input = pipe.fileHandleForReading
            defer { try? input.close() }
            do {
                var second = 0
                while let image = try Self.readImage(from: input) {
                    continuation.yield(LiveVideoFrame(second: second, image: image))
                    second += 1
                }
                process.waitUntilExit()
                stderrReader.wait()
                guard process.terminationStatus == 0 else {
                    let stderr = diagnostics.withLock { String(decoding: $0, as: UTF8.self) }
                    throw MediaIOError.processFailed(tool: "ffmpeg", status: process.terminationStatus, stderr: stderr)
                }
                continuation.finish()
            } catch {
                if process.isRunning {
                    process.terminate()
                    // Unblock a writer which was already sending a frame when decoding failed.
                    while let bytes = try? input.read(upToCount: 65536), !bytes.isEmpty {}
                    process.waitUntilExit()
                }
                stderrReader.wait()
                continuation.finish(throwing: error)
            }
        }
    }

    deinit {
        if process.isRunning { process.terminate() }
        reader.wait()
    }

    private static func arguments(url: URL) -> [String] {
        var options = [
            "-nostdin", "-hide_banner", "-loglevel", "error", "-rw_timeout", "10000000",
            "-analyzeduration", "1000000", "-probesize", "262144",
        ]
        if ["rtsp", "rtsps"].contains(url.scheme?.lowercased()) {
            options += ["-rtsp_transport", "tcp", "-timeout", "10000000"]
        }
        // The size limit bounds the pipe payload while preserving the original aspect ratio.
        return options + [
            "-i", url.absoluteString, "-map", "0:v:0", "-an", "-sn", "-dn",
            "-vf", "fps=1,scale=w='min(iw,1280)':h='min(ih,1280)':force_original_aspect_ratio=decrease",
            "-c:v", "ppm", "-threads", "1", "-f", "image2pipe", "-flush_packets", "1", "pipe:1",
        ]
    }

    /// FFmpeg's PPM encoder writes P6, dimensions, and max value on three lines,
    /// followed by exactly width × height × 3 bytes of RGB.
    private static func readImage(from input: FileHandle) throws -> MediaImage? {
        guard let magic = try readLine(from: input) else { return nil }
        let dimensions = try readLine(from: input)?.split(separator: " ").compactMap { Int($0) } ?? []
        guard magic == "P6", dimensions.count == 2, try readLine(from: input) == "255",
              (1...1280).contains(dimensions[0]), (1...1280).contains(dimensions[1]) else {
            throw MediaIOError.videoOperationFailed("FFmpeg returned an invalid video frame header.")
        }
        let width = dimensions[0]
        let height = dimensions[1]
        let byteCount = width * height * 3
        var rgb = Data()
        rgb.reserveCapacity(byteCount)
        while rgb.count < byteCount {
            guard let chunk = try input.read(upToCount: byteCount - rgb.count), !chunk.isEmpty else {
                throw MediaIOError.videoOperationFailed("FFmpeg returned a truncated video frame.")
            }
            rgb.append(chunk)
        }
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        rgb.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for index in 0..<(width * height) {
                rgba[index * 4] = bytes[index * 3]
                rgba[index * 4 + 1] = bytes[index * 3 + 1]
                rgba[index * 4 + 2] = bytes[index * 3 + 2]
            }
        }
        return try MediaImage(width: width, height: height, rgba8: rgba)
    }

    private static func readLine(from input: FileHandle) throws -> String? {
        var bytes = Data()
        while bytes.count < 64 {
            guard let byte = try input.read(upToCount: 1), let character = byte.first else {
                if bytes.isEmpty { return nil }
                break
            }
            if character == 10 { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(character)
        }
        throw MediaIOError.videoOperationFailed("FFmpeg returned an invalid video frame header.")
    }
}
#endif

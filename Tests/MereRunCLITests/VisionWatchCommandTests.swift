import XCTest
@testable import MereRunCLI

final class VisionWatchCommandTests: XCTestCase {
    func testParsesTimedForcedReplyThroughRoot() throws {
        let parsed = try MereRunCLI.parseAsRoot([
            "vision", "watch", "video.mp4", "-m", "checkpoint",
            "--prompt", "What happened?", "--at", "3", "--force-reply",
            "--max-new-tokens", "32", "--speak-bias", "0.25",
        ])
        let command = try XCTUnwrap(parsed as? VisionWatch)
        XCTAssertEqual(command.video, "video.mp4")
        XCTAssertEqual(command.model, "checkpoint")
        XCTAssertEqual(command.prompt, "What happened?")
        XCTAssertEqual(command.at, 3)
        XCTAssertTrue(command.forceReply)
        XCTAssertEqual(command.maxNewTokens, 32)
        XCTAssertEqual(command.speakBias, 0.25)
    }

    func testRejectsInvalidFrameAndDecodeParameters() {
        let base = ["video.mp4", "-m", "checkpoint", "--prompt", "Watch for a dog."]
        for options in [["--at", "-1"], ["--max-new-tokens", "0"], ["--speak-bias", "inf"]] {
            XCTAssertThrowsError(try VisionWatch.parse(base + options))
        }
    }

    func testParsesLiveInputsThroughRoot() throws {
        let base = ["vision", "watch", "-m", "checkpoint", "--prompt", "Tell me when a dog appears."]
        let camera = try XCTUnwrap(MereRunCLI.parseAsRoot(base + ["--camera", "0"]) as? VisionWatch)
        XCTAssertEqual(camera.camera, 0)
        XCTAssertNil(camera.video)
        XCTAssertNil(camera.stream)

        let url = "rtsp://127.0.0.1:8554/live"
        let stream = try XCTUnwrap(MereRunCLI.parseAsRoot(
            base + ["--stream", url, "--duration-seconds", "6", "--at", "2"]
        ) as? VisionWatch)
        XCTAssertEqual(stream.stream, url)
        XCTAssertEqual(stream.durationSeconds, 6)
        XCTAssertEqual(stream.at, 2)
    }

    func testRejectsMissingConflictingAndInvalidLiveInputs() {
        let base = ["vision", "watch", "-m", "checkpoint", "--prompt", "Watch for a dog."]
        for source in [
            [], ["file.mp4", "--camera", "0"], ["--camera", "0", "--stream", "https://example.com/live"],
            ["--camera", "-1"], ["--stream", "file:///tmp/clip.mp4"], ["--stream", "http://"],
            ["file.mp4", "--duration-seconds", "2"], ["--camera", "0", "--duration-seconds", "0"],
            ["--camera", "0", "--duration-seconds", "5", "--at", "5"],
        ] {
            XCTAssertThrowsError(try MereRunCLI.parseAsRoot(base + source), "\(source)")
        }
    }
}

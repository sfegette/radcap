import XCTest
import AppKit
import AVFoundation
@testable import Radcap

/// Writer failure reporting (issue #20). No camera or microphone needed: real writers
/// are fed synthetic samples through the same entry points capture uses.
final class WriterFailureTests: XCTestCase {

    private var manager: CaptureManager!
    private var coordinator: RecordingCoordinator!

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        manager = CaptureManager(configureCapture: false)
        coordinator = RecordingCoordinator(captureManager: manager)
    }

    override func tearDown() {
        manager.stopRecording()
        manager.outputQueue.sync {}
        super.tearDown()
    }

    func testDeadWriterFoundByNextSampleEndsTheRecording() throws {
        let (writer, input) = try makeAudioWriter(name: "nextsample")
        manager.beginRecording(writer: writer, videoInput: nil, audioInput: input)
        manager.outputQueue.sync {}
        writer.cancelWriting()

        feedAudio()

        waitUntilStopped()
        XCTAssertTrue(manager.lastError?.contains("nextsample") == true, manager.lastError ?? "nil")
    }

    func testFailedAppendIsReportedWithoutAnotherSample() throws {
        let writer = try makeWriter(name: "badappend")
        let input = FailingInput(mediaType: .audio, outputSettings: nil)
        input.writer = writer
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        manager.beginRecording(writer: writer, videoInput: nil, audioInput: input)

        feedAudio()   // the only sample

        XCTAssertEqual(input.appendCount, 1)
        waitUntilStopped(timeout: 0.5)   // sooner than the once-a-second check
        XCTAssertTrue(manager.lastError?.contains("badappend") == true, manager.lastError ?? "nil")
    }

    /// No sample is ever fed, so only the periodic check can notice the dead writer.
    func testPeriodicCheckFindsADeadWriterWhenNoSamplesArrive() throws {
        let (writer, input) = try makeAudioWriter(name: "nosamples")
        manager.beginRecording(writer: writer, videoInput: nil, audioInput: input)
        manager.outputQueue.sync {}
        writer.cancelWriting()

        waitUntilStopped()
        XCTAssertTrue(manager.lastError?.contains("nosamples") == true, manager.lastError ?? "nil")
    }

    func testStaleFailureDoesNotStopTheNextRecording() throws {
        let (first, firstInput) = try makeAudioWriter(name: "stale-first")
        let (second, secondInput) = try makeAudioWriter(name: "stale-second")
        manager.beginRecording(writer: first, videoInput: nil, audioInput: firstInput)
        manager.outputQueue.sync {}
        first.cancelWriting()

        // Detected on the output queue; the stop request is now waiting on the main queue.
        feedAudio()
        // Before it runs, the user stops and starts again.
        manager.stopRecording()
        manager.beginRecording(writer: second, videoInput: nil, audioInput: secondInput)
        drainMainQueue()

        XCTAssertTrue(manager.isRecording)
        XCTAssertEqual(second.status, .writing)
        XCTAssertNil(manager.lastError)

        manager.stopRecording()
        XCTAssertTrue(manager.lastError?.contains("stale-first") == true, manager.lastError ?? "nil")
    }

    func testEarlierErrorIsHeldUntilTheCurrentRecordingStops() throws {
        let earlier = try makeFailedWriter(name: "earlier")
        let (current, input) = try makeAudioWriter(name: "current")
        manager.outputQueue.sync { manager.handleWriterCompletion(earlier, outputURL: earlier.outputURL) }
        // The next recording starts before that error reaches the main queue.
        manager.beginRecording(writer: current, videoInput: nil, audioInput: input)
        drainMainQueue()
        XCTAssertNil(manager.lastError)

        // The current recording then fails too: neither message may be lost.
        manager.outputQueue.sync {}
        current.cancelWriting()
        feedAudio()
        waitUntilStopped()
        manager.outputQueue.sync {}
        drainMainQueue()

        XCTAssertTrue(manager.lastError?.contains("earlier") == true, manager.lastError ?? "nil")
        XCTAssertTrue(manager.lastError?.contains("current") == true, manager.lastError ?? "nil")
    }

    /// The earlier error is published at stop; starting again right away must not clear it.
    func testHeldErrorSurvivesAnImmediateNewStart() throws {
        let earlier = try makeFailedWriter(name: "survivor")
        let (current, input) = try makeAudioWriter(name: "survivor-current")
        manager.beginRecording(writer: current, videoInput: nil, audioInput: input)
        manager.outputQueue.sync { manager.handleWriterCompletion(earlier, outputURL: earlier.outputURL) }
        drainMainQueue()
        XCTAssertNil(manager.lastError)   // still held
        manager.stopRecording()
        XCTAssertTrue(manager.lastError?.contains("survivor") == true, manager.lastError ?? "nil")

        // Fails in preflight, so no capture hardware is touched.
        let saved = AppSettings.shared.outputDirectory
        defer { AppSettings.shared.outputDirectory = saved }
        AppSettings.shared.outputDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-\(UUID().uuidString)")
        XCTAssertFalse(manager.startRecording())

        XCTAssertTrue(manager.lastError?.contains("survivor") == true, manager.lastError ?? "nil")
        XCTAssertTrue(manager.lastError?.contains("unavailable") == true, manager.lastError ?? "nil")
    }

    func testEarlierWriterFailureDoesNotSuppressLaterOne() throws {
        let first = try makeFailedWriter(name: "first")
        let second = try makeFailedWriter(name: "second")

        manager.handleWriterCompletion(first, outputURL: first.outputURL)
        manager.handleWriterCompletion(second, outputURL: second.outputURL)
        drainMainQueue()

        XCTAssertTrue(manager.lastError?.contains("second") == true, manager.lastError ?? "nil")
    }

    func testSameWriterFailureIsReportedOnce() throws {
        let (writer, input) = try makeAudioWriter(name: "once")
        manager.beginRecording(writer: writer, videoInput: nil, audioInput: input)
        manager.outputQueue.sync {}
        writer.cancelWriting()
        feedAudio()
        waitUntilStopped()
        XCTAssertNotNil(manager.lastError)
        manager.lastError = nil   // user dismissed the alert

        // Report the same writer again, as finalization does.
        manager.outputQueue.sync { manager.handleWriterCompletion(writer, outputURL: writer.outputURL) }
        drainMainQueue()

        XCTAssertNil(manager.lastError)
    }

    // MARK: - Helpers

    private func makeWriter(name: String) throws -> AVAssetWriter {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString).mov")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return try AVAssetWriter(outputURL: url, fileType: .mov)
    }

    private func makeAudioWriter(name: String) throws -> (AVAssetWriter, AVAssetWriterInput) {
        let writer = try makeWriter(name: name)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        return (writer, input)
    }

    /// A writer pointed at an existing file fails `startWriting()` and stays `.failed`.
    private func makeFailedWriter(name: String) throws -> AVAssetWriter {
        let writer = try makeWriter(name: name)
        try Data("occupied".utf8).write(to: writer.outputURL)
        writer.add(AVAssetWriterInput(mediaType: .audio, outputSettings: nil))
        XCTAssertFalse(writer.startWriting())
        XCTAssertEqual(writer.status, .failed)
        return writer
    }

    /// Feeds one short buffer of silent PCM, like the audio data output would.
    private func feedAudio() {
        let sample: CMSampleBuffer
        do { sample = try makeAudioSample() } catch { return XCTFail("no audio sample: \(error)") }
        manager.outputQueue.sync { manager.processSample(sample, isVideo: false) }
    }

    private func makeAudioSample() throws -> CMSampleBuffer {
        var description = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
            mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                       formatDescriptionOut: &format)
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 2048,
                                           blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                           dataLength: 2048, flags: kCMBlockBufferAssureMemoryNowFlag,
                                           blockBufferOut: &block)
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: try XCTUnwrap(block), offsetIntoDestination: 0, dataLength: 2048)
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: try XCTUnwrap(block), formatDescription: try XCTUnwrap(format),
            sampleCount: 1024, presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sample)
        return try XCTUnwrap(sample)
    }

    private func waitUntilStopped(timeout: TimeInterval = 3) {
        let deadline = Date().addingTimeInterval(timeout)
        while manager.isRecording && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(manager.isRecording, "recording was not stopped")
        drainMainQueue()
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1)
    }
}

/// An input whose append fails and takes the writer down with it.
private final class FailingInput: AVAssetWriterInput {
    weak var writer: AVAssetWriter?
    private(set) var appendCount = 0

    override var isReadyForMoreMediaData: Bool { true }

    override func append(_ sampleBuffer: CMSampleBuffer) -> Bool {
        appendCount += 1
        writer?.cancelWriting()
        return false
    }
}

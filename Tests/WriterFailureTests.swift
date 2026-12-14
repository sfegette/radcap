import XCTest
import AppKit
import AVFoundation
@testable import Radcap

/// Writer failure reporting (issue #20). No camera or microphone needed: a writer
/// pointed at an existing file fails `startWriting()` and stays in `.failed`.
final class WriterFailureTests: XCTestCase {

    func testFailureWhileRecordingEndsTheRecordingAndKeepsTheError() throws {
        _ = NSApplication.shared
        let manager = CaptureManager(configureCapture: false)
        let coordinator = RecordingCoordinator(captureManager: manager)
        manager.isRecording = true
        let writer = try makeFailedWriter(name: "midrecording")

        manager.handleFailureWhileRecording(writer)

        let stopped = expectation(for: NSPredicate { _, _ in !manager.isRecording }, evaluatedWith: nil)
        wait(for: [stopped], timeout: 3)
        XCTAssertTrue(manager.lastError?.contains(writer.outputURL.lastPathComponent) == true)
        withExtendedLifetime(coordinator) {}
    }

    func testEarlierWriterFailureDoesNotSuppressLaterOne() throws {
        let manager = CaptureManager(configureCapture: false)
        let first = try makeFailedWriter(name: "first")
        let second = try makeFailedWriter(name: "second")

        manager.handleWriterCompletion(first, outputURL: first.outputURL)
        manager.handleWriterCompletion(second, outputURL: second.outputURL)
        drainMainQueue()

        XCTAssertTrue(manager.lastError?.contains("second") == true, manager.lastError ?? "nil")
    }

    func testSameWriterFailureIsReportedOnce() throws {
        let manager = CaptureManager(configureCapture: false)
        let writer = try makeFailedWriter(name: "once")

        manager.handleFailureWhileRecording(writer)
        drainMainQueue()
        manager.lastError = nil   // user dismissed the alert
        manager.handleWriterCompletion(writer, outputURL: writer.outputURL)
        drainMainQueue()

        XCTAssertNil(manager.lastError)
    }

    private func makeFailedWriter(name: String) throws -> AVAssetWriter {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString).mov")
        try Data("occupied".utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.add(AVAssetWriterInput(mediaType: .audio, outputSettings: nil))
        XCTAssertFalse(writer.startWriting())
        XCTAssertEqual(writer.status, .failed)
        return writer
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1)
    }
}

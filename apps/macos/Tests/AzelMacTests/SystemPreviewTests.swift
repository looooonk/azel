import AppKit
import AVFAudio
import PDFKit
import Quartz
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    private func samplePDF(pages: Int) throws -> Data {
        let data = NSMutableData()
        let recorder = try XCTUnwrap(CGDataConsumer(data: data))
        var page = CGRect(x: 0, y: 0, width: 500, height: 800)
        let canvas = try XCTUnwrap(CGContext(consumer: recorder, mediaBox: &page, nil))
        for index in 0..<pages {
            canvas.beginPDFPage(nil)
            canvas.setFillColor(red: 0, green: 0.4, blue: 0.5, alpha: 1)
            canvas.fill(CGRect(x: 10, y: 20, width: 90 + index, height: 120))
            canvas.endPDFPage()
        }
        canvas.closePDF()
        return data as Data
    }

    func testSavingPDFKeepsCurrentPageAndClampsAfterShortening() async throws {
        let root = try directory()
        let url = root.appendingPathComponent("pages.pdf")
        try samplePDF(pages: 15).write(to: url)
        let view = FilePreview(file: PreviewFile(url: url), cwd: root.path)
            .environment(DesktopPreferences(directory: root))
        let window = window(view, size: CGSize(width: 550, height: 415))
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        func reader(_ count: Int) async throws -> PDFView {
            let deadline = ContinuousClock.now + .seconds(4)
            repeat {
                try await settle(window, 0.07)
                if let pdf = descendants(of: host).compactMap({ $0 as? PDFView }).first,
                   pdf.document?.pageCount == count { return pdf }
            } while ContinuousClock.now < deadline
            throw DesktopError("PDF did not load \(count) pages.")
        }
        let initial = try await reader(15)
        let page = try XCTUnwrap(initial.document?.page(at: 8))
        initial.autoScales = false
        initial.scaleFactor = 1.25
        initial.go(to: page)
        try await settle(window)
        XCTAssertEqual(initial.currentPage, page)
        for count in [14, 4] {
            try samplePDF(pages: count).write(to: url, options: .atomic)
            let pdf = try await reader(count)
            let current = try XCTUnwrap(pdf.currentPage)
            XCTAssertEqual(pdf.document?.index(for: current), min(8, count - 1))
            XCTAssertEqual(pdf.scaleFactor, 1.25, accuracy: 0.02)
            XCTAssertFalse(pdf.autoScales)
        }
    }

    func testPreviewChoosesQuickLookForAudioAcceptedByComposer() async throws {
        let root = try directory()
        let url = root.appendingPathComponent("recording.m4a")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_410))
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData?[0].initialize(repeating: 0, count: Int(buffer.frameLength))
        try autoreleasepool {
            let audio = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1
            ])
            try audio.write(from: buffer)
        }
        XCTAssertNotNil(ComposerAttachment(url: url))
        let view = FilePreview(file: PreviewFile(url: url), cwd: root.path)
            .environment(DesktopPreferences(directory: root))
        let window = window(view)
        defer { window.orderOut(nil) }
        try await settle(window, 0.35)
        let host = try XCTUnwrap(window.contentView)
        let preview = try XCTUnwrap(descendants(of: host).compactMap { $0 as? QLPreviewView }.first)
        XCTAssertEqual(preview.previewItem?.previewItemURL, url)
        XCTAssertFalse(preview.autostarts)
    }
}

extension FilePreviewTests {
    func testPreviewClassificationKeepsSourceCodeSearchable() {
        for name in ["script.ts", "script.mts", "component.tsx", "audio.txt", "lines.csv", "Readme.md"] {
            XCTAssertEqual(PreviewFile.Kind(url: URL(fileURLWithPath: "/" + name, isDirectory: false)), .text, name)
        }
        for ext in ["WEBM", "mp4", "wav", "m4a", "mp3", "ogg", "aiff", "flac", "m4v", "DOCX", "odt"] {
            let file = URL(fileURLWithPath: "/File.\(ext)", isDirectory: false)
            XCTAssertEqual(PreviewFile.Kind(url: file), .quickLook, ext)
        }
        XCTAssertEqual(PreviewFile.Kind(url: URL(fileURLWithPath: "/Folder.mov", isDirectory: true)), .directory)
    }
}

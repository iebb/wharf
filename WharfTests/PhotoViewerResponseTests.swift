import Foundation
import Testing
import UIKit
@testable import Wharf

@MainActor
struct PhotoViewerResponseTests {
    @Test func streamFailuresBeatBodyContentsAndDoNotPoisonTheNextDecode() throws {
        let url = try #require(URL(string: "https://fixture.invalid/private-path/image"))
        func response(_ code: Int) throws -> HTTPURLResponse {
            try #require(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil))
        }
        let text = Data("private-body".utf8)
        let size = CGSize(width: 4, height: 2)
        let png = UIGraphicsImageRenderer(size: size).pngData { context in
            UIColor.blue.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        for code in [403, 500, 502] {
            let failure = try response(code)
            #expect(throws: ImagePageFailure.read) { try ImageDecoding.page(text, response: failure) }
            #expect(throws: ImagePageFailure.read) { try ImageDecoding.page(png, response: failure) }
        }
        let success = try response(200)
        #expect(throws: ImagePageFailure.decode) { try ImageDecoding.page(text, response: success) }
        #expect(ImagePageFailure.read.message == PlaybackText.readMessage(code: "other"))
        #expect(ImagePageFailure.read.message != ImagePageFailure.decode.message)
        for message in [ImagePageFailure.read.message, ImagePageFailure.decode.message] {
            #expect(!message.contains("private-") && !message.contains("fixture.invalid"))
        }
        let retried = try ImageDecoding.page(png, response: success)
        #expect(retried.cgImage != nil)
        let local = try ImageDecoding.page(png, response: nil)
        #expect(local.cgImage != nil)
    }
}

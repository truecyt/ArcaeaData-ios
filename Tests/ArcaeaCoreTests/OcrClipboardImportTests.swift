@testable import ArcaeaData
import ArcaeaCore
import Combine
import Foundation
import UIKit
import UniformTypeIdentifiers
import XCTest

@MainActor
final class OcrClipboardImportTests: XCTestCase {
    func testImportsImageAfterTextAndUsesFirstImage() async throws {
        let imagePasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: imagePasteboard.name) }
        imagePasteboard.images = [image(width: 40, height: 20), image(width: 16, height: 8)]
        let imported = try await importClipboard(
            items: [[UTType.utf8PlainText.identifier: "#arcaea"]] + imagePasteboard.items
        )

        XCTAssertEqual(imported.pixelWidth, 40)
        XCTAssertEqual(imported.pixelHeight, 20)
    }

    func testImportsEncodedPNGAfterText() async throws {
        let data = try XCTUnwrap(image(width: 30, height: 50).pngData())
        let imported = try await importClipboard(items: [
            [UTType.utf8PlainText.identifier: "#arcaea"],
            [UTType.png.identifier: data]
        ])

        XCTAssertEqual(imported.pixelWidth, 30)
        XCTAssertEqual(imported.pixelHeight, 50)
    }

    func testTextOnlyClipboardExplainsHowToCopyAnImage() async throws {
        let coordinator = try await makeCoordinator()
        let previousItems = UIPasteboard.general.items
        defer {
            coordinator.finish()
            UIPasteboard.general.items = previousItems
        }
        UIPasteboard.general.items = [[UTType.utf8PlainText.identifier: "#arcaea"]]

        coordinator.importClipboard()

        XCTAssertFalse(coordinator.isImporting)
        XCTAssertNil(coordinator.imported)
        let notice = try XCTUnwrap(coordinator.notice)
        XCTAssertTrue(notice.contains("文字"))
        XCTAssertTrue(notice.contains("复制"))
        XCTAssertTrue(notice.contains("相册"))
    }

    private func importClipboard(items: [[String: Any]]) async throws -> OcrImportedImage {
        let coordinator = try await makeCoordinator()
        let previousItems = UIPasteboard.general.items
        defer {
            if let file = coordinator.imported?.fileURL {
                try? FileManager.default.removeItem(at: file)
            }
            coordinator.finish()
            UIPasteboard.general.items = previousItems
        }
        UIPasteboard.general.items = items
        coordinator.importClipboard()

        XCTAssertTrue(coordinator.isImporting, coordinator.notice ?? "Image import did not start")
        guard coordinator.isImporting else {
            return try XCTUnwrap(coordinator.imported)
        }
        let prepared = expectation(description: "Clipboard image reaches the OCR editor")
        let subscription = coordinator.$imported.compactMap { $0 }.first().sink { _ in
            prepared.fulfill()
        }
        defer { subscription.cancel() }
        await fulfillment(of: [prepared], timeout: 5)
        XCTAssertNil(coordinator.notice)
        return try XCTUnwrap(coordinator.imported)
    }

    private func makeCoordinator() async throws -> OcrFlowCoordinator {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ClipboardOfflineCatalogProtocol.self]
        let store = AppStore(
            catalogRepository: CatalogRepository(
                baselineDatabaseURL: directory.appendingPathComponent("catalog.db"), syncRoot: directory
            ),
            scoresDatabaseURL: directory.appendingPathComponent("scores.db"),
            catalogSync: CatalogSync(syncRoot: directory, sessionConfiguration: configuration)
        )
        await store.load()
        await store.catalogCheckTask?.value
        XCTAssertEqual(store.catalogState, .ready)
        XCTAssertEqual(store.scoresState, .ready)
        let coordinator = OcrFlowCoordinator(store: store)
        coordinator.beginImport()
        XCTAssertTrue(coordinator.isPresented)
        return coordinator
    }

    private func image(width: CGFloat, height: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }
}

private final class ClipboardOfflineCatalogProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

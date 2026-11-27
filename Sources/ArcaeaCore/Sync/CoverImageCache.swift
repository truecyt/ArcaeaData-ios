import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public actor CoverImageCache {
    private let cacheDirectory: URL
    private let session: URLSession
    private let redirectPolicy = NoRedirects()
    private let memory = NSCache<NSString, CGImage>()
    private var inFlight: [String: Task<CGImage?, Never>] = [:]

    public init(cacheDirectory: URL, session: URLSession) {
        self.cacheDirectory = cacheDirectory
        self.session = session
        memory.countLimit = 128
    }

    public func cachedCGImage(for urlString: String) -> CGImage? {
        let key = urlString as NSString
        if let image = memory.object(forKey: key) { return image }
        guard let data = try? Data(contentsOf: diskFileURL(for: urlString)),
              let image = Self.decode(data) else { return nil }

        memory.setObject(image, forKey: key)
        return image
    }

    public func loadCGImage(for urlString: String) async -> CGImage? {
        guard let url = URL(string: urlString), Self.isProductionURL(url), !Task.isCancelled else { return nil }
        if let task = inFlight[urlString] { return await task.value }
        if let image = cachedCGImage(for: urlString) { return image }

        let task = Task { await download(url, cacheKey: urlString) }
        inFlight[urlString] = task
        defer { inFlight[urlString] = nil }
        return await task.value
    }

    public func diskFileURL(for urlString: String) -> URL {
        let digest = SHA256.hash(data: Data(urlString.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined() + ".webp"
        return cacheDirectory.appendingPathComponent(name, isDirectory: false)
    }

    private func download(_ url: URL, cacheKey: String) async -> CGImage? {
        // Background sessions automatically follow redirects and cannot enforce this policy.
        guard session.configuration.identifier == nil else { return nil }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        guard let (data, response) = try? await session.data(for: request, delegate: redirectPolicy),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let responseURL = http.url, Self.isProductionURL(responseURL),
              let image = Self.decode(data) else { return nil }

        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try? FilePaths.excludeFromBackup(cacheDirectory)
            try data.write(to: diskFileURL(for: cacheKey), options: .atomic)
        } catch {
            // A disk failure still allows this response to serve the current session.
        }
        memory.setObject(image, forKey: cacheKey as NSString)
        return image
    }

    private static func isProductionURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.lowercased() == "covers.truecyt.top"
            && (url.port == nil || url.port == 443) && url.user == nil && url.password == nil
    }

    private static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source), type as String == UTType.webP.identifier,
              CGImageSourceGetStatus(source) == .statusComplete else { return nil }
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        return image
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}

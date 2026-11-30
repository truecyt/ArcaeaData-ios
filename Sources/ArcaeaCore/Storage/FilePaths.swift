import Foundation

public enum FilePaths {
    private static var applicationSupport: URL {
        URL.applicationSupportDirectory
    }

    private static var caches: URL {
        URL.cachesDirectory
    }

    public static var catalogBaselineDB: URL {
        applicationSupport.appendingPathComponent("catalog", isDirectory: true)
            .appendingPathComponent("catalog-v2.db", isDirectory: false)
    }

    public static var catalogSyncRoot: URL {
        applicationSupport.appendingPathComponent("catalog-sync", isDirectory: true)
    }

    public static var scoresDB: URL {
        applicationSupport.appendingPathComponent("scores.db", isDirectory: false)
    }

    public static var coversCacheDir: URL {
        caches.appendingPathComponent("covers", isDirectory: true)
    }

    public static var best50CacheDir: URL {
        caches.appendingPathComponent("best50", isDirectory: true)
    }

    public static var ocrImportsCacheDir: URL {
        caches.appendingPathComponent("ocr-imports", isDirectory: true)
    }

    public static var ocrBatchesRoot: URL {
        applicationSupport.appendingPathComponent("ocr-batches", isDirectory: true)
    }

    public static func excludeFromBackup(_ url: URL) throws {
        var location = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try location.setResourceValues(values)
    }
}

import CryptoKit
import Foundation

public enum OcrScriptSafety {
    public static let originalSHA256 = "9fd4e29df910c9af364ab2202e1beb1b4f66fe272ffe5d409238d8dc2e7ae3ce"
    static let cropAnchor = "l=r/Math.max(1,o),u=Math.max(1,Math.round(a*l)),i=Math.max(1,Math.round(r))"
    static let recognitionHelper = """
    async function arcaeaBoundedRecognize(invoke, terminate, timeoutMs = 20000) {
      let timer;
      try {
        return await Promise.race([
          Promise.resolve().then(invoke),
          new Promise((_, reject) => {
            timer = setTimeout(() => {
              reject(new Error('OCR 识别超时，请调整框位后重试。'));
            }, timeoutMs);
          }),
        ]);
      } catch (error) {
        Promise.resolve().then(terminate).catch(() => {});
        throw error;
      } finally {
        if (timer !== undefined) clearTimeout(timer);
      }
    }
    """

    public enum Failure: Error {
        case unrecognizedAsset
        case invalidAnchors
    }

    public static func protect(_ original: Data) throws -> Data {
        let digest = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        guard digest == originalSHA256, let source = String(data: original, encoding: .utf8) else {
            throw Failure.unrecognizedAsset
        }
        return Data(try transformVerifiedSource(source).utf8)
    }

    static func transformVerifiedSource(_ source: String) throws -> String {
        let replacements = [
            (cropAnchor, "l=Math.min(r/Math.max(1,o),1280/Math.max(1,a)),u=Math.max(1,Math.round(a*l)),i=Math.max(1,Math.round(o*l))"),
            ("recognize:_,detect:F", "recognize:(...args)=>arcaeaBoundedRecognize(()=>_(...args),$),detect:F")
        ]
        guard source.hasPrefix("(()=>{"), !source.contains("arcaeaBoundedRecognize"),
              replacements.allSatisfy({ source.components(separatedBy: $0.0).count == 2 }) else {
            throw Failure.invalidAnchors
        }
        var protected = source
        for (anchor, replacement) in replacements {
            protected = protected.replacingOccurrences(of: anchor, with: replacement)
        }
        protected.insert(contentsOf: recognitionHelper, at: protected.index(protected.startIndex, offsetBy: 6))
        return protected
    }
}

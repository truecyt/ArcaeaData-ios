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

    static let observationsHelper = """
    function arcaeaRegionEvidence(result, scores, fars, losts, clear, ambiguous) {
      const flags = [];
      const notes = result.chart?.notes;
      let solutions = 0;
      if (scores.length * fars.length * losts.length > 4096) ambiguous = true;
      if (notes && !ambiguous) {
        scan: for (const score of scores) for (const far of fars) for (const lost of losts) {
          if (be({notes, score, far, lost}).valid && ++solutions > 1) break scan;
        }
      }
      if (ambiguous || solutions > 1) flags.push('ambiguous');
      return {reviewFlags: flags, clear, far: fars.includes(result.far) ? result.far : null,
              lost: losts.includes(result.lost) ? result.lost : null};
    }
    function arcaeaAutomaticEvidence(result, chart) {
      const labels = result.ocrLabels;
      const rows = [...result.judgmentCandidates, ...(result.ocrRows || [])];
      const flags = [];
      const pairs = new Set();
      for (const row of rows) {
        if (chart && be({notes:chart.notes, score:result.score, far:row.far, lost:row.lost}).valid) {
          pairs.add(row.far + '/' + row.lost);
        }
      }
      if (pairs.size > 1) flags.push('ambiguous');
      for (const field of ['far','lost','pure','shinyPure','smallPure']) {
        if (labels[field] != null && result[field] != null && labels[field] !== result[field]) flags.push(field);
      }
      if (rows.some(row => row.far === result.far && row.lost === result.lost && row.pure >= 0 &&
          row.pure != null && result.pure != null && row.pure !== result.pure)) flags.push('pure');
      const observed = field => labels[field] === result[field] || rows.some(row => row[field] === result[field]);
      return {reviewFlags: flags, clear:result.ocrClear, far:observed('far') ? result.far : null,
              lost:observed('lost') ? result.lost : null};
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
            ("recognize:_,detect:F", "recognize:(...args)=>arcaeaBoundedRecognize(()=>_(...args),$),detect:F"),
            ("return z.debugLog=Bt(", "return Object.assign(z,arcaeaRegionEvidence(z,E,m,y,b(_,O),I.ambiguousPairs?.length>1)),z.debugLog=Bt("),
            ("return b?{...e,...b,smallPure:", "return b?{...e,...b,ocrRows:h.flat().map(([pure,far,lost])=>({pure,far,lost})),smallPure:"),
            ("F.__debugLog=Dt(", "F.ocrClear=je(_,R),F.ocrLabels=Or(_),F.__debugLog=Dt("),
            ("debugLog:n.__debugLog??\"\"", "debugLog:n.__debugLog??\"\",...arcaeaAutomaticEvidence(n,s?.chart)")
        ]
        guard source.hasPrefix("(()=>{"), !source.contains("arcaeaBoundedRecognize"),
              replacements.allSatisfy({ source.components(separatedBy: $0.0).count == 2 }) else {
            throw Failure.invalidAnchors
        }
        var protected = source
        for (anchor, replacement) in replacements {
            protected = protected.replacingOccurrences(of: anchor, with: replacement)
        }
        protected.insert(contentsOf: recognitionHelper + "\n" + observationsHelper, at: protected.index(protected.startIndex, offsetBy: 6))
        return protected
    }
}

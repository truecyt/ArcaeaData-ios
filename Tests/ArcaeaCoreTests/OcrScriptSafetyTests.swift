import Foundation
import JavaScriptCore
import XCTest
@testable import ArcaeaCore

final class OcrScriptSafetyTests: XCTestCase {
    func testRejectsChangedBundleAndAnchorMismatch() throws {
        let bytes = try scriptBytes()
        XCTAssertThrowsError(try OcrScriptSafety.protect(bytes + Data([32])))
        let original = String(decoding: bytes, as: UTF8.self)
        XCTAssertThrowsError(try OcrScriptSafety.transformVerifiedSource(original.replacingOccurrences(
            of: "recognize:_,detect:F", with: "recognize:_,detect:OTHER"
        )))
        XCTAssertThrowsError(try OcrScriptSafety.transformVerifiedSource(original + OcrScriptSafety.cropAnchor))
        XCTAssertEqual(try scriptBytes(), bytes)
    }

    func testActualTransformedCropBoundsWidthAndPreservesFullSourceRectangle() throws {
        let protected = String(decoding: try OcrScriptSafety.protect(scriptBytes()), as: UTF8.self)
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, exception in XCTFail(exception?.toString() ?? "JavaScript failure") }
        context.evaluateScript("""
        var drawArgs;
        var document = {createElement: () => ({width:0,height:0,getContext: () => ({drawImage:(...args)=>{drawArgs=args.slice(1)}})})};
        """)
        let start = try XCTUnwrap(protected.range(of: "function fe("))
        let tail = protected[start.lowerBound...]
        let end = try XCTUnwrap(tail.range(of: "function ", range: tail.index(after: tail.startIndex)..<tail.endIndex))
        context.evaluateScript(String(tail[..<end.lowerBound]))
        for fixture in [(10_000, 1, 120, 1280, 1), (1000, 1000, 120, 120, 120), (1, 10_000, 120, 1, 120)] {
            context.evaluateScript("var crop=fe({width:\(fixture.0),height:\(fixture.1)},{x:0,y:0,w:\(fixture.0),h:\(fixture.1)},\(fixture.2))")
            XCTAssertEqual(context.evaluateScript("crop.width")?.toInt32(), Int32(fixture.3))
            XCTAssertEqual(context.evaluateScript("crop.height")?.toInt32(), Int32(fixture.4))
            XCTAssertEqual(context.evaluateScript("drawArgs[2]")?.toInt32(), Int32(fixture.0))
            XCTAssertEqual(context.evaluateScript("drawArgs[3]")?.toInt32(), Int32(fixture.1))
        }
        context.evaluateScript("var crop=fe({width:100,height:100},{x:0,y:0,w:0,h:0},120)")
        XCTAssertGreaterThan(context.evaluateScript("crop.width")?.toInt32() ?? 0, 0)
    }

    func testActualTimeoutHelperTerminatesAndNextWorkerCanRecognize() throws {
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, exception in XCTFail(exception?.toString() ?? "JavaScript failure") }
        context.evaluateScript("""
        var scheduled=[],cleared=[],terminated=0,outcome='';
        function setTimeout(fn,ms){scheduled.push({fn,ms});return scheduled.length;}
        function clearTimeout(id){cleared.push(id);}
        \(OcrScriptSafety.recognitionHelper)
        arcaeaBoundedRecognize(()=>new Promise(()=>{}),()=>{terminated++},1).catch(()=>{outcome='timedout'});
        """)
        context.evaluateScript("scheduled[0].fn()")
        context.evaluateScript("void 0")
        XCTAssertEqual(context.evaluateScript("terminated")?.toInt32(), 1)
        XCTAssertEqual(context.evaluateScript("outcome")?.toString(), "timedout")
        context.evaluateScript("arcaeaBoundedRecognize(()=>Promise.resolve(42),()=>{terminated++}).then(value=>{outcome=String(value)})")
        context.evaluateScript("void 0")
        XCTAssertEqual(context.evaluateScript("outcome")?.toString(), "42")
        XCTAssertEqual(context.evaluateScript("scheduled[1].ms")?.toInt32(), 20_000)
        XCTAssertEqual(context.evaluateScript("terminated")?.toInt32(), 1)
    }

    func testActualFactoryWrapperRejectsCancelledWorkerAndFreshWorkerRecovers() throws {
        let source = String(decoding: try OcrScriptSafety.protect(scriptBytes()), as: UTF8.self)
        let start = try XCTUnwrap(source.range(of: "recognize:(...args)=>"))
        let tail = source[start.lowerBound...]
        let end = try XCTUnwrap(tail.range(of: ",detect:F"))
        let wrapper = String(tail[..<end.lowerBound])
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, exception in XCTFail(exception?.toString() ?? "JavaScript failure") }
        context.evaluateScript("""
        var cleared=[],terminated=0,outcome='';
        function setTimeout(fn,ms){return 1;}
        function clearTimeout(id){cleared.push(id);}
        \(OcrScriptSafety.recognitionHelper)
        var _=()=>Promise.reject(new Error('cancelled'));
        var $=()=>{terminated++};
        var worker={\(wrapper)};
        worker.recognize('image').catch(error=>{outcome=error.message});
        """)
        context.evaluateScript("void 0")
        XCTAssertEqual(context.evaluateScript("outcome")?.toString(), "cancelled")
        XCTAssertEqual(context.evaluateScript("terminated")?.toInt32(), 1)
        context.evaluateScript("_=()=>Promise.resolve('recovered');worker.recognize('next').then(value=>{outcome=value})")
        context.evaluateScript("void 0")
        XCTAssertEqual(context.evaluateScript("outcome")?.toString(), "recovered")
        XCTAssertEqual(context.evaluateScript("cleared.length")?.toInt32(), 2)
    }

    private func scriptBytes() throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle.main.url(forResource: "recognize.js", withExtension: nil, subdirectory: "OCR")))
    }
}

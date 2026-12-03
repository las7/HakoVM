import Foundation
import Testing
@testable import HakoCore

@Suite struct TtyControlTests {
    @Test func parsesEachKind() {
        #expect(TtyControl.parse(#"{"stdin":"aGk="}"#) == .stdin(Data("hi".utf8)))
        #expect(TtyControl.parse(#"{"eof":true}"#) == .eof)
        #expect(TtyControl.parse(#"{"resize":[120,40]}"#) == .resize(cols: 120, rows: 40))
        #expect(TtyControl.parse(#"{"resize":[1,65535]}"#) == .resize(cols: 1, rows: 65535))
        #expect(TtyControl.parse(#"{"resize":[80.0,24]}"#) == .resize(cols: 80, rows: 24))
    }

    @Test func acceptsTheLargestStdinChunk() {
        let d = Data(repeating: 0x41, count: TtyControl.maxStdinBytes)
        #expect(TtyControl.parse(#"{"stdin":"\#(d.base64EncodedString())"}"#) == .stdin(d))
    }

    @Test func rejectsHostileLines() {
        let oversized = Data(repeating: 0x41, count: TtyControl.maxStdinBytes + 1).base64EncodedString()
        let bad = [
            "", "not json", "[]", "null", "{}", #""stdin""#,
            #"{"stdin":"aGk=","eof":true}"#,
            #"{"unknown":1}"#,
            #"{"stdin":5}"#, #"{"stdin":null}"#, #"{"stdin":""}"#, #"{"stdin":"!!not base64!!"}"#, #"{"stdin":["aGk="]}"#,
            #"{"stdin":"\#(oversized)"}"#,
            #"{"eof":false}"#, #"{"eof":1}"#, #"{"eof":"true"}"#,
            #"{"resize":[0,24]}"#, #"{"resize":[80,0]}"#, #"{"resize":[-1,24]}"#,
            #"{"resize":[65536,24]}"#, #"{"resize":[80,1e300]}"#, #"{"resize":[80.5,24]}"#,
            #"{"resize":[true,24]}"#, #"{"resize":["80","24"]}"#, #"{"resize":[80]}"#, #"{"resize":[80,24,1]}"#,
            #"{"resize":{"cols":80,"rows":24}}"#, #"{"resize":null}"#,
        ]
        for line in bad { #expect(TtyControl.parse(line) == nil, "\(line.prefix(60))") }
    }
}

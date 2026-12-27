import LustreCore
import Testing

@Suite struct PackedJavaScriptDecoderTests {
    private func packed(_ arguments: String) -> String {
        "eval(function(p,a,c,k,e,d){return p}(\(arguments).split('|')))"
    }

    @Test(arguments: ["36", "'36'", "\"36\""]) func `the radix may be quoted`(radix: String) {
        #expect(PackedJavaScriptDecoder.decodeFirst(in: packed("'0(1)',\(radix),2,'play|now'")) == "play(now)")
    }

    @Test func `escapes are read once from left to right`() {
        #expect(PackedJavaScriptDecoder.decodeFirst(in: packed(#"'0(\'1\') \\n \/',36,2,'play|now'"#)) == #"play('now') \n /"#)
    }

    @Test func `identifiers with underscores are whole words`() {
        #expect(PackedJavaScriptDecoder.decodeFirst(in: packed("'0_1 1',36,2,'play|now'")) == "0_1 now")
    }
}

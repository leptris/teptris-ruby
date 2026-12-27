require_relative "spec_helper"

RSpec.describe "source-map spans and multi-error diagnostics" do
  describe "source map (issue #250)" do
    let(:src) do
      "# head\n" \
        "title = \"demo\" # inline\n" \
        "\n" \
        "[owner]\n" \
        "name = 'x'\n"
    end

    it "exposes byte-exact statement spans on a load_doc document" do
      doc = Teptris::TOML.load_doc(src)
      spans = doc.sourcemap
      expect(spans.map(&:kind))
        .to eq(%i[comment keyvalue comment table keyvalue])
      expect(src.byteslice(spans[0].start, spans[0].end - spans[0].start))
        .to eq("# head")
      expect(spans[1].key).to eq("title")
      expect(src.byteslice(spans[1].value_start,
                           spans[1].value_end - spans[1].value_start))
        .to eq("\"demo\"")
      expect(spans[1].line).to eq(2)
      expect(spans[1].column).to eq(1)
      expect(spans[1].keyvalue?).to be(true)
      expect(spans[2].kind).to eq(:comment)
      expect(spans[2].key).to be_nil
      expect(spans[3].kind).to eq(:table)
      expect(spans[3].key).to eq("owner")
      expect(spans[4].line).to eq(5)
    end

    it "resolves a dotted path to its value bytes" do
      doc = Teptris::TOML.load_doc(src)
      range = doc.span("owner.name")
      expect(src.byteslice(range[0], range[1] - range[0])).to eq("'x'")
      expect(doc.span("missing")).to be_nil
    end
  end

  describe "multi-error diagnostics (issue #249)" do
    it "returns every confirmed error in source order" do
      bad = "a = 1\nb =\nc = 2\nd = @\n"
      diags = Teptris::TOML.validate(bad)
      expect(diags.length).to eq(2)
      expect(diags.map(&:line)).to eq([2, 4])
      expect(diags[0]).to be_a(Teptris::Diagnostic)
      expect(diags[0].message).to be_a(String)
      expect(diags[0].span.length).to eq(2)
    end

    it "returns an empty array for a valid document" do
      expect(Teptris::TOML.validate("a = 1\n[t]\nb = 2\n")).to eq([])
    end

    it "keeps load raising the first error" do
      expect { Teptris::TOML.load("a = 1\nb =\n") }
        .to raise_error(Teptris::ParseError)
    end
  end
end

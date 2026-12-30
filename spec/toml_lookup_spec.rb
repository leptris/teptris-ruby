# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe "engine path lookup and Doc#get (teptris-ruby#247, teptris#259)" do
  let(:src) do
    <<~TOML
      title = "demo"
      "quoted.key" = 1
      'lit.key' = 2
      "esc\tape" = 3
      "uni\u00e9" = 4
      "a.b".c = 8
      "" = 5

      [owner]
      name = "x"
      plain = [10, 20, 30]
      nested = { k = 1, arr = [4, 5] }

      [owner.sub]
      deep = 7

      [tables]
      0 = "zero"
      -1 = "neg"

      [[items]]
      sku = "A"
      tags = ["x", "y"]
      meta = { weight = 1 }

      [[items]]
      sku = "B"
      tags = ["z"]
      meta = { weight = 2 }
    TOML
  end

  describe "Doc#get" do
    it "materializes tables, arrays and scalars exactly as TOML.load does" do
      doc = Teptris::TOML.load_doc(src)
      loaded = Teptris::TOML.load(src)
      expect(doc.get("owner")).to eq(loaded["owner"])
      expect(doc.get("items")).to eq(loaded["items"])
      expect(doc.get("title")).to eq("demo")
      expect(doc.get("owner.plain")).to eq([10, 20, 30])
      expect(doc.get("owner.plain.1")).to eq(20)
      expect(doc.get("owner.nested")).to eq("k" => 1, "arr" => [4, 5])
      expect(doc.get("owner.nested.arr.1")).to eq(5)
      expect(doc.get("owner.sub.deep")).to eq(7)
      expect(doc.get("items.1.sku")).to eq("B")
      expect(doc.get("items.0.tags.0")).to eq("x")
      expect(doc.get("items.1.meta.weight")).to eq(2)
    end

    it "materializes datetimes with the TOML.load contract" do
      src = "when = 1979-05-27T07:32:00Z\n" \
            "local = 1979-05-27T07:32:00\n" \
            "day = 1979-05-27\n" \
            "time = 07:32:00\n" \
            "flag = true\n" \
            "pi = 3.5\n"
      doc = Teptris::TOML.load_doc(src)
      loaded = Teptris::TOML.load(src)
      %w[when local day time flag pi].each do |key|
        expect(doc.get(key)).to eq(loaded[key])
      end
      expect(doc.get("when")).to be_a(Time)
      expect(doc.get("day")).to eq(Date.new(1979, 5, 27))
      expect(doc.get("time")).to eq("07:32:00")
    end

    it "decodes quoted, literal and escaped key components" do
      doc = Teptris::TOML.load_doc(src)
      expect(doc.get("\"quoted.key\"")).to eq(1)
      expect(doc.get("'lit.key'")).to eq(2)
      expect(doc.get("\"esc\\tape\"")).to eq(3)
      expect(doc.get("\"uni\\u00e9\"")).to eq(4)
      expect(doc.get("\"a.b\".c")).to eq(8)
      expect(doc.get("''")).to eq(5)
    end

    it "resolves kind-driven: keys on tables, decimal indices on arrays" do
      doc = Teptris::TOML.load_doc(src)
      # on a table a digit component is a key, not an index
      expect(doc.get("tables.0")).to eq("zero")
      expect(doc.get("tables.-1")).to eq("neg")
      # a quoted component is always a key, so it does not index an array
      expect(doc.get("owner.plain.\"0\"")).to be_nil
      # a non-digit key into an array, an out-of-range index, a scalar
      expect(doc.get("owner.plain.x")).to be_nil
      expect(doc.get("owner.plain.3")).to be_nil
      expect(doc.get("owner.name.x")).to be_nil
    end

    it "ignores whitespace around components and dots" do
      doc = Teptris::TOML.load_doc(src)
      expect(doc.get(" owner . plain . 1 ")).to eq(20)
      expect(doc.get("items.1 . sku")).to eq("B")
    end

    it "treats the empty path as the document root" do
      doc = Teptris::TOML.load_doc(src)
      loaded = Teptris::TOML.load(src)
      expect(doc.get("")).to eq(loaded)
      expect(doc.get("   ")).to eq(loaded)
    end

    it "returns nil when the path does not resolve" do
      doc = Teptris::TOML.load_doc(src)
      expect(doc.get("missing")).to be_nil
      expect(doc.get("owner.missing")).to be_nil
      expect(doc.get("items.9.sku")).to be_nil
      expect(doc.get("title.x")).to be_nil
    end

    it "raises ArgumentError on a malformed path" do
      doc = Teptris::TOML.load_doc("a = 1\n")
      ["a..b", ".a", "a.", "\"unterminated", "a\"b\"", "a+b", "@"].each do |bad|
        expect { doc.get(bad) }.to raise_error(ArgumentError, /malformed/)
      end
    end
  end

  describe "engine lookup across the retained-document API" do
    it "accepts array indices in the mutation paths" do
      doc = Teptris::TOML.load_doc(
        "arr = [1, 2]  # keep\n" \
          "[[items]]\nsku = \"A\"\ntags = [\"x\"]\n" \
          "[[items]]\nsku = \"B\"\ntags = [\"y\", \"z\"]\n"
      )
      doc.set_value("items.1.sku", "\"C\"")
      doc.array_append("arr", "3")
      doc.array_append("items.0.tags", "\"w\"")
      doc.table_set("items.0", "price", "5")
      doc.table_remove("items.0", "sku")
      expect(doc.emit_preserving).to eq(
        "arr = [1, 2, 3]  # keep\n" \
          "[[items]]\ntags = ['x', 'w']\nprice = 5\n" \
          "[[items]]\nsku = 'C'\ntags = [\"y\", \"z\"]\n"
      )
      expect(doc.get("items.1.sku")).to eq("C")
    end

    it "resolves spans through lookup and node_span" do
      src = "# h\n" \
            "owner = { name = \"x\" }\n" \
            "plain = [10, 20]\n" \
            "[[items]]\nsku = \"A\"\n" \
            "[[items]]\nsku = \"B\"\n"
      doc = Teptris::TOML.load_doc(src)
      slice = lambda do |path|
        range = doc.span(path)
        range && src.byteslice(range[0], range[1] - range[0])
      end
      expect(slice.call("owner")).to eq("{ name = \"x\" }")
      expect(slice.call("plain")).to eq("[10, 20]")
      expect(slice.call("\"owner\".name")).to be_nil # inline table member
      expect(slice.call("items.0")).to eq("[[items]]")
      expect(slice.call("items.1.sku")).to eq("\"B\"")
      expect(slice.call("items.0.sku")).to eq("\"A\"")
      # nodes without a statement of their own
      expect(doc.span("")).to be_nil
      expect(doc.span("plain.0")).to be_nil
      expect(doc.span("items")).to be_nil
      # absent and malformed paths
      expect(doc.span("missing")).to be_nil
      expect(doc.span("a..b")).to be_nil
    end
  end
end

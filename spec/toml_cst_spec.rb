# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe "format-preserving CST edits (teptris-ruby#241, teptris#252)" do
  let(:kitchen_sink) do
    "# top comment\n" \
      "\n" \
      "title = \"demo\"   # trailing\n" \
      "  indented = 1\n" \
      "\n" \
      "# before header\n" \
      "[owner]  # header comment\n" \
      "name = 'x'\n" \
      "bio = \"\"\"\n" \
      "line one\n" \
      "\n" \
      "line two\"\"\"  # after multiline\n" \
      "[items]\n" \
      "nums = [ 1, 2, # array comment\n" \
      "  3,\n" \
      "]\n" \
      "nested = { a = 1,   b = [ 1, { c = 2 } ] }\n" \
      "[[tools]]\n" \
      "x = { k = 1 }  # inline\n" \
      "\n" \
      "[[tools]]\n" \
      "x = { k = 2 }\n" \
      "\n" \
      "# tail comment\n"
  end

  it "re-emits the original bytes when nothing was changed" do
    doc = Teptris::TOML.load_doc(kitchen_sink)
    expect(doc.emit_preserving).to eq(kitchen_sink)
    expect(doc.emit_preserving).to eq(kitchen_sink) # idempotent
    expect(Teptris::TOML.dump_preserving(doc)).to eq(kitchen_sink)
  end

  it "keeps CRLF endings and a missing final newline" do
    crlf = "# c\r\na = 1  # t\r\n\r\n[t]\r\nb = 2\r\n"
    doc = Teptris::TOML.load_doc(crlf)
    expect(doc.emit_preserving).to eq(crlf)

    no_nl = "a = 1\n[t]\nb = 2"
    expect(Teptris::TOML.load_doc(no_nl).emit_preserving).to eq(no_nl)
  end

  it "replaces a value and keeps the line's other bytes" do
    doc = Teptris::TOML.load_doc(
      "# header\nversion = \"1.2.3\"   # trailing\nport = 8080\n"
    )
    ret = doc.set_value("version", "\"2.0.0\"")
    expect(ret).to equal(doc)
    doc.set_value("port", "\"eighty\"")
    expect(doc.emit_preserving).to eq(
      "# header\nversion = '2.0.0'   # trailing\nport = 'eighty'\n"
    )
    # the DOM moved with the bytes
    expect(Teptris::TOML.load(doc.emit_preserving)["port"]).to eq("eighty")
  end

  it "replaces values inside sections and dotted keys" do
    doc = Teptris::TOML.load_doc(
      "[t]\nx = 1  # keep\n[t.sub]\ny = 'a'\n[d]\na.b = 1\n"
    )
    doc.set_value("t.x", "2")
    doc.set_value("t.sub.y", "'zz'")
    doc.set_value("d.a.b", "5")
    expect(doc.emit_preserving).to eq(
      "[t]\nx = 2  # keep\n[t.sub]\ny = 'zz'\n[d]\na.b = 5\n"
    )
  end

  it "replaces multiline strings and inline collections" do
    doc = Teptris::TOML.load_doc(
      "m = \"\"\"\nline one\nline two\n\"\"\"  # keep\nz = 9\n"
    )
    doc.set_value("m", "\"new\"")
    expect(doc.emit_preserving).to eq("m = 'new'  # keep\nz = 9\n")

    doc = Teptris::TOML.load_doc("t = {a = 1, b = \"x\"}  # c\nz = 0\n")
    doc.set_value("t", "{a = 2, b = \"y\"}")
    expect(doc.emit_preserving).to eq("t = {a = 2, b = 'y'}  # c\nz = 0\n")

    doc = Teptris::TOML.load_doc("arr = [\n  1,\n  2,\n]\nz = 0\n")
    doc.set_value("arr", "[3, 4]")
    expect(doc.emit_preserving).to eq("arr = [3, 4]\nz = 0\n")
  end

  it "re-emits an inline table wholesale when a member changes" do
    doc = Teptris::TOML.load_doc("t = { a = 1, b = 2 }  # keep\nz = 0\n")
    doc.set_value("t.a", "9")
    expect(doc.emit_preserving).to eq("t = {a = 9, b = 2}  # keep\nz = 0\n")
  end

  it "lands inserted keys after the owning table's last statement" do
    doc = Teptris::TOML.load_doc(
      "# hdr\na = 1\n\n[t]\nx = 1\n\n# between\n[u]\n\n[v]\n"
    )
    doc.table_set(nil, "b", "2")         # root: after its last own statement
    doc.table_set("t", "y", "'s'")       # [t]: after x
    doc.table_set("v", "k", "{inner = true}") # [v]: no statement — after header
    expect(doc.emit_preserving).to eq(
      "# hdr\n" \
      "a = 1\n" \
      "b = 2\n" \
      "\n" \
      "[t]\n" \
      "x = 1\n" \
      "y = 's'\n" \
      "\n" \
      "# between\n" \
      "[u]\n" \
      "\n" \
      "[v]\n" \
      "k = {inner = true}\n"
    )
  end

  it "accepts nil and the empty string as the root table" do
    doc = Teptris::TOML.load_doc("a = 1\n")
    doc.table_set(nil, "b", "2")
    doc.table_set("", "c", "3")
    doc.table_remove("", "a")
    expect(doc.emit_preserving).to eq("b = 2\nc = 3\n")
  end

  it "anchors inserted keys: header-less root, dotted prefix, quoted key" do
    doc = Teptris::TOML.load_doc("# c\n[t]\nx = 1\n")
    doc.table_set(nil, "r", "1")
    expect(doc.emit_preserving).to eq("# c\nr = 1\n[t]\nx = 1\n")

    doc = Teptris::TOML.load_doc("[d]\na.b = 1\n\n[z]\n")
    doc.table_set("d.a", "c", "2")
    expect(doc.emit_preserving).to eq("[d]\na.b = 1\na.c = 2\n\n[z]\n")

    doc = Teptris::TOML.load_doc("[t]\nx = 1\n")
    doc.table_set("t", "my key", "1")
    doc.table_set("t", "plain", "'v'")
    expect(doc.emit_preserving).to eq("[t]\nx = 1\n'my key' = 1\nplain = 'v'\n")

    doc = Teptris::TOML.load_doc("a = 1")
    doc.table_set(nil, "b", "2")
    expect(doc.emit_preserving).to eq("a = 1\nb = 2\n")

    doc = Teptris::TOML.load_doc("a = 1\r\n[t]\r\n")
    doc.table_set(nil, "b", "2")
    doc.table_set("t", "k", "3")
    expect(doc.emit_preserving).to eq("a = 1\r\nb = 2\r\n[t]\r\nk = 3\r\n")
  end

  it "replaces through the table setter when the key exists" do
    doc = Teptris::TOML.load_doc("a = 1  # c\n")
    doc.table_set(nil, "a", "2")
    expect(doc.emit_preserving).to eq("a = 2  # c\n")
  end

  it "drops exactly the removed key's line" do
    doc = Teptris::TOML.load_doc("# before\na = 1  # trailing\n\nb = 2\nc = 3\n")
    ret = doc.table_remove(nil, "b")
    expect(ret).to equal(doc)
    expect(doc.emit_preserving).to eq("# before\na = 1  # trailing\n\nc = 3\n")

    # an inline member: the whole value re-emits
    doc = Teptris::TOML.load_doc("t = { a = 1, b = 2 }\nz = 0\n")
    doc.table_remove("t", "a")
    expect(doc.emit_preserving).to eq("t = {b = 2}\nz = 0\n")

    # a dotted key line
    doc = Teptris::TOML.load_doc("[d]\na.b = 1\nz = 0\n")
    doc.table_remove("d.a", "b")
    expect(doc.emit_preserving).to eq("[d]\nz = 0\n")

    # removing the last statement then inserting: the new line takes its place
    doc = Teptris::TOML.load_doc("a = 1\nb = 2\n")
    doc.table_remove(nil, "b")
    doc.table_set(nil, "c", "3")
    expect(doc.emit_preserving).to eq("a = 1\nc = 3\n")
  end

  it "appends an array element" do
    doc = Teptris::TOML.load_doc("arr = [1, 2]  # keep\nz = 0\n")
    ret = doc.array_append("arr", "3")
    expect(ret).to equal(doc)
    expect(doc.emit_preserving).to eq("arr = [1, 2, 3]  # keep\nz = 0\n")

    # a multi-line array re-emits wholesale (its inner comments do not survive)
    doc = Teptris::TOML.load_doc("arr = [\n  1, # one\n  2,\n]\n")
    doc.array_append("arr", "'x'")
    expect(doc.emit_preserving).to eq("arr = [1, 2, 'x']\n")
  end

  it "keeps the preserved output equal to the mutated DOM" do
    doc = Teptris::TOML.load_doc(
      "# hdr\na = 1  # c\n\n[t]\nx = { k = 1 }\narr = [1, 2]\n"
    )
    doc.set_value("a", "\"s\"")
    doc.set_value("t.x.k", "9")
    doc.array_append("t.arr", "3")
    doc.table_set("t", "new", "'v'")
    preserved = doc.emit_preserving
    expect(preserved).to eq(
      "# hdr\n" \
      "a = 's'  # c\n" \
      "\n" \
      "[t]\n" \
      "x = {k = 9}\n" \
      "arr = [1, 2, 3]\n" \
      "new = 'v'\n"
    )
    # semantic identity: parse(preserved) == the canonical emit of the DOM
    expect(Teptris::TOML.load(preserved))
      .to eq(Teptris::TOML.load(Teptris::TOML.dump_doc(doc)))
    expect(doc.emit_preserving).to eq(preserved) # idempotent
  end

  describe "path syntax" do
    it "decodes quoted components (dots inside quotes do not split)" do
      doc = Teptris::TOML.load_doc(
        "\"a.b\" = 1\nplain = 2\n[\"x y\"]\nk = 3\n"
      )
      doc.set_value("\"a.b\"", "10")
      doc.set_value("\"x y\".k", "31")
      expect(doc.emit_preserving)
        .to eq("\"a.b\" = 10\nplain = 2\n[\"x y\"]\nk = 31\n")
    end

    it "decodes basic-string escapes and literal quotes in components" do
      doc = Teptris::TOML.load_doc(
        "\"tab\\tkey\" = 1\n'lit.eral' = 2\n"
      )
      doc.set_value("\"tab\\tkey\"", "10")
      doc.set_value("'lit.eral'", "20")
      expect(Teptris::TOML.load(doc.emit_preserving))
        .to eq("tab\tkey" => 10, "lit.eral" => 20)
    end

    it "rejects malformed paths" do
      doc = Teptris::TOML.load_doc("a = 1\n")
      expect { doc.set_value("\"unterminated", "1") }
        .to raise_error(Teptris::Error, /malformed key path/)
      # the empty path resolves to the root node (the engine's path
      # grammar), so the engine rejects it as a section / non-array
      expect { doc.set_value("", "1") }
        .to raise_error(Teptris::Error, /section is structure/)
      expect { doc.set_value("a..b", "1") }
        .to raise_error(Teptris::Error, /malformed key path/)
      expect { doc.array_append("", "1") }
        .to raise_error(Teptris::Error, /not an array value/)
    end
  end

  describe "rejections" do
    let(:src) { "[t]\nx = 1\narr = [1]\nitems = [{a = 1}]\n" }

    it "raises Teptris::Error on a missing path" do
      doc = Teptris::TOML.load_doc(src)
      expect { doc.set_value("t.nope", "1") }
        .to raise_error(Teptris::Error, /no such key: t\.nope/)
      expect { doc.set_value("nope.x", "1") }
        .to raise_error(Teptris::Error, /no such key: nope\.x/)
      expect { doc.set_value("t.x.y", "1") }
        .to raise_error(Teptris::Error, /no such key: t\.x\.y/)
    end

    it "rejects sections, wrong kinds and invalid value text" do
      doc = Teptris::TOML.load_doc(src)
      # sections are structure: not replaceable
      expect { doc.set_value("t", "1") }
        .to raise_error(Teptris::Error)
      # not an array
      expect { doc.array_append("t.x", "1") }
        .to raise_error(Teptris::Error)
      # an array of tables is a section, not an appended value
      expect { doc.array_append("items", "{a = 2}") }
        .to raise_error(Teptris::Error)
      # not a table
      expect { doc.table_set("t.x", "k", "1") }
        .to raise_error(Teptris::Error)
      # removing a section / an absent key
      expect { doc.table_remove(nil, "t") }
        .to raise_error(Teptris::Error)
      expect { doc.table_remove("t", "nope") }
        .to raise_error(Teptris::Error, /no such key/)
      # text that is not exactly one TOML value
      expect { doc.set_value("t.x", "1 2") }
        .to raise_error(Teptris::Error)
      expect { doc.set_value("t.x", "1 # c") }
        .to raise_error(Teptris::Error)
      expect { doc.set_value("t.x", "[1,") }
        .to raise_error(Teptris::Error)
      expect { doc.table_set("t", "k", "=") }
        .to raise_error(Teptris::Error)
    end

    it "leaves the document untouched after a rejected mutation" do
      doc = Teptris::TOML.load_doc(src)
      expect { doc.set_value("t.x", "1 2") }
        .to raise_error(Teptris::Error)
      expect { doc.table_remove("t", "nope") }
        .to raise_error(Teptris::Error)
      expect(doc.emit_preserving).to eq(src)
      expect(Teptris::TOML.load(doc.emit_preserving)["t"]["x"]).to eq(1)
    end

    it "raises when an inserted key has no statement to anchor to" do
      doc = Teptris::TOML.load_doc("[a.b]\nx = 1\n")
      doc.table_set("a", "c", "1")
      expect { doc.emit_preserving }
        .to raise_error(Teptris::Error, /emit_preserving/)
    end

    it "rejects a non-document in dump_preserving" do
      expect { Teptris::TOML.dump_preserving("not a doc") }
        .to raise_error(TypeError)
    end
  end

  describe "rename_key (teptris#260)" do
    it "renames a key in place and keeps the line's other bytes" do
      doc = Teptris::TOML.load_doc(
        "# hdr\nversion = \"1.0\"  # keep\n'q key' = [ 1,  2 ]  # arr\n" \
          "\n[t]\nx = 1\n"
      )
      ret = doc.rename_key(nil, "version", "ver")
      expect(ret).to equal(doc)
      doc.rename_key(nil, "q key", "my key")
      doc.rename_key("t", "x", "a.b")
      expect(doc.emit_preserving).to eq(
        "# hdr\nver = \"1.0\"  # keep\n'my key' = [ 1,  2 ]  # arr\n" \
          "\n[t]\n'a.b' = 1\n"
      )
      expect(Teptris::TOML.load(doc.emit_preserving))
        .to eq(Teptris::TOML.load(Teptris::TOML.dump_doc(doc)))
    end

    it "renames a dotted key component and a key inside an inline table" do
      doc = Teptris::TOML.load_doc("[d]\na.b = 1\nz = 0\n")
      doc.rename_key("d.a", "b", "c")
      expect(doc.emit_preserving).to eq("[d]\na.c = 1\nz = 0\n")

      doc = Teptris::TOML.load_doc("t = { a = 1, b = 2 }  # keep\n")
      doc.rename_key("t", "a", "x")
      expect(doc.emit_preserving).to eq("t = {x = 1, b = 2}  # keep\n")
    end

    it "renames keys of an array-of-tables element addressed by index" do
      doc = Teptris::TOML.load_doc(
        "[[items]]\nsku = \"A\"\n[[items]]\nsku = \"B\"\n"
      )
      doc.rename_key("items.1", "sku", "code")
      expect(doc.emit_preserving)
        .to eq("[[items]]\nsku = \"A\"\n[[items]]\ncode = \"B\"\n")
      expect(doc.get("items.1.code")).to eq("B")
    end

    it "decodes quoted/escaped key names and spells new keys canonically" do
      doc = Teptris::TOML.load_doc("\"tab\\tkey\" = 1\n")
      doc.rename_key(nil, "tab\tkey", "plain")
      expect(doc.emit_preserving).to eq("plain = 1\n")

      # renaming to the same decoded name keeps the original spelling
      doc = Teptris::TOML.load_doc("'keep me' = 2\n")
      doc.rename_key(nil, "keep me", "keep me")
      expect(doc.emit_preserving).to eq("'keep me' = 2\n")
    end

    it "rejects absent keys, collisions, sections and invalid new names" do
      src = "a = 1\nb = 2\n[t]\nx = 1\n"
      doc = Teptris::TOML.load_doc(src)
      expect { doc.rename_key(nil, "nope", "x") }
        .to raise_error(Teptris::Error, /no such key/)
      expect { doc.rename_key(nil, "a", "b") }
        .to raise_error(Teptris::Error)
      expect { doc.rename_key(nil, "t", "u") }.to raise_error(Teptris::Error)
      expect { doc.rename_key(nil, "a", "") }.to raise_error(Teptris::Error)
      expect { doc.rename_key(nil, "a", "bad\nname") }
        .to raise_error(Teptris::Error)
      expect { doc.rename_key("missing", "a", "b") }
        .to raise_error(Teptris::Error, /no such key/)
      expect(doc.emit_preserving).to eq(src)
    end
  end

  describe "remove_table (teptris#260)" do
    it "removes a section with its subtree and keeps surrounding comments" do
      doc = Teptris::TOML.load_doc(
        "# before\na = 1\n\n[serve]  # hdr\nport = 8080  # t\n\n" \
          "[serve.tls]\ncert = 'x'\n\n# between\n[log]\nlevel = 'info'\n"
      )
      ret = doc.remove_table("serve")
      expect(ret).to equal(doc)
      # blank lines around the removed statements stay; comments of a
      # removed header's own line go with it
      expect(doc.emit_preserving)
        .to eq("# before\na = 1\n\n\n\n# between\n[log]\nlevel = 'info'\n")
      expect(doc.get("serve")).to be_nil
      expect(Teptris::TOML.load(doc.emit_preserving))
        .to eq(Teptris::TOML.load(Teptris::TOML.dump_doc(doc)))
    end

    it "removes an array-of-tables element by index and the array by name" do
      doc = Teptris::TOML.load_doc("[[items]]\nsku = 'A'\n[[items]]\nsku = 'B'\n")
      doc.remove_table("items.0")
      expect(doc.emit_preserving).to eq("[[items]]\nsku = 'B'\n")
      expect(doc.get("items").length).to eq(1)

      doc.remove_table("items") # the array-of-tables array: every element
      expect(doc.emit_preserving).to eq("")
      expect(doc.get("items")).to be_nil
    end

    it "resolves quoted section names" do
      doc = Teptris::TOML.load_doc("[a.b]\nx = 1\n[\"c d\"]\ny = 2\n")
      doc.remove_table("'c d'")
      expect(doc.emit_preserving).to eq("[a.b]\nx = 1\n")
    end

    it "rejects the root, implicit tables, inline tables, values and absence" do
      src = "a = 1\nt = { x = 1 }\n[imp.sub]\nk = 1\n"
      doc = Teptris::TOML.load_doc(src)
      expect { doc.remove_table("") }.to raise_error(Teptris::Error)
      expect { doc.remove_table(nil) }.to raise_error(Teptris::Error)
      expect { doc.remove_table("imp") }.to raise_error(Teptris::Error)
      expect { doc.remove_table("t") }.to raise_error(Teptris::Error)
      expect { doc.remove_table("a") }.to raise_error(Teptris::Error)
      expect { doc.remove_table("missing") }
        .to raise_error(Teptris::Error, /no such key/)
      expect(doc.emit_preserving).to eq(src)
    end
  end
end

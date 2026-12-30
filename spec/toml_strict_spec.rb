require_relative "spec_helper"
require "tmpdir"

RSpec.describe "strict TOML 1.0 mode" do
  let(:ext_doc) { "s = \"\\e\"\nt = 07:32\nx = { a = 1, }\n" }

  it "default load accepts the TOML 1.1 extensions" do
    doc = Teptris::TOML.load(ext_doc)
    expect(doc["s"]).to eq("\e")
    expect(doc["t"]).to be_a(String)
    expect(doc["x"]).to eq("a" => 1)
  end

  it "load(strict: :toml_1_0) rejects them" do
    [
      "s = \"\\e\"\n",
      "s = \"\\x41\"\n",
      "t = 07:32\n",
      "x = { a = 1, }\n",
      "x = { a = 1,\n  b = 2 }\n"
    ].each do |src|
      expect { Teptris::TOML.load(src, strict: :toml_1_0) }
        .to raise_error(Teptris::ParseError)
    end
    expect(Teptris::TOML.load("a = 1\n[t]\nb = 2\n", strict: :toml_1_0))
      .to eq("a" => 1, "t" => { "b" => 2 })
  end

  it "safe_load, load_doc and load_file honor strict:" do
    expect { Teptris::TOML.safe_load("s = \"\\e\"\n", strict: :toml_1_0) }
      .to raise_error(Teptris::ParseError)
    expect(Teptris::TOML.safe_load("a = 1\n", strict: :toml_1_0))
      .to eq("a" => 1)
    expect { Teptris::TOML.load_doc("t = 07:32\n", strict: :toml_1_0) }
      .to raise_error(Teptris::ParseError)
    expect(Teptris::TOML.dump_doc(Teptris::TOML.load_doc("a = 1\n", strict: :toml_1_0)))
      .to eq("a = 1\n")
    Dir.mktmpdir do |dir|
      path = File.join(dir, "doc.toml")
      File.write(path, "s = \"\\e\"\n")
      expect { Teptris::TOML.load_file(path, strict: :toml_1_0) }
        .to raise_error(Teptris::ParseError)
      File.write(path, "a = 1\n")
      expect(Teptris::TOML.load_file(path, strict: :toml_1_0))
        .to eq("a" => 1)
    end
  end

  it "rejects an unknown strict value" do
    expect { Teptris::TOML.load("a = 1\n", strict: :bogus) }
      .to raise_error(ArgumentError)
    expect { Teptris::TOML.safe_load("a = 1\n", strict: 1) }
      .to raise_error(ArgumentError)
  end

  it "validate(strict: :toml_1_0) reports the TOML 1.1 extensions" do
    expect(Teptris::TOML.validate("a = 1\n")).to eq([])
    expect(Teptris::TOML.validate("s = \"\\e\"\n")).to eq([])
    expect(Teptris::TOML.validate("a = 1\n[t]\nb = 2\n", strict: :toml_1_0))
      .to eq([])
    diags = Teptris::TOML.validate("s = \"\\e\"\n", strict: :toml_1_0)
    expect(diags.length).to eq(1)
    expect(diags[0]).to be_a(Teptris::Diagnostic)
    expect(diags[0].line).to eq(1)
    diags = Teptris::TOML.validate("t = 07:32\nx = { a = 1, }\n",
                                   strict: :toml_1_0)
    expect(diags.map(&:line)).to eq([1, 2])
    expect { Teptris::TOML.validate("a = 1\n", strict: :bogus) }
      .to raise_error(ArgumentError)
    expect { Teptris::TOML.validate(1) }.to raise_error(ArgumentError)
  end
end

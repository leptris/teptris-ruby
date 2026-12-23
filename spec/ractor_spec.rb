require "spec_helper"
require "date"
require "yeptris/json"

# Ractor coverage across the supported Ruby lines. The Ractor API
# changed at 4.0: 3.3/3.4 expose Ractor.yield/take (and Ractor#take);
# 4.0 removes them in favour of Ractor::Port and Ractor#value. The
# helpers run a block in a non-main Ractor on either API.
#
# Transfers here are copy-only: `move: true` is a CRuby 3.3/3.4 bug
# (moving a plain Hash segfaults 3.4's GC marking and corrupts 3.3),
# not the extension; the extension's own values (Hash/Array/String/
# Time/Date) copy through the standard Ractor path.
module RactorSpecHelpers
  module_function

  def available?
    defined?(Ractor) && Ractor.respond_to?(:new)
  end

  def run(*args, &block)
    ractor = Ractor.new(*args, &block)
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  def port_api?
    available? && Ractor.const_defined?(:Port)
  end

  def take_api?
    available? && Ractor.instance_methods.include?(:take)
  end
end

RSpec.describe "Ractor", if: RactorSpecHelpers.available? do
  it "loads TOML, safe_load policies and datetime values in a non-main Ractor" do
    out = RactorSpecHelpers.run do
      doc = Teptris::TOML.load(
        "a = 1\ns = 'x'\n" \
        "o = 1979-05-27T07:32:00-07:00\n" \
        "l = 1979-05-27T08:32:00\n" \
        "d = 1979-05-27\ntm = 07:32:00\n" \
        "[tb]\narr = [1, 2]\n"
      )
      strings = Teptris::TOML.safe_load("d = 1979-05-27\n",
                                        datetime_policy: :string)
      permitted = Teptris::TOML.safe_load("d = 1979-05-27\n",
                                          permitted_classes: [Date])
      forbidden = begin
        Teptris::TOML.safe_load("o = 1979-05-27T07:32:00Z\n",
                                permitted_classes: [Date])
        nil
      rescue Teptris::Error => e
        e.message
      end
      {
        a: doc["a"], s: doc["s"], arr: doc["tb"]["arr"],
        o: doc["o"], l: doc["l"], d: doc["d"], tm: doc["tm"],
        strings: strings["d"], permitted: permitted["d"],
        forbidden: forbidden
      }
    end
    expect(out[:a]).to eq(1)
    expect(out[:s]).to eq("x")
    expect(out[:arr]).to eq([1, 2])
    expect(out[:o]).to be_a(Time)
    expect(out[:o].utc_offset).to eq(-25_200)
    expect(out[:l]).to be_a(Time)
    expect(out[:d]).to eq(Date.new(1979, 5, 27))
    expect(out[:tm]).to eq("07:32:00")
    expect(out[:strings]).to eq("1979-05-27")
    expect(out[:permitted]).to eq(Date.new(1979, 5, 27))
    expect(out[:forbidden]).to include("permitted_classes")
  end

  it "raises Teptris::ParseError with line/column/span inside a Ractor" do
    out = RactorSpecHelpers.run do
      Teptris::TOML.load("a = 1\nb = ?\n")
    rescue Teptris::ParseError => e
      [e.line, e.column, e.span]
    end
    expect(out).to eq([2, 5, [10, 10]])
  end

  it "propagates the ParseError across the Ractor boundary" do
    error = begin
      RactorSpecHelpers.run { Teptris::TOML.load("a = 1\nb = ?\n") }
      nil
    rescue Ractor::RemoteError => e
      e
    end
    expect(error).to be_a(Ractor::RemoteError)
    expect(error.cause).to be_a(Teptris::ParseError)
    expect(error.cause.line).to eq(2)
    expect(error.cause.span).to eq([10, 10])
  end

  it "dumps TOML and natural JSON inside a non-main Ractor" do
    out = RactorSpecHelpers.run do
      time = Time.at(1_700_000_000, 123_456_789, :nsec).utc
      date = Date.new(1979, 5, 27)
      toml = Teptris::TOML.dump(
        { "k" => [1, 2], "t" => { "s" => "v" },
          "time" => time, "date" => date }
      )
      json = Teptris::TOML.dump_json_natural(
        { "a" => 1, "b" => true, "s" => "x" }
      )
      [toml, json]
    end
    expect(out[0]).to eq(
      "k = [1, 2]\ntime = 2023-11-14T22:13:20.123456789Z\n" \
      "date = 1979-05-27\n[t]\ns = 'v'\n"
    )
    expect(Yeptris::JSON.load(out[1])).to eq("a" => 1, "b" => true, "s" => "x")
  end

  it "covers load_doc/dump_doc, lazy, batch and edit inside a Ractor" do
    out = RactorSpecHelpers.run do
      doc = Teptris::TOML.load_doc("x = 1\n[t]\ny = 'z'\n")
      lazy = Teptris::TOML.load_lazy("a = 1\n[t]\nb = [2, 3]\n")
      batch = Teptris::TOML.load_batch(["a = 1\n", "b = 2\n"])
      threaded = Teptris::TOML.load_batch(
        ["a = 1\n", "b = 2\n", "c = 3\n", "d = 4\n"], threads: 4
      )
      lazy_batch = Teptris::TOML.load_lazy_batch(
        ["a = 1\n", "b = 2\n"]
      ).map(&:to_h)
      {
        doc: Teptris::TOML.dump_doc(doc),
        lazy_kind: lazy.kind,
        lazy_size: lazy.size,
        lazy_get: lazy.dig("t", "b", 1).value,
        lazy_to_h: lazy.to_h,
        batch: batch,
        threaded: threaded,
        lazy_batch: lazy_batch,
        edit: Teptris::TOML.edit("a = 1\n", "a", "2")
      }
    end
    expect(out[:doc]).to eq("x = 1\n[t]\ny = 'z'\n")
    expect(out[:lazy_kind]).to eq(:table)
    expect(out[:lazy_size]).to eq(2)
    expect(out[:lazy_get]).to eq(3)
    expect(out[:lazy_to_h]).to eq("a" => 1, "t" => { "b" => [2, 3] })
    expect(out[:batch]).to eq([{ "a" => 1 }, { "b" => 2 }])
    expect(out[:threaded]).to eq(
      [{ "a" => 1 }, { "b" => 2 }, { "c" => 3 }, { "d" => 4 }]
    )
    expect(out[:lazy_batch]).to eq([{ "a" => 1 }, { "b" => 2 }])
    expect(out[:edit]).to eq("a = 2\n")
  end

  it "builds descriptors and validates schemas inside a non-main Ractor" do
    out = RactorSpecHelpers.run do
      descriptor = Teptris::Descriptor.build(
        children: [
          { name: "a", kind: :scalar },
          { name: "t", kind: :nested,
            plan: { children: [{ name: "b", kind: :collection }] } }
        ]
      )
      schema = Teptris::Schema.compile(
        '{"properties":{"a":{"type":"integer"}}}'
      )
      source = "a = 1\n[t]\nb = [2, 3]\n"
      doc = Teptris::TOML.load_doc(source)
      {
        walk: descriptor.walk(source),
        walk_doc: descriptor.walk_doc(doc),
        valid: schema.valid?("a = 1\n"),
        violations: schema.validate("a = 'x'\n").map(&:to_h),
        valid_doc: schema.valid_doc?(doc),
        version: Teptris::TOML.engine_version
      }
    end
    expected = { "a" => 1, "t" => { "b" => [2, 3] } }
    expect(out[:walk]).to eq(expected)
    expect(out[:walk_doc]).to eq(expected)
    expect(out[:valid]).to be(true)
    expected_violation = {
      path: "a", schema_path: "#/properties.a",
      message: "expected a matching type, found string"
    }
    expect(out[:violations]).to eq([expected_violation])
    expect(out[:valid_doc]).to be(true)
    expect(out[:version]).to eq(Teptris::TOML.engine_version)
  end

  it "exports a parsed graph as shareable data readable from another Ractor" do
    shared = RactorSpecHelpers.run do
      Ractor.make_shareable(
        Teptris::TOML.load("a = 1\ns = 'x'\n[t]\nlist = [1, 2]\n")
      )
    end
    expect(Ractor.shareable?(shared)).to be(true)
    readback = RactorSpecHelpers.run(shared) do |value|
      [value["a"], value["s"], value["t"]["list"]]
    end
    expect(readback).to eq([1, "x", [1, 2]])
  end

  it "runs concurrent Ractors through load/dump/batch/schema" do
    results = Array.new(4) do
      RactorSpecHelpers.run do
        schema = Teptris::Schema.compile('{"type":"object"}')
        10.times do |i|
          source = "i = #{i}\ns = 'v#{i}'\n[t]\na = [1, 2, 3]\n"
          doc = Teptris::TOML.load(source)
          raise "load mismatch" unless doc["i"] == i && doc["t"]["a"] == [1, 2, 3]

          got = Teptris::TOML.load(Teptris::TOML.dump(doc))
          raise "roundtrip mismatch" unless got == doc

          batch = Teptris::TOML.load_batch([source, source], threads: 2)
          raise "batch mismatch" unless batch.map { |h| h["i"] } == [i, i]
          raise "schema mismatch" unless schema.valid?(source)
        end
        :ok
      end
    end
    expect(results).to eq(Array.new(4, :ok))
  end

  if RactorSpecHelpers.port_api?
    it "loads through a Ractor::Port worker pool (Ruby 4.0+ API)" do
      out_port = Ractor::Port.new
      workers = 2.times.map do
        Ractor.new(out_port) do |outp|
          in_port = Ractor::Port.new
          outp << [:ready, in_port]
          loop do
            msg = in_port.receive
            break if msg == :done

            index, source = msg
            outp << [:result, index, Teptris::TOML.load(source)]
          end
        end
      end
      in_ports = workers.map do
        tag, port = out_port.receive
        expect(tag).to eq(:ready)
        port
      end
      sources = ["a = 1\n", "b = 'two'\n", "c = [3]\n", "d = {e = 4}\n"]
      sources.each_with_index do |source, i|
        in_ports[i % in_ports.size] << [i, source.dup]
      end
      results = Array.new(sources.size)
      sources.size.times do
        tag, index, value = out_port.receive
        expect(tag).to eq(:result)
        results[index] = value
      end
      in_ports.each { |port| port << :done }
      workers.each(&:join)
      expect(results).to eq(
        [{ "a" => 1 }, { "b" => "two" }, { "c" => [3] },
         { "d" => { "e" => 4 } }]
      )
    end
  end

  if RactorSpecHelpers.take_api?
    it "loads through a yield/take worker pool (Ruby 3.x API)" do
      workers = 2.times.map do
        Ractor.new do
          loop do
            msg = Ractor.receive
            break if msg == :done

            index, source = msg
            Ractor.yield [index, Teptris::TOML.load(source)]
          end
        end
      end
      sources = ["a = 1\n", "b = 'two'\n", "c = [3]\n", "d = {e = 4}\n"]
      sources.each_with_index do |source, i|
        workers[i % workers.size].send([i, source.dup])
      end
      results = Array.new(sources.size)
      sources.size.times do
        _, (index, value) = Ractor.select(*workers)
        results[index] = value
      end
      workers.each { |worker| worker.send(:done) }
      expect(results).to eq(
        [{ "a" => 1 }, { "b" => "two" }, { "c" => [3] },
         { "d" => { "e" => 4 } }]
      )
    end
  end
end

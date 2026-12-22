#!/usr/bin/env ruby
# Ractor-parallel batch loading vs the single-threaded paths.
# Reports wall time for: sequential load, C load_batch, and a Ractor
# worker pool (move-then-copy transfer) across the bench-corpus shapes.
# Run: ruby benchmark/ractor_tier.rb [corpus-dir] [docs-per-shape] [workers]
$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "teptris"
require "etc"
require "timeout"

corpus = ARGV[0] || File.expand_path("../../teptris/bench-corpus", __dir__)
per_shape = (ARGV[1] || 40).to_i
workers = (ARGV[2] || [Ractor.count - 1, 2].max).to_i

shapes = %w[array_heavy cargo_like datetime_heavy deep_tables mixed
            scalar_float scalar_int scalar_string table_heavy].map do |name|
  path = File.join(corpus, "#{name}.toml")
  File.exist?(path) ? [name, File.read(path)] : nil
end.compact
abort "no corpus under #{corpus}" if shapes.empty?

docs = shapes.flat_map { |name, src| Array.new(per_shape) { [name, src] } }

def bench(label, docs, workers)
  GC.start
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  case label
  when "sequential"
    docs.map { |_, src| Teptris::TOML.load(src) }
  when "load_batch"
    Teptris::TOML.load_batch(docs.map(&:last))
  when "threads4"
    # load_batch(threads: 4): one GVL release per slice, shared key
    # cache per slice, zero-copy thread passing
    Teptris::TOML.load_batch(docs.map(&:last), threads: 4)
  when "ractors"
    # 4.0+: a Ractor::Port may only be received from the Ractor that
    # created it - each worker creates its own input port and hands it
    # to main through the output port (the handshake); 3.x: the
    # yield/take pool. Transfers are copies: move: true crashes CRuby
    # 3.4's GC marking (plain Hashes too), not the extension.
    Timeout.timeout(120) do
      if Ractor.const_defined?(:Port)
        outp = Ractor::Port.new
        pool = Array.new(workers) do
          Ractor.new(outp) do |out_port|
            in_port = Ractor::Port.new
            out_port << [:ready, in_port]
            loop do
              msg = in_port.receive
              break if msg == :done

              i, src = msg
              begin
                out_port << [:result, i, Teptris::TOML.load(src)]
              rescue StandardError => e
                out_port << [:result, i, e]
              end
            end
          end
        end
        in_ports = pool.map do
          tag, port = outp.receive
          raise "worker handshake: #{tag.inspect}" unless tag == :ready

          port
        end
        out = Array.new(docs.size)
        docs.each_with_index do |(_, src), i|
          in_ports[i % workers] << [i, src]
        end
        done = 0
        while done < docs.size
          tag, oi, ov = outp.receive
          raise "worker result: #{tag.inspect}" unless tag == :result

          out[oi] = ov
          done += 1
        end
        in_ports.each { |ip| ip << :done }
        pool.each(&:join)
      else
        pool = Array.new(workers) do
          Ractor.new do
            loop do
              msg = Ractor.receive
              break if msg == :done

              i, src = msg
              begin
                Ractor.yield [i, Teptris::TOML.load(src)]
              rescue StandardError => e
                Ractor.yield [i, e]
              end
            end
          end
        end
        out = Array.new(docs.size)
        docs.each_with_index do |(_, src), i|
          pool[i % workers].send([i, src])
        end
        done = 0
        while done < docs.size
          _ready, payload = Ractor.select(*pool)
          i, v = payload
          out[i] = v
          done += 1
        end
        pool.each do |r|
          r.send(:done)
        rescue StandardError
          nil
        end
      end
      raise "HUNG collected #{done}/#{docs.size}" unless done == docs.size

      out
    end
  end
  Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
end

puts format("ruby %s  ractors=%d  docs=%d  cores=%d",
            RUBY_VERSION, workers, docs.size,
            Etc.respond_to?(:nprocessors) ? Etc.nprocessors : "?")
%w[sequential load_batch threads4 ractors].each do |label|
  best = Float::INFINITY
  3.times do
    GC.start
    dt = bench(label, docs, workers)
    best = dt if dt < best
  end
  puts format("%-12s %8.1f ms", label, best * 1000)
rescue Timeout::Error
  puts format("%-12s %8s", label, "HUNG")
rescue RuntimeError => e
  puts format("%-12s %8s", label, e.message[0, 40])
end

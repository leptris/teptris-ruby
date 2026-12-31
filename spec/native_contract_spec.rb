# frozen_string_literal: true

require "open3"
require_relative "spec_helper"

RSpec.describe "the native-release contract SSOT (lib/teptris/supported.rb)" do
  lib = File.expand_path("../lib", __dir__)
  workflow_dir = File.expand_path("../.github/workflows", __dir__)

  it "exposes the shared org contract surface" do
    expect(Teptris::Supported).to respond_to(:platforms)
    expect(Teptris::Supported).to respond_to(:minors_for)
    expect(Teptris::Supported).to respond_to(:minors_map)
    expect(Teptris::Supported).to respond_to(:glibc_floor_for)
    # the shared plan reader calls minors_map with no arguments
    expect(Teptris::Supported.method(:minors_map).arity).to eq(0)
  end

  it "lists canonical RubyGems platform names (the shared topology union)" do
    platforms = Teptris::Supported.platforms
    expect(platforms).to include(
      "powerpc64le-linux-gnu", "riscv64-linux-gnu",
      "s390x-linux-gnu", "s390x-linux-musl",
      "x86_64-linux-gnu", "x86_64-linux-musl",
      "aarch64-linux-gnu", "aarch64-linux-musl",
      "arm-linux-gnu", "arm-linux-musl",
      "x86_64-darwin", "arm64-darwin",
      "x64-mingw32", "x64-mingw-ucrt", "aarch64-mingw-ucrt",
      "x64-mswin64"
    )
    # ppc64le- is not a RubyGems platform name (never selected by a
    # real powerpc64le host)
    expect(platforms).not_to include("ppc64le-linux-gnu")
    platforms.each do |platform|
      expect(Gem::Platform.new(platform).to_s).to eq(platform)
    end
    # x64-mswin64 (the unversioned canonical spelling) matches the
    # platform a mswin Ruby reports: Gem::Platform.local is
    # x64-mswin64-140 (x64 + mswin64 + the MSVC runtime version).
    # `=~` is Gem::Platform's match operator (it calls ===).
    expect(Gem::Platform.new("x64-mswin64") =~ Gem::Platform.new("x64-mswin64_140")).to be(true)
    expect(Gem::Platform.new("x64-mswin64") =~ Gem::Platform.new("x64-mingw-ucrt")).to be(false)
  end

  it "declares the per-platform minor policy as the gem-content truth" do
    expect(Teptris::Supported::DEFAULT_MINORS).to eq(%w[3.3 3.4 4.0 4.1])
    # the six unix fat platforms carry the full 3.0-4.1 ladder (#230)
    %w[x86_64-linux-gnu aarch64-linux-gnu x86_64-linux-musl
       aarch64-linux-musl x86_64-darwin arm64-darwin].each do |platform|
      expect(Teptris::Supported.minors_for(platform))
        .to eq(%w[3.0 3.1 3.2 3.3 3.4 4.0 4.1])
    end
    # the emulated multi-minor tiers keep DEFAULT_MINORS
    %w[arm-linux-gnu powerpc64le-linux-gnu s390x-linux-gnu].each do |platform|
      expect(Teptris::Supported.minors_for(platform)).to eq(%w[3.3 3.4 4.0 4.1])
    end
    expect(Teptris::Supported.minors_for("riscv64-linux-gnu")).to eq(%w[3.3])
    expect(Teptris::Supported.minors_for("x64-mingw32")).to eq(%w[3.0])
    expect(Teptris::Supported.minors_for("x64-mingw-ucrt")).to eq(%w[3.1 3.2 3.3 3.4 4.0 4.1])
    expect(Teptris::Supported.minors_for("aarch64-mingw-ucrt")).to eq(%w[3.4 4.0 4.1])
    # the MSVC build of Ruby 4.1 — its own ABI, its own platform gem
    expect(Teptris::Supported.minors_for("x64-mswin64")).to eq(%w[4.1])
    expect(Teptris::Supported.minors_for("arm-linux-musl")).to eq(%w[3.3])
    expect(Teptris::Supported.minors_for("s390x-linux-musl")).to eq(%w[3.3])
    Teptris::Supported.platforms.each do |platform|
      minors = Teptris::Supported.minors_for(platform)
      expect(minors).not_to be_empty
      expect(minors).to all(match(/\A\d+\.\d+\z/))
    end
  end

  it "emits the workflow minors_map shape from platforms/minors_for" do
    map = Teptris::Supported.minors_map
    Teptris::Supported.platforms.each do |platform|
      entry = map.split.find { |row| row.start_with?("#{platform}:") }
      expect(entry).not_to be_nil
      minors = entry.split(":", 2).last.split("_")
      expect(minors).to eq(Teptris::Supported.minors_for(platform))
    end
  end

  it "declares the gnu glibc floors and nil elsewhere" do
    floors = Teptris::Supported::GLIBC_FLOORS
    expect(Teptris::Supported.glibc_floor_for("x86_64-linux-gnu")).to eq(14)
    expect(Teptris::Supported.glibc_floor_for("aarch64-linux-gnu")).to eq(17)
    expect(Teptris::Supported.glibc_floor_for("arm-linux-gnu")).to eq(4)
    expect(Teptris::Supported.glibc_floor_for("powerpc64le-linux-gnu")).to eq(17)
    expect(Teptris::Supported.glibc_floor_for("s390x-linux-gnu")).to eq(4)
    expect(Teptris::Supported.glibc_floor_for("riscv64-linux-gnu")).to eq(41)
    %w[x86_64-linux-musl aarch64-linux-musl arm-linux-musl s390x-linux-musl
       x86_64-darwin arm64-darwin x64-mingw32 x64-mingw-ucrt aarch64-mingw-ucrt
       x64-mswin64].each do |platform|
      expect(Teptris::Supported.glibc_floor_for(platform)).to be_nil
    end
    expect(floors.keys - Teptris::Supported.platforms).to be_empty
  end

  it "loads standalone without gem dependencies" do
    script = "print Teptris::Supported.platforms.size, ':', " \
             "Teptris::Supported.minors_for('x64-mingw-ucrt').join(',')"
    out, err, status = Open3.capture3(
      RbConfig.ruby, "-I", lib, "-rteptris/supported", "-e", script
    )
    expect(status.success?).to be(true), err
    expect(out).to eq("#{Teptris::Supported.platforms.size}:3.1,3.2,3.3,3.4,4.0,4.1")
  end

  it "keeps the release workflows thin callers — no inlined lists" do
    %w[release.yml release-dryrun.yml gem-smoke.yml].each do |name|
      src = File.read(File.join(workflow_dir, name))
      Teptris::Supported.platforms.each do |platform|
        expect(src).not_to include(platform), "#{name} inlines platform #{platform}"
      end
      %w[DEFAULT_MINORS MINORS_BY_PLATFORM GLIBC_FLOOR glibc_floor minors_map].each do |needle|
        expect(src).not_to include(needle), "#{name} inlines #{needle}"
      end
    end
    expect(File.read(File.join(workflow_dir, "release.yml")))
      .to include("leptris/.github/.github/workflows/native-gem-release.yml@main")
    expect(File.read(File.join(workflow_dir, "release-dryrun.yml")))
      .to include("publish: false")
    expect(File.read(File.join(workflow_dir, "gem-smoke.yml")))
      .to include("leptris/.github/.github/workflows/native-gem-smoke.yml@main")
  end

  it "derives the Rakefile pack tasks from the SSOT (no platform copy)" do
    rakefile = File.read(File.expand_path("../Rakefile", __dir__))
    expect(rakefile).to include("Teptris::Supported.platforms")
    Teptris::Supported.platforms.each do |platform|
      expect(rakefile).not_to include(platform)
    end
  end
end

# frozen_string_literal: true

module Teptris
  # defined so this file loads standalone (the plan job requires
  # teptris/supported directly on a bare ruby, before any other file)
end

module Teptris::Supported
  # The native-layer contract's SSOT: the canonical platform list, the
  # ruby minors the release train builds and packs per platform, and
  # the gnu glibc floors. The shared org release workflow
  # (leptris/.github native-gem-release.yml) reads this file through
  # its plan job — every build matrix, the per-minor completeness gate,
  # the platform-completeness gate and the glibc floor gate consume its
  # output. Never inline a platform, minor or floor list in a workflow;
  # add it here.
  #
  # Standalone on purpose (no gem dependencies).
  #
  # Canonical RubyGems platform names (powerpc64le-..., never
  # ppc64le-...): the published set — both s390x gnu+musl,
  # riscv64-linux-gnu and the Windows MSVC build (x64-mswin64, a
  # different ABI from the mingw/ucrt gems) included.
  def self.platforms
    %w[
      x86_64-linux-gnu x86_64-linux-musl
      aarch64-linux-gnu aarch64-linux-musl
      arm-linux-gnu arm-linux-musl
      powerpc64le-linux-gnu
      s390x-linux-gnu s390x-linux-musl
      riscv64-linux-gnu
      x86_64-darwin arm64-darwin
      x64-mingw32 x64-mingw-ucrt aarch64-mingw-ucrt
      x64-mswin64
    ]
  end

  DEFAULT_MINORS = %w[3.3 3.4 4.0 4.1].freeze

  # The unix fat platforms carry the full 3.0-4.1 ladder — prebuilt
  # extensions for every Ruby still running (issue #230). The 3.0-3.2
  # images exist in the bullseye and alpine families the gnu and musl
  # cells prefer (3.0 has no bookworm tag), and ruby/setup-ruby serves
  # darwin-x64 and darwin-arm64 builds for all three. The emulated qemu
  # tiers keep DEFAULT_MINORS: 3.0 has no bookworm/trixie tag, so the
  # bookworm-family cells (powerpc64le, s390x) could not resolve it.
  UNIX_FAT_MINORS = %w[3.0 3.1 3.2 3.3 3.4 4.0 4.1].freeze

  # Platforms whose minor set differs from DEFAULT_MINORS: the six unix
  # fat platforms (the ladder above), the windows legacy-DLL ladder (a
  # PE DLL binds its build Ruby's runtime, so mingw32 carries only
  # 3.0), the ucrt sets (they carry 4.1 since RubyInstaller-4.1.0-1,
  # 2026-12-26 — setup-ruby serves it for `4.1` since v1.352.0; before
  # that its Windows 4.1 was the mswin MSVC build, a different ABI the
  # ucrt gems cannot use), the mswin set (the MSVC build of Ruby 4.1 —
  # ruby/setup-ruby's `mswin-4.1`, ruby-4.1.0-x64-mswin64_140; issue
  # #257), and the emulated single-minor tiers (qemu training costs
  # minutes; one gem beats none).
  #
  # x64-mswin64 is the RubyGems platform a mswin Ruby reports through
  # Gem::Platform.local (`x64-mswin64-140`: x64 + os mswin64 + the
  # MSVC runtime version) — the unversioned `x64-mswin64` is the
  # canonical gem spelling and matches any mswin64 runtime. Only 4.1:
  # the minor this train builds and verifies (a mswin user on another
  # minor gets the documented LoadError remedy, `gem install teptris
  # --platform ruby`).
  MINORS_BY_PLATFORM = {
    "x86_64-linux-gnu" => UNIX_FAT_MINORS,
    "aarch64-linux-gnu" => UNIX_FAT_MINORS,
    "x86_64-linux-musl" => UNIX_FAT_MINORS,
    "aarch64-linux-musl" => UNIX_FAT_MINORS,
    "x86_64-darwin" => UNIX_FAT_MINORS,
    "arm64-darwin" => UNIX_FAT_MINORS,
    "x64-mingw32" => %w[3.0],
    "x64-mingw-ucrt" => %w[3.1 3.2 3.3 3.4 4.0 4.1],
    "aarch64-mingw-ucrt" => %w[3.4 4.0 4.1],
    "x64-mswin64" => %w[4.1],
    "arm-linux-musl" => %w[3.3],
    "s390x-linux-musl" => %w[3.3],
    "riscv64-linux-gnu" => %w[3.3]
  }.freeze

  # The max GLIBC_2.X symbol version a gnu platform gem may bind —
  # the value the release's assemble floor gate asserts (integer X).
  # Measured on the shipped artifacts (issue #195, the leptris-ruby
  # #2109 class): a build-env libc change narrows the floor silently.
  # Musl/darwin/mingw/mswin carry no glibc version strings: no entry.
  GLIBC_FLOORS = {
    "x86_64-linux-gnu" => 14,
    "aarch64-linux-gnu" => 17,
    "arm-linux-gnu" => 4,
    "powerpc64le-linux-gnu" => 17,
    "s390x-linux-gnu" => 4,
    "riscv64-linux-gnu" => 41
  }.freeze

  # The minors for one platform (the lookup every consumer uses).
  def self.minors_for(platform)
    MINORS_BY_PLATFORM.fetch(platform, DEFAULT_MINORS)
  end

  # The workflow map shape ("plat:min_a_min_b ..." — underscores
  # between the minors). Built from platforms/minors_for — never a
  # copy.
  def self.minors_map
    platforms.map { |p| "#{p}:#{minors_for(p).join("_")}" }.join(" ")
  end

  # The max GLIBC_2.X symbol version a gnu platform gem may bind;
  # nil for musl / darwin / mingw / mswin (no glibc version strings).
  def self.glibc_floor_for(platform)
    GLIBC_FLOORS[platform]
  end
end

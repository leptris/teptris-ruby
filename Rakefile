# frozen_string_literal: true

require "open3"

begin
  require "bundler/gem_tasks"
rescue LoadError
end

begin
  require "rspec/core/rake_task"
  RSpec::Core::RakeTask.new(:spec)
rescue LoadError
end

# The platform list, the per-platform minor map and the glibc floors
# are the SSOT in lib/teptris/supported.rb — the shared org release
# workflow (leptris/.github native-gem-release.yml) reads them through
# its plan job. The Rakefile packs exactly the platforms it declares
# and never keeps a second copy.
require File.expand_path("lib/teptris/supported", __dir__)

# Lockstep with the C core; `rake compile` builds this tag from the
# release tarball (leptris-ruby pattern). Keep in step with the
# release caller's engine_version input and the CHANGELOG.
LIBTEPTRIS_VERSION = "0.3.41"

# LTO off: bitcode in the static archive breaks mkmf's link step
# (llvm 'unsupported stack probing method' on the ext link)
CMAKE_FLAGS = %w[
  -DCMAKE_BUILD_TYPE=Release
  -DTEPTRIS_BUILD_SHARED=OFF
  -DTEPTRIS_BUILD_STATIC=ON
  -DBUILD_TESTING=OFF
  -DTEPTRIS_BUILD_CLI=OFF
  -DTEPTRIS_ENABLE_LTO=OFF
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON
].freeze

# The engine version the build pins: ENGINE_VERSION (the shared
# workflow's engine_version input) when set, else the repo's own pin.
def engine_version
  env = ENV["ENGINE_VERSION"].to_s
  env.empty? ? ENV.fetch("LIBTEPTRIS_VERSION", LIBTEPTRIS_VERSION) : env
end

# The engine repo the build vendors: ENGINE_REPO when set, else the pin.
def engine_repo
  env = ENV["ENGINE_REPO"].to_s
  env.empty? ? "leptris/teptris" : env
end

def engine_build_dir(version)
  File.expand_path("tmp/libteptris-#{version}", __dir__)
end

# engine-lockstep refusal (the native-layer contract, issue
# #197): a missing pin tag fails HERE, naming the pin and the
# remedy - never as a tar error forty lines later. Both fetch
# paths (rake compile, vendor_engine) go through this.
def engine_tarball(version, build)
  repo = engine_repo
  # git ls-remote, not the REST API: the unauthenticated API is
  # rate-limited per IP and shared runner pools exhaust it - a 403
  # there reads as "tag missing" (the first CI run caught exactly
  # that false refusal on the REAL pin). The git protocol carries
  # no such budget; emptiness of the output is the verdict.
  resolved = `git ls-remote --tags https://github.com/#{repo} refs/tags/v#{version}`
  if resolved.strip.empty?
    abort "engine-lockstep refusal: tag v#{version} does not exist on " \
          "#{repo} - the Rakefile pin is stale. Cut the engine " \
          "release first (teptris release.yml) or move LIBTEPTRIS_VERSION."
  end
  # the archive endpoint (codeload), never api.github.com: the
  # unauthenticated REST API is rate-limited per IP and shared runner
  # pools exhaust it - the 403 JSON body then reads as "gzip: stdin:
  # not in gzip format" in tar (three assemble cells failed that way
  # on the v0.3.40.1 release run, 2026-12-29). codeload carries no
  # such budget. curl -f so an HTTP error fails the fetch itself.
  url = "https://github.com/#{repo}/archive/refs/tags/v#{version}.tar.gz"
  sh "curl -fsSL #{url} | tar xz -C #{build} --strip-components=1"
end

# The static archive a cmake build leaves: libteptris.a (Ninja/Make on
# mingw + unix) or libteptris.lib / teptris.lib (MSVC, under the
# multi-config generator's Release/ subdir).
ENGINE_ARCHIVE_GLOBS = [
  "libteptris*.a", "libteptris*.lib", "teptris.lib",
  "{Release,Debug,RelWithDebInfo,MinSizeRel}/libteptris*.a",
  "{Release,Debug,RelWithDebInfo,MinSizeRel}/libteptris*.lib",
  "{Release,Debug,RelWithDebInfo,MinSizeRel}/teptris.lib"
].freeze

def engine_archive(build)
  base = File.join(build, "src")
  ENGINE_ARCHIVE_GLOBS.each do |pat|
    hit = Dir.glob(File.join(base, pat)).first
    return hit if hit
  end
  nil
end

def engine_include(build)
  candidates = [File.join(build, "src/include")]
  src = ENV["TEPTRIS_SRC"].to_s
  candidates << File.join(File.expand_path(src), "src/include") unless src.empty?
  candidates.find { |dir| File.file?(File.join(dir, "teptris/teptris.h")) }
end

def make_command
  env = ENV["MAKE"].to_s
  return env unless env.empty?

  cfg = RbConfig::CONFIG["MAKE"].to_s
  cfg.empty? ? "make" : cfg
end

def ninja_available?
  system("ninja", "--version", out: File::NULL, err: File::NULL) ? true : false
end

# Build ONLY the native extension for the Ruby on PATH against an
# already-built engine archive, stage it flat under lib/teptris/ and
# verify the artifact: the per-minor Init symbol must be in the binary
# (the Windows DLL export gate) and the bundle must load (dlopen).
# The bundle name is gem-namespaced (issue #233): MRI derives the Init
# symbol from the file basename, so a shared "native_<major>_<minor>"
# made this gem's bundle answerable by leptris's or yeptris's.
def build_native_ext(archive:, inc:, extdir:)
  maj = RbConfig::CONFIG["MAJOR"]
  min = RbConfig::CONFIG["MINOR"]
  name = "teptris_native_#{maj}_#{min}"
  Dir.chdir(extdir) do
    stale = ["Makefile"] + Dir["native_*.{so,bundle,dll,dll.a,a,o,obj}"] +
            Dir["teptris_native_*.{so,bundle,dll,dll.a,a,o,obj}"] +
            Dir["*.{o,obj}"] + Dir["native_*.dSYM"] +
            Dir["teptris_native_*.dSYM"]
    rm_rf(stale)
    rm_rf("teptris")
    sh "ruby extconf.rb --with-teptris-libdir=#{File.dirname(archive)} " \
       "--with-teptris-include=#{inc}"
    sh make_command
    ext = Dir["#{name}.{so,bundle,dll}"].first
    raise "extension build produced no #{name} bundle in #{extdir}" unless ext

    sym = "Init_#{name}"
    raise "#{ext} does not export #{sym} (the per-minor Init symbol)" unless File.binread(ext).include?(sym)

    # the collision this rename removed (issue #233): a gem-namespaced
    # bundle must never carry the family-shared symbol again
    shared = "Init_native_#{maj}_#{min}"
    if File.binread(ext).include?(shared)
      raise "#{ext} still exports the family-shared #{shared} " \
            "(the glibc RTLD_GLOBAL collision — issue #233)"
    end

    dest = File.expand_path("lib/teptris", __dir__)
    mkdir_p(dest)
    cp(ext, dest)
    lib = File.expand_path("lib", __dir__)
    require_name = "teptris/#{name}"
    # the ext Init reads Teptris::Error/ParseError (teptris/error
    # loads before the bundle, no runtime dependency needed)
    script = "require 'teptris/error'; require #{require_name.inspect}"
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", script)
    raise "#{ext} failed to load (require #{require_name}): #{err.strip}" unless status.success?

    puts "built #{dest}/#{File.basename(ext)} for ruby #{RUBY_VERSION} (#{out.strip})"
  end
end

desc "Build libteptris + the native extension into lib/"
task :compile do
  version = engine_version
  src = ENV["TEPTRIS_SRC"] # local checkout overrides the tarball
  build = engine_build_dir(version)
  rm_rf(build)
  mkdir_p(build)
  # The C core links STATICALLY into the extension (issue #38): one
  # self-contained teptris_ext per platform — no soname, no rpath, no
  # dylib chain to distribute. On Windows the ext compiles under
  # Ruby's mingw toolchain; build the archive with the SAME toolchain.
  # On mswin the default Visual Studio generator finds MSVC (the
  # setup-ruby mswin toolchain exports INCLUDE/LIB).
  mingw = RUBY_PLATFORM =~ /mingw/
  mswin = RUBY_PLATFORM =~ /mswin/
  toolchain = []
  if mingw
    system("choco", "install", "-y", "ninja", out: File::NULL, err: File::NULL) unless ninja_available?
    cc = RbConfig::CONFIG["CC"].split(" ").first
    # Ninja: "MinGW Makefiles" emits cmd.exe recipes that MSYS path
    # mangling corrupts under CI bash ("cmTC_x.dir is not recognized")
    toolchain << "-G" << "Ninja" if ninja_available?
    toolchain << "-DCMAKE_C_COMPILER=#{cc}"
  end
  if src
    cmake_src = File.expand_path(src)
  else
    engine_tarball(version, build)
    cmake_src = build
  end
  inc = engine_include(build) || File.join(cmake_src, "src/include")

  # PGO two-stage (C core: scripts/build-pgo.sh): -fprofile-generate
  # build, train via `teptris format` over a generated corpus, then a
  # -fprofile-use rebuild. Measured +3-13% on the parse shapes
  # (benchmarks/LEDGER.md in the C repo). TEPTRIS_PGO=0 escapes to the
  # plain single-stage build. QEMU is set inside an emulated cell
  # (training under qemu costs minutes); MSVC (mswin) has no
  # build-pgo.sh flavor; and the mingw two-stage flow miscompiles
  # dump_scalar's raise path (diag PR #158: the stage-2
  # -Wmissing-profile wall with mangled .gcda paths feeds
  # -fprofile-use garbage; TEPTRIS_PGO=0 allocates, initializes and
  # raises cleanly) — every Windows build takes the plain build. The
  # rule lives here, not in a workflow cell: the shared release
  # workflow runs plain `rake compile` on its Windows cells.
  if ENV["TEPTRIS_PGO"] != "0" && ENV["QEMU"].to_s.empty? && !(mingw || mswin) &&
     File.file?(File.join(cmake_src, "scripts/build-pgo.sh"))
    corpus = File.join(build, "bench-corpus")
    sh "python3 #{File.join(cmake_src, "scripts/gen_bench_corpus.py")} #{corpus}"
    sh ["bash", File.join(cmake_src, "scripts/build-pgo.sh"), cmake_src, build, corpus, toolchain].join(" ")
  else
    sh "cmake -B #{build} -S #{cmake_src} #{(CMAKE_FLAGS + toolchain).join(" ")}"
    sh "cmake --build #{build} --config Release -j"
  end

  archive = engine_archive(build)
  unless archive
    abort "compile: the engine archive was not produced under #{build}/src " \
          "(cmake did not emit libteptris.a / teptris.lib)"
  end
  build_native_ext(archive: archive, inc: inc,
                   extdir: File.expand_path("ext/teptris_ext", __dir__))
end

desc "Build ONLY the native extension for this ruby against the engine rake compile built"
task "native:ext" do
  version = engine_version
  build = engine_build_dir(version)
  archive = engine_archive(build)
  unless archive
    abort "native:ext: no engine archive under #{build}/src — the cell's " \
          "first minor must run `rake compile` first (ENGINE_VERSION=#{version})"
  end
  inc = engine_include(build)
  unless inc
    abort "native:ext: engine headers not found under #{build}/src/include — " \
          "run `rake compile` first"
  end
  build_native_ext(archive: archive, inc: inc,
                   extdir: File.expand_path("ext/teptris_ext", __dir__))
end

task spec: :compile unless ENV.key?("TEPTRIS_LIB_PATH")
task default: :spec

# Plain `gem build` on a generated gemspec: no rubygems/package_task
# dependency (it is not released as a standalone gem).
def build_gem(spec)
  mkdir_p "tmp"
  spec_path = "tmp/#{spec.full_name}.gemspec"
  File.write(spec_path, spec.to_ruby)
  sh "gem build #{spec_path}"
  mkdir_p "pkg"
  gem_file = "#{spec.full_name}.gem"
  mv(gem_file, "pkg/") if File.exist?(gem_file)
end

# Vendor the pinned-tag engine (clean tree) into the ext so the gem
# carries the C source beside any prebuilt ext — extconf's source mode
# compiles it with the installing ruby's own toolchain when a rebuild
# is wanted. Returns nothing; leaves ext/teptris_ext/engine populated.
def vendor_engine
  version = engine_version
  src = ENV["TEPTRIS_SRC"] # local checkout overrides the tarball
  build = engine_build_dir(version)
  rm_rf(build)
  mkdir_p(build)
  if src
    cmake_src = File.expand_path(src)
  else
    engine_tarball(version, build)
    cmake_src = build
  end
  eng = File.expand_path("ext/teptris_ext/engine", __dir__)
  rm_rf(eng)
  mkdir_p(File.join(eng, "src"))
  cp_r(File.join(cmake_src, "src/teptris"), File.join(eng, "src/teptris"))
  cp_r(File.join(cmake_src, "src/include"), File.join(eng, "src/include"))
  cp(File.join(cmake_src, "LICENSE.md"), File.join(eng, "LICENSE.md"))
  File.write(File.join(eng, "README.md"), <<~README)
    # libteptris #{version} — vendored source

    This directory carries the COMPLETE C source of the engine this
    gem's extension was built from (the packaging doctrine: compiled
    gems ship the compiled library AND its source).

    Rebuild the extension against this source with your own
    toolchain (any C99 compiler; no dependencies beyond libc):

        cd ext/teptris_ext
        ruby extconf.rb && make

    extconf.rb compiles everything under engine/src into the
    extension when no prebuilt binary serves this ruby/platform.
  README
end

# Engine source files a gem must carry (beside the prebuilt ext on
# platform gems, as the payload on the source gem).
ENGINE_SOURCE_FILES = ["ext/teptris_ext/extconf.rb",
                       "ext/teptris_ext/materialize.c",
                       "ext/teptris_ext/engine/LICENSE.md",
                       "ext/teptris_ext/engine/README.md"] +
                      ["ext/teptris_ext/engine/src/**/*.{c,h}"].freeze

desc "Build the source (ruby-platform) gem: libteptris + ext compile at install"
task "gem:source" do
  vendor_engine
  spec = Gem::Specification.load("teptris.gemspec").dup
  spec.extensions = ["ext/teptris_ext/extconf.rb"]
  spec.files += ENGINE_SOURCE_FILES.flat_map { |g| Dir[g] }
  build_gem(spec)
end

Teptris::Supported.platforms.each do |platform|
  # Pack a pre-compiled gem from whatever native files already sit in
  # lib/ — used by the release's per-platform assembly and never
  # compiles. Every platform gem also carries the engine SOURCE
  # (recompile path: untar, cd ext/teptris_ext, ruby extconf.rb && make).
  pack = task "gem:pack:#{platform}" do
    natives = Dir.glob("lib/teptris/teptris_native_*.{so,bundle,dll}")
    abort "no native extension under lib/ for #{platform} — run rake compile first" if natives.empty?
    vendor_engine
    # doctrine gate: a platform gem carries the binary AND the source
    unless Dir["ext/teptris_ext/engine/src/teptris/**/*.{c,h}"].size >= 20
      abort "doctrine: engine source missing under ext/teptris_ext/engine for #{platform}"
    end
    abort "doctrine: rebuild README missing for #{platform}" unless File.exist?("ext/teptris_ext/engine/README.md")
    spec = Gem::Specification.load("teptris.gemspec").dup
    spec.platform = Gem::Platform.new(platform)
    spec.files += natives + ENGINE_SOURCE_FILES.flat_map { |g| Dir[g] }
    build_gem(spec)
  end

  desc "Build pre-compiled gem for the #{platform} platform"
  task "gem:native:#{platform}" => ["compile", pack.name]
end

require "rake/clean"

CLOBBER.include("pkg")
CLEAN.include("tmp")

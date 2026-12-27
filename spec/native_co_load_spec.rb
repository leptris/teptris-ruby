# frozen_string_literal: true

require "open3"
require "rbconfig"
require_relative "spec_helper"

# The native-layer naming contract and the family co-load pin
# (issue #233).
#
# MRI opens every extension with dlopen(file, RTLD_LAZY|RTLD_GLOBAL)
# and then calls the Init symbol it derives from the feature BASENAME
# (cut at the first dot). leptris (`lib/leptris/xml/native_<minor>`),
# yeptris (`lib/yeptris/native_<minor>`) and this gem
# (`lib/teptris/native_<minor>`) therefore exported ONE symbol name
# between them: `Init_native_<major>_<minor>`. On glibc the first-loaded
# gem's init answers for every later gem's require, so the later
# require returns true, the path lands in $LOADED_FEATURES, NO LoadError
# fires — and the later gem's native module never appears. Its face then
# dies on the first call, silently. yeptris is required by
# teptris/schema, so "sibling first" is this gem's own default load
# order; on darwin dyld's two-level namespace hides the whole class,
# which is why the pin has to run as a fresh-process contract rather
# than as a local observation.
#
# The fix namespaces the bundle by gem, which makes its Init symbol
# unanswerable: lib/teptris/teptris_native_<major>_<minor>.<dlext> ->
# Init_teptris_native_<major>_<minor>.
module NativeBundleContract
  MAJ = RbConfig::CONFIG["MAJOR"]
  MIN = RbConfig::CONFIG["MINOR"]
  DLEXT = RbConfig::CONFIG["DLEXT"]
  # DOT-FREE on purpose: MRI cuts the Init name at the first dot.
  NAME = "teptris_native_#{MAJ}_#{MIN}".freeze
  FEATURE = "teptris/#{NAME}".freeze
  INIT = "Init_#{NAME}".freeze
  LEGACY_NAME = "native_#{MAJ}_#{MIN}".freeze
  LEGACY_FEATURE = "teptris/#{LEGACY_NAME}".freeze

  # The sibling gems whose un-namespaced bundles used to answer for this
  # gem's require, mapped to the native module each one defines. A
  # sibling that has renamed itself (yeptris-ruby#529, leptris-ruby#793)
  # is still a valid co-load partner — the pin is about OUR symbol being
  # unique, not about theirs.
  SIBLINGS = {
    "yeptris" => "::Yeptris::Native",
    "leptris" => "::Leptris::XML::Native"
  }.freeze

  module_function

  def root
    File.expand_path("..", __dir__)
  end

  def read(relpath)
    File.read(File.join(root, relpath))
  end

  # The dev-built bundle (`rake compile` stages it flat under lib/).
  # nil when the suite runs against an installed gem instead of the
  # checkout — the co-load examples skip rather than lie.
  def bundle
    @bundle ||= Dir[File.join(root, "lib", "#{FEATURE}.#{DLEXT}")].first
  end

  # Bundler hides every non-Gemfile gem from Gem::Specification, and the
  # sibling gems are not in this Gemfile: the subprocess runs
  # bundler-free. A nil value UNSETS a variable — a key that is merely
  # absent from the hash inherits the parent's value, which is how
  # RUBYOPT's -rbundler/setup otherwise rides into the child and
  # reinstates the bundle there. GEM_PATH carries the bundle's dirs AND
  # the ruby's default gem home: on CI bundler-cache puts the bundle in
  # vendor/bundle while `gem install yeptris`/`leptris` lands in the
  # default home, and only the union sees both.
  def clean_env
    env = ENV.keys.grep(/\A(?:BUNDLE_|BUNDLER)/).to_h { |key| [key, nil] }
    env["RUBYOPT"] = nil
    env["RUBYLIB"] = nil
    env["GEM_HOME"] = nil
    env["GEM_PATH"] = gem_dirs.join(File::PATH_SEPARATOR)
    env
  end

  # Every gem directory that can carry a sibling: the running gem paths
  # (the bundle's, under Bundler) plus the ruby's defaults.
  def gem_dirs
    (Gem.path + Gem.default_path).uniq
  end

  # The installed sibling gem's home, or nil when it is absent: the
  # bundled spec find_by_name first, then a gem-directory walk
  # (directory names carry a platform suffix: leptris-1.10.18.0-arm64-darwin).
  def sibling_gem(name)
    Gem::Specification.find_by_name(name)&.full_gem_path
  rescue Gem::MissingSpecError
    dirs = gem_dirs.flat_map { |dir| Dir[File.join(dir, "gems", "#{name}-*")] }
    dirs.max_by do |dir|
      Gem::Version.new(File.basename(dir).delete_prefix("#{name}-")[/\A\d+(\.\d+)*/])
    end
  rescue StandardError
    nil
  end

  # Any per-minor native bundle the sibling carries for THIS ruby, in
  # either spelling (its own rename rides its own train).
  def sibling_bundle(name)
    dir = sibling_gem(name)
    return nil unless dir

    Dir[File.join(dir, "**", "*native_#{MAJ}_#{MIN}.#{DLEXT}")].first
  end

  # The sibling's own native face in THIS environment, with teptris
  # nowhere in the process — the baseline the co-load examples compare
  # against. A sibling with no bundle for this ruby, or whose bundle
  # does not load here on its own (a platform its gem does not cover,
  # or a bundler-free child it cannot initialise in), is not a co-load
  # partner: assuming "sibling gem installed => sibling native face
  # works" would blame THIS gem for the sibling's own state.
  # Returns { active:, err: }.
  def sibling_baseline(sibling)
    return { active: false, err: "no native bundle for this ruby" } unless sibling_bundle(sibling)

    script = <<~'RUBY'.gsub("SIBLING_GEM", sibling).gsub("SIBLING_CONST", SIBLINGS.fetch(sibling))
      begin
        require "SIBLING_GEM"
      rescue LoadError => e
        warn "SIBLING_LOAD_ERROR: #{e.message}"
      end
      puts "SIBLING=#{defined?(SIBLING_CONST) ? 1 : 0}"
    RUBY
    out, err, = Open3.capture3(clean_env, RbConfig.ruby, "-e", script)
    { active: out.include?("SIBLING=1"), err: err }
  end

  # A fresh, bundler-free process that loads this gem and one sibling in
  # the given order, then reports which native faces appeared. The
  # probe script is built as text (single-quoted heredoc): its `#{}`
  # must be evaluated by the CHILD, in the order under test.
  def co_load(sibling, sibling_first:)
    order = sibling_first ? [sibling, "teptris"] : ["teptris", sibling]
    script = +""
    order.each { |lib| script << "require #{lib.inspect}\n" }
    script << <<~'RUBY'.gsub("SIBLING_CONST", SIBLINGS.fetch(sibling))
      puts "TEPTRIS=#{defined?(::TeptrisExt) ? 1 : 0}"
      puts "SIBLING=#{defined?(SIBLING_CONST) ? 1 : 0}"
      $LOADED_FEATURES.grep(/native_/).each { |feature| puts "LOADED=#{feature}" }
    RUBY
    out, err, status = Open3.capture3(
      clean_env, RbConfig.ruby, "-I", File.join(root, "lib"), "-e", script
    )
    report = { status: status, out: out, err: err,
               loaded: out.scan(/^LOADED=(.+)$/).flatten }
    report[:teptris] = out.include?("TEPTRIS=1")
    report[:sibling] = out.include?("SIBLING=1")
    report
  end
end

RSpec.describe "the per-minor bundle's gem-namespaced name (issue #233)" do
  it "derives a DOT-FREE, gem-prefixed feature and Init symbol" do
    maj = RbConfig::CONFIG["MAJOR"]
    min = RbConfig::CONFIG["MINOR"]
    expect(NativeBundleContract::NAME).to start_with("teptris_native_")
    expect(NativeBundleContract::NAME).not_to include(".")
    expect(NativeBundleContract::INIT).to eq("Init_teptris_native_#{maj}_#{min}")
    expect(NativeBundleContract::INIT).to match(/\AInit_[a-z0-9_]+\z/)
  end

  it "builds the bundle and the Init symbol from one name in extconf" do
    extconf = NativeBundleContract.read("ext/teptris_ext/extconf.rb")
    expect(extconf).to include("-DTEPTRIS_INIT_SYMBOL=Init_teptris_native_\#{bundle}")
    expect(extconf).to include("create_makefile \"teptris/teptris_native_\#{bundle}\"")
    # the collision this rename removed must not come back by a second
    # spelling in the same file
    expect(extconf).not_to match(/Init_native_/)
    expect(extconf).not_to include("create_makefile \"teptris/native_")
  end

  it "takes the Init symbol from the -D and nowhere else" do
    source = NativeBundleContract.read("ext/teptris_ext/materialize.c")
    expect(source).to include("void TEPTRIS_INIT_SYMBOL(void)")
    expect(source).not_to match(/Init_native_[0-9]/)
  end

  it "requires the gem-namespaced feature from the loader" do
    loader = NativeBundleContract.read("lib/teptris.rb")
    expect(loader).to include("require \"teptris/teptris_native_\#{maj}_\#{min}\"")
    expect(loader).not_to include("require \"teptris/native_")
  end

  it "keeps the build, pack and smoke gates on the namespaced spelling" do
    rakefile = NativeBundleContract.read("Rakefile")
    expect(rakefile).to include("sym = \"Init_\#{name}\"")
    expect(rakefile).to include("require_name = \"teptris/\#{name}\"")
    expect(rakefile).to include("Dir.glob(\"lib/teptris/teptris_native_*.{so,bundle,dll}\")")
    # the build gate refuses a bundle that still exports the shared symbol
    expect(rakefile).to include("shared = \"Init_native_\#{maj}_\#{min}\"")
    expect(rakefile).to include("still exports the family-shared")

    verify = NativeBundleContract.read("scripts/gem_verify.rb")
    expect(verify).to include("teptris_native_*.{so,bundle,dll}")
    expect(verify).to include("legacy")

    assertions = NativeBundleContract.read("scripts/roundtrip_assertions.rb")
    expect(assertions).to include("defined?(::TeptrisExt)")
    expect(assertions).to include("teptris/teptris_native_\#{maj}_\#{min}")
  end

  it "leaves no un-namespaced require or symbol in the workflows" do
    Dir[File.join(NativeBundleContract.root, ".github/workflows/*.yml")].each do |path|
      collides = File.read(path).include?("teptris/native_")
      expect(collides).to be(false), "#{File.basename(path)} still names the colliding bundle"
    end
  end
end

RSpec.describe "loading this gem beside a sibling tris gem (issue #233)" do
  def report_message(report)
    "exit #{report[:status].exitstatus}\n#{report[:out]}#{report[:err]}"
  end

  it "ships the dev-built bundle under the namespaced name" do
    unless NativeBundleContract.bundle
      skip "no dev-built bundle under lib/ (run `rake compile`) — the co-load pins below skip too"
    end
    expect(File.basename(NativeBundleContract.bundle))
      .to eq("#{NativeBundleContract::NAME}.#{NativeBundleContract::DLEXT}")
    # a stale un-namespaced artifact beside the new one would load first
    # on a wildcard pack and ship the collision again
    legacy = Dir[File.join(NativeBundleContract.root, "lib/teptris/#{NativeBundleContract::LEGACY_NAME}.*")]
    expect(legacy).to be_empty, "a legacy un-namespaced bundle is staged under lib/: #{legacy.inspect}"
  end

  NativeBundleContract::SIBLINGS.each_key do |sibling|
    context "with #{sibling} installed" do
      it "keeps this gem's native face when #{sibling} loads FIRST" do
        skip "no dev-built bundle under lib/ (run `rake compile`)" unless NativeBundleContract.bundle
        baseline = NativeBundleContract.sibling_baseline(sibling)
        unless baseline[:active]
          skip "#{sibling}'s own native face does not activate here " \
               "(#{baseline[:err].strip}) — the co-load order cannot collide here"
        end

        report = NativeBundleContract.co_load(sibling, sibling_first: true)
        expect(report[:status]).to be_success, report_message(report)
        expect(report[:teptris]).to be(true), "TeptrisExt never appeared with #{sibling} loaded first:\n#{report[:out]}"
        expect(report[:loaded].grep(%r{/teptris/native_})).to be_empty
        expect(report[:loaded]).to include(a_string_including("/#{NativeBundleContract::FEATURE}"))
      end

      it "keeps BOTH native faces when this gem loads FIRST" do
        skip "no dev-built bundle under lib/ (run `rake compile`)" unless NativeBundleContract.bundle
        baseline = NativeBundleContract.sibling_baseline(sibling)
        unless baseline[:active]
          skip "#{sibling}'s own native face does not activate here " \
               "(#{baseline[:err].strip}) — there is no face to keep"
        end

        report = NativeBundleContract.co_load(sibling, sibling_first: false)
        expect(report[:status]).to be_success, report_message(report)
        expect(report[:teptris]).to be(true), report_message(report)

        # the other direction of the same collision: a shared symbol lets
        # OUR init answer for THEIR require, silently killing their face.
        # teptris pulls yeptris in through teptris/schema, so a sibling
        # that is not yeptris can share this process with a THIRD gem
        # whose bundle still carries the family-shared native_<minor>
        # name (that gem's own rename rides yeptris-ruby#529 /
        # leptris-ruby#793). A death with another shared name loaded is
        # not this gem's symbol.
        shared = %r{/native_\d+_\d+\.(?:so|bundle|dll)\z}
        others = report[:loaded].grep(shared).reject { |feature| feature.include?(sibling) }
        if !report[:sibling] && others.any?
          skip "#{sibling}'s face did not survive, but another un-namespaced sibling " \
               "bundle is in the process (#{others.join(", ")}) — its Init symbol can " \
               "answer for #{sibling}'s require on glibc, independent of teptris"
        end
        died = "#{sibling}'s native face died with teptris loaded first:\n#{report[:out]}"
        expect(report[:sibling]).to be(true), died
      end
    end
  end

  it "activates with teptris as the only entry point" do
    skip "no dev-built bundle under lib/ (run `rake compile`)" unless NativeBundleContract.bundle
    script = 'require "teptris"; print(defined?(::TeptrisExt) ? 1 : 0)'
    out, err, status = Open3.capture3(
      NativeBundleContract.clean_env, RbConfig.ruby,
      "-I", File.join(NativeBundleContract.root, "lib"), "-e", script
    )
    expect(status).to be_success, err
    expect(out).to eq("1")
  end
end

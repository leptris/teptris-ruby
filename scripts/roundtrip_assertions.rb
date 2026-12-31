# The API-surface round-trip both gem lanes assert: load, datetime
# mapping, dump, load-what-you-dumped. Shared by gem_smoke.rb
# (published gem) and gem_verify.rb (pre-publish local gem).
#
# yeptris (the runtime dependency) has no mswin route yet: its
# ruby-platform source gem builds libyeptris with cmake at install but
# never stages the MSVC DLL (ext/libyeptris/extconf.rb globs only
# .so/.dylib), so `require "yeptris"` raises on the mswin Ruby 4.1
# build (issue #257). The mswin lane therefore asserts the face this
# gem owns — the per-minor native bundle binds and the TOML API
# round-trips — and the yeptris-backed schema lane stays gated on every
# other platform. `require "yeptris"` succeeding is the switch: the day
# yeptris ships an mswin route, the full face runs here too.
maj = RbConfig::CONFIG["MAJOR"]
min = RbConfig::CONFIG["MINOR"]
yeptris_loadable =
  begin
    require "yeptris"
    true
  rescue LoadError
    if RUBY_PLATFORM =~ /mswin/
      false
    else
      # verify-gems installs the assembled gem with `gem install --local
      # --force` (dependency resolution skipped); ensure the gem's one
      # runtime dependency before requiring the binding
      require_relative "ensure_runtime_deps"
      EnsureRuntimeDeps.install!
      true
    end
  end

if yeptris_loadable
  require "teptris"
else
  # the top-level entry requires teptris/schema, which requires
  # yeptris: load the TOML face the way the native bundle needs it
  require "teptris/error"
  require "teptris/teptris_native_#{maj}_#{min}"
  require "teptris/toml"
end

# The native face must have ACTIVATED, not merely shipped (issue #233).
# This lane is the family co-load order — yeptris (the runtime
# dependency) loads first — and MRI dlopens every extension RTLD_GLOBAL
# before calling the Init symbol it derives from the file basename. With
# the pre-rename "native_<major>_<minor>" name, a sibling gem's init
# could answer for this gem's require, which returns true while defining
# nothing: the bundle file is present, the require succeeds, and the
# first load dies on a missing constant. Assert the module, and assert
# the feature that supplied it is the gem-namespaced one.
unless defined?(::TeptrisExt)
  raise "native face INACTIVE: TeptrisExt is not defined after requiring " \
        "the binding (the bundle shipped but its Init symbol did not " \
        "run — issue #233)"
end

bundle = "teptris/teptris_native_#{maj}_#{min}"
unless $LOADED_FEATURES.any? { |f| f.include?("/#{bundle}") }
  raise "native face loaded from the wrong feature: no #{bundle} in " \
        "$LOADED_FEATURES"
end
# scoped to THIS gem's path: a sibling gem may still ship its own
# un-namespaced bundle (yeptris/leptris rename on their own trains)
legacy = $LOADED_FEATURES.grep(%r{/teptris/native_\d+_\d+})
unless legacy.empty?
  raise "native face loaded a family-shared bundle name #{legacy.inspect} " \
        "(the glibc RTLD_GLOBAL collision — issue #233)"
end
puts "native face: ACTIVE (#{bundle})"

src = <<~TOML
  i = 1
  s = "x"
  d = 1979-05-27
  o = 1979-05-27T07:32:00-07:00
  [t]
  k = 1.5
  arr = [1, 2, {n = 3}]
TOML

doc = Teptris::TOML.load(src)
raise "int" unless doc["i"] == 1
raise "str" unless doc["s"] == "x"
raise "date" unless doc["d"] == Date.new(1979, 5, 27)
raise "tz" unless doc["o"].utc_offset == -25_200
raise "nested" unless doc["t"]["arr"].last["n"] == 3
raise "round" unless Teptris::TOML.load(Teptris::TOML.dump(doc)) == doc

# the error path: dumping an unsupported value raises Teptris::Error
# (rb_raise over the binding's own class). A broken ext binary crashes
# the process HERE instead of raising — the mingw-ucrt ruby-4.0 PGO
# miscompile shipped in 0.3.6.1 slipped through a smoke without this.
begin
  Teptris::TOML.dump("k" => Object.new)
  raise "err-path: dump of an unsupported value did not raise"
rescue Teptris::Error => e
  raise "err-path: wrong error class" unless e.message.include?("cannot dump")
end

# schema violations ride Yeptris::JSON (the runtime dependency): a
# missing or broken yeptris install fails HERE, on every platform lane
# where yeptris loads. The mswin lane skips it until yeptris ships an
# mswin route (see the top).
if yeptris_loadable
  schema = Teptris::Schema.compile('{"properties":{"i":{"type":"integer"}}}')
  raise "schema: valid doc rejected" unless schema.valid?("i = 1\n")

  bad = schema.validate("i = \"x\"\n")
  raise "schema: violations" unless bad.length == 1 && bad[0].path == "i"
else
  puts "schema face: SKIPPED on #{RUBY_PLATFORM} — yeptris (runtime " \
       "dependency) has no mswin route yet (issue #257); the TOML face " \
       "above is this lane's coverage"
end

puts "OK #{RUBY_VERSION} #{RUBY_PLATFORM} engine=#{Teptris::TOML.engine_version}"

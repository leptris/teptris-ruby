# frozen_string_literal: true

# JRuby has no C headers and cannot build C extensions (issue #249).
# The extension is MRI-only by design and lib/teptris.rb raises its
# documented LoadError when the native bundle is absent — so write the
# no-op Makefile RubyGems drives (default target, install, clean) and
# let `gem install` succeed; `require "teptris"` still fails loudly.
if RUBY_ENGINE == "jruby"
  File.write("Makefile", "all:\ninstall:\nclean:\n")
  exit 0
end

require "mkmf"

# one hash build per table on the Ruby 3.x line that has the bulk
# insert (materialize.c falls back to rb_hash_aset without it)
have_func("rb_hash_bulk_insert", "ruby.h")

# Two modes:
# - archive mode (precompiled platform gems): --with-teptris-libdir
#   points at the cmake-built static archive; everything else links
#   from it. One self-contained teptris_ext artifact per platform, no
#   soname/rpath/dylib-chain distribution to get wrong (issue #38 —
#   0.2.17's linux/mingw gems shipped the ext without the
#   libteptris.so.0 soname it linked).
# - source mode (the ruby-platform gem): the engine tree is vendored
#   at engine/ and mkmf compiles it together with the ext — no cmake,
#   no archive. The ext is still mandatory: a platform without a C
#   toolchain fails the install instead of silently degrading.
eng = File.expand_path("engine", __dir__)
archive_mode = !File.file?(File.join(eng, "src/include/teptris/teptris.h"))
if archive_mode
  libdir = with_config("teptris-libdir") || ENV["TEPTRIS_LIBDIR"] ||
           File.dirname(ENV["TEPTRIS_LIB_PATH"].to_s)
  # mingw/unix cmake emits libteptris.a; MSVC emits teptris.lib (under
  # the multi-config generator's Release/ subdir)
  archive = Dir.glob("#{libdir}/libteptris*.a").first ||
            Dir.glob("#{libdir}/libteptris*.lib").first ||
            Dir.glob("#{libdir}/teptris.lib").first ||
            Dir.glob("#{libdir}/{Release,Debug,RelWithDebInfo,MinSizeRel}/libteptris*.a").first ||
            Dir.glob("#{libdir}/{Release,Debug,RelWithDebInfo,MinSizeRel}/libteptris*.lib").first ||
            Dir.glob("#{libdir}/{Release,Debug,RelWithDebInfo,MinSizeRel}/teptris.lib").first
  abort "libteptris static archive not found under #{libdir}" unless archive
  inc = with_config("teptris-include") || ENV["TEPTRIS_INCLUDE"] ||
        File.expand_path("../../../teptris/src/include", __dir__)
  abort "teptris headers not found (#{inc})" unless File.file?(File.join(inc, "teptris/teptris.h"))
  $INCFLAGS << " -I#{inc}"
else
  $INCFLAGS << " -I#{eng}/src -I#{eng}/src/include"
  sources = ["materialize.c"] + Dir["engine/src/teptris/**/*.c"].sort
  if RbConfig::CONFIG["OBJEXT"] == "o"
    $srcs = sources
    # link rule must carry the subdir paths (mkmf keeps them as given
    # when OBJEXT is "o", and GNU make's .c.o suffix rule compiles the
    # engine's nested sources)
    $objs = $srcs.map { |s| s.sub(/\.c\z/, ".o") }
  else
    # mswin (OBJEXT "obj", nmake): mkmf flattens $objs to basenames and
    # only emits inference rules for the directories in $VPATH, so
    # nested engine sources are never compiled unless their dirs are
    # searchable. The engine has no duplicate basenames (issue #249):
    # pass basenames and add the engine dirs to $VPATH — create_makefile
    # expands them into {$(srcdir)/engine/...}.c.obj: inference rules.
    dirs = sources.map { |s| File.dirname(s) }.uniq.reject { |d| d == "." }.sort
    $VPATH.concat(dirs.map { |d| "$(srcdir)/#{d}" })
    $srcs = sources.map { |s| File.basename(s) }
    $objs = $srcs.map { |s| s.sub(/\.c\z/, ".#{RbConfig::CONFIG["OBJEXT"]}") }
  end
end
# On ELF/Mach-O, ruby symbols resolve from the running Ruby process
# (macOS: dynamic_lookup; ELF shared objects allow undefined syms).
# On Windows (mingw AND mswin) the .so MUST link the ruby DLL import
# lib — symbols do not resolve at load otherwise.
win = RUBY_PLATFORM =~ /(mingw|mswin)/
$LIBS = $LIBS.sub("-lruby", "") unless win
$DLDFLAGS << " -Wl,-undefined,dynamic_lookup" if RUBY_PLATFORM =~ /darwin/
if archive_mode
  # Link the whole archive: every teptris symbol lands inside the ext.
  $LDFLAGS << " #{archive}"
end
# the native-layer contract (issue #197): one DOT-FREE bundle name
# per ruby minor, GEM-NAMESPACED (issue #233) -
# teptris_native_<major>_<minor> - with MRI deriving the Init symbol
# from the basename. The gem prefix is load-bearing: MRI dlopens every
# extension RTLD_GLOBAL and calls the Init symbol it derives from the
# file name, so leptris, yeptris and this gem all shipping
# "native_<major>_<minor>" exported ONE symbol name between them. On
# glibc the first-loaded gem's init answers for every later gem's
# require - which returns true while defining nothing, so the later
# gem's native module never appears and its face dies on first use
# with no LoadError and no warning. The C source gets the symbol via
# -D (the compiled name must match the file per minor)
# the ext-only train loop builds every minor under ONE running
# ruby - the bundle NAME comes from the loop's target (env), the
# default is the running ruby itself
bundle = ENV["TEPTRIS_BUNDLE_MINOR"] ||
         "#{RbConfig::CONFIG["MAJOR"]}_#{RbConfig::CONFIG["MINOR"]}"
$defs << "-DTEPTRIS_INIT_SYMBOL=Init_teptris_native_#{bundle}"
create_makefile "teptris/teptris_native_#{bundle}"

# mkmf buries the absolute builder libruby path in librubyarg_shared;
# blank the variable DEFINITIONS in the generated Makefile so any
# spelling dies — Ruby symbols come from the running process
# (dynamic_lookup on macOS, undefined-allowed on ELF). Not on Windows:
# the import-lib link binds the ruby DLL by name.
unless win
  makefile = File.read("Makefile")
  makefile.gsub!(/^LIBRUBYARG_SHARED = .*$/, "LIBRUBYARG_SHARED =")
  makefile.gsub!(/^LIBRUBYARG_STATIC = .*$/, "LIBRUBYARG_STATIC =")
  makefile.gsub!(/^LIBRUBY = .*$/, "LIBRUBY =")
  makefile.gsub!(%r{(^|\s)\S*libruby[\w./-]*}, "")
  File.write("Makefile", makefile)
end

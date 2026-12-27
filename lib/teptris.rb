# frozen_string_literal: true

require "date"

require_relative "teptris/version"
require_relative "teptris/supported"
require_relative "teptris/error"
require_relative "teptris/descriptor"
require_relative "teptris/toml"
require_relative "teptris/diagnostics"
require_relative "teptris/schema"

# The native-layer contract (issue #197): one DOT-FREE bundle per
# ruby minor, FLAT under lib/teptris/ — and GEM-NAMESPACED
# (issue #233): teptris_native_<major>_<minor> — so coexistence across
# minors is exact and a wrong-minor load is structurally impossible
# (the compiled-in RString layout changed in 3.2 — the 3.1 segfault
# class; no unversioned fallback, ever). The gem prefix is load-bearing
# on its own: MRI dlopens every extension RTLD_GLOBAL and derives the
# Init symbol from the file basename, so the family's three gems all
# shipping "native_<major>_<minor>" exported one symbol name between
# them — on glibc the first-loaded gem's init answered for every later
# gem's require, which returned true while defining nothing (this gem's
# native module then never appeared: yeptris is required first by
# teptris/schema, so that was this gem's own default load order). The
# native extension IS the binding — minors without a prebuilt cell
# ship via the source gem, which compiles AT INSTALL under the same
# name (extconf targets teptris/teptris_native_<maj>_<min>, so the
# installed bundle lands on the load path under the identical require
# string).
maj = RbConfig::CONFIG["MAJOR"]
min = RbConfig::CONFIG["MINOR"]
begin
  require "teptris/teptris_native_#{maj}_#{min}"
rescue LoadError
  raise LoadError,
        "teptris native extension for ruby #{RUBY_VERSION} not found " \
        "(#{RUBY_PLATFORM}; no fallback by design — install the source " \
        "gem: gem install teptris --platform ruby)"
end

module Teptris
  TEPTRIS_OK = 0
end

#!/bin/sh
# Install teptris's runtime dependencies (yeptris + its ffi) for one
# musl platform inside a CI container once the gem is published.
# RubyGems on a musl local falls through to the glibc gem (probe-
# verified on 3.5.22), so the platform gem files are fetched
# explicitly and installed locally, bypassing matching.
#
# s390x-linux-musl has no native yeptris or ffi gem: both build from
# source (the image must carry gcc + cmake).
#
#   sh scripts/ci_install_musl_deps.sh <teptris-gem-platform>
set -eu

platform="$1"
deps=/tmp/teptris-deps
mkdir -p "$deps"
cd "$deps"

case "$platform" in
  x86_64-linux-musl)
    yeptris_platform=x86_64-linux-musl
    ffi_platform=x86_64-linux-musl ;;
  aarch64-linux-musl)
    yeptris_platform=aarch64-linux-musl
    ffi_platform=aarch64-linux-musl ;;
  arm-linux-musl)
    yeptris_platform=arm-linux-musleabihf
    ffi_platform=arm-linux-musl ;;
  s390x-linux-musl)
    yeptris_platform=
    ffi_platform= ;;
  *)
    echo "ci_install_musl_deps: no dependency mapping for $platform" >&2
    exit 1 ;;
esac

if [ -n "$yeptris_platform" ]; then
  gem fetch yeptris --platform "$yeptris_platform"
  gem fetch ffi --platform "$ffi_platform"
  gem install ./ffi-*.gem --local --no-document
  gem install ./yeptris-*.gem --local --no-document
else
  # the version constraint mirrors teptris.gemspec
  gem install yeptris -v '~> 0.6.51' --platform ruby --no-document
fi

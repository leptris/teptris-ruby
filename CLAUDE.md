# CLAUDE.md — teptris-ruby

## Mission

Be the best TOML parser and builder ever made — in C, Ruby, Rust, and
JS — measured, not claimed. This binding's bar, and the family
ledger/plan, live in the engine's
[BEST-EVER.md](https://github.com/leptris/teptris/blob/main/BEST-EVER.md).
"At parity" or "unmeasured" is an open gap.

## Operating laws (this binding)

- Version = `{engine version}.{binding iteration}` (current: 0.3.44.0 =
  engine 0.3.44, iteration 0). The engine pin is
  `LIBTEPTRIS_VERSION` in the `Rakefile` — **a version bump moves the
  pin in the same PR**.
- glibc platform gems publish as `*-linux-gnu` (`x86_64-linux-gnu`,
  `aarch64-linux-gnu`, `arm-linux-gnu`, `powerpc64le-linux-gnu`,
  `s390x-linux-gnu`): a bare `-linux` platform also matches musl
  locals in rubygems' `Gem::Platform#===`, so musl resolution picked
  the glibc gem.
- A new Ruby minor's ext is compiled by ITS OWN interpreter in the
  `build` job, never by renaming a first-minor build
  (`TEPTRIS_BUNDLE_MINOR`): `rb_data_type_t` changed layout in 4.1 and
  a 3.3-compiled `teptris_native_4_1` raised "Embeddable TypedData must
  be freed immediately" / segfaulted at exit while `TOML.load` looked
  healthy.
- The per-minor bundle is GEM-NAMESPACED — `lib/teptris/
  teptris_native_<major>_<minor>.<dlext>`, `Init_teptris_native_<major>
  _<minor>` (issue #233). MRI derives the Init symbol from the file
  basename and dlopens every extension `RTLD_GLOBAL`, so an
  un-prefixed `native_<minor>` is answerable by a sibling gem's init on
  glibc: the require returns true while defining nothing and the native
  face dies on first use, silently. Never ship a bundle whose basename
  another gem could own; the name SSOT is `ext/teptris_ext/extconf.rb`
  (`create_makefile` + `TEPTRIS_INIT_SYMBOL`), and
  `spec/native_co_load_spec.rb` pins both the spelling and the family
  co-load order.
- Verify every 4.1 ext on the runtime kind that compiled it.
  `ruby/setup-ruby` `4.1` is 4.1.0 final (host builds since v1.350.0;
  the Windows ucrt RubyInstaller 4.1.0 since v1.352.0 — RubyInstaller-
  4.1.0-1, 2026-12-26) and compiles the darwin and Windows ucrt exts
  from GA headers (no `ruby_abi_version`); the linux (gnu + musl +
  qemu) cells compile inside `ruby:4.1-rc*` (4.1.0-preview2 — dev
  builds whose `RUBY_DLN_CHECK_ABI` rejects GA-compiled exts) and the
  shared workflow's verify-gems uses the same resolved image per cell,
  so every 4.1 ext verifies on the runtime kind that compiled it.
  Docker Hub's stable `ruby:4.1` tags were blocked on Ruby 4.1.0 not
  compiling on Alpine (docker-library/ruby#541, merged 2026-12-26 —
  the tags publish after docker-library's rebuild); the shared
  `resolve-toolchain` action falls back to the rc tag only while no
  stable tag exists and retires itself when they land. Never
  `gem install --force` in a verify cell: it bypasses
  `required_ruby_version` and on 4.1 pulls ffi's ineligible prebuilt
  gem (no `4.1/ffi_c`).
- Keep `ruby/setup-ruby` at the floating `@v1` tag — never pin it to a
  version or a SHA (owner rule: `@v1` tracks the newest ruby list,
  e.g. 4.1.0 the day it shipped).
- The platform list, per-platform minor map and gnu glibc floors are
  the SSOT in `lib/teptris/supported.rb` (`Teptris::Supported`:
  `platforms`, `minors_for`, `minors_map`, `glibc_floor_for`). The
  shared org release workflow reads them through its plan job; never
  inline a platform, minor or floor list in a workflow or the
  Rakefile (`rake gem:pack:<platform>` tasks derive from it).
- Runtime dependency: `yeptris` (the family's YAML+JSON engine). Schema
  violations JSON is read with `Yeptris::JSON` (no `json` gem); it
  loads at require time — Kernel#require cannot run in a non-main
  Ractor on ruby 3.3, and Schema must stay Ractor-safe there.
- Releases: dispatch `release.yml` (a thin caller of the org-owned
  `leptris/.github/.github/workflows/native-gem-release.yml` — bump,
  plan, resolve-toolchain, build, assemble, verify-gems, publish, all
  shared). EMPTY `next_version` tags the current VERSION; the bump
  lands on main first, RubyGems OIDC, GitHub Release with gem assets.
  `release-dryrun.yml` rehearses the matrix on release-machinery PRs
  with `publish: false`; `gem-smoke.yml` runs on `workflow_run:
  [release]`. The shared workflow calls `rake compile`, `rake
  native:ext`, `rake gem:pack:<platform>`, `rake gem:source` and
  `scripts/gem_smoke.rb`/`gem_verify.rb` (the contract in
  `leptris/.github/docs/ruby-native-release.md`).
- Windows Ruby 4.1: the ucrt gems carry `teptris_native_4_1` (x64-mingw-ucrt
  3.1–4.1, aarch64-mingw-ucrt 3.4–4.1) built with the RubyInstaller
  4.1.0 ucrt toolchain, and `x64-mswin64` carries the MSVC (mswin) build
  of 4.1 (ruby/setup-ruby `mswin-4.1`; issue #257). CI runs
  windows-latest and windows-11-arm ruby 4.1 legs plus a `mswin-4-1` leg
  that compiles, packs `x64-mswin64` and smokes the native face; yeptris
  has no mswin route yet, so `require "teptris"` (schema) stays blocked
  there and `scripts/roundtrip_assertions.rb` asserts the TOML face only.
  Every Windows build takes the plain no-PGO build — the rule lives in
  the Rakefile (the mingw two-stage PGO flow miscompiles dump_scalar's
  raise path).
- Every release is gated by a published-gem smoke: install from
  rubygems, `Teptris::TOML.load`, the 601-deep plan probe
  (`TeptrisExt.plan_build(rows, first_row)` with `[name, kind, sub]`
  triples must reject with `Teptris::Error`), and zero bytes on
  stdout/stderr.
- API shape mirrors `tomlib` (`Teptris::TOML.load/safe_load/dump`);
  the native extension IS the binding — no fallback, ever.
- Bench doctrine: vs the best native competitor (tomlrb head-to-head
  is an open ledger gap), best-of-≥40, numbers carry date+host.
- All changes through PRs (rebase-merge); specs + armhf/qemu lanes
  gate the merge.

# frozen_string_literal: true

require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"
require_relative "spec_helper"

# The install-time extconf contract (issue #249).
#
# - JRuby has no C headers and cannot build C extensions: the source
#   gem must install (a no-op Makefile for the targets RubyGems drives)
#   and leave `require "teptris"` to raise its documented LoadError.
# - Windows mswin (OBJEXT "obj"): mkmf flattens $objs to basenames and
#   emits an inference rule per $VPATH directory only. The engine's
#   nested sources must reach $VPATH or nmake compiles just
#   materialize.c and the link fails on api.obj, dom.obj, ...
RSpec.describe "extconf.rb install-time contract" do
  root = File.expand_path("..", __dir__)
  extconf_src = File.join(root, "ext/teptris_ext/extconf.rb")

  # A synthetic source-mode ext layout: materialize.c beside the
  # vendored engine tree (extconf detects source mode by teptris.h).
  def stage_ext(dir, extconf_src)
    FileUtils.cp(extconf_src, File.join(dir, "extconf.rb"))
    FileUtils.mkdir_p(File.join(dir, "engine/src/include/teptris"))
    FileUtils.mkdir_p(File.join(dir, "engine/src/teptris/parse"))
    File.write(File.join(dir, "materialize.c"), "")
    File.write(File.join(dir, "engine/src/include/teptris/teptris.h"), "")
    File.write(File.join(dir, "engine/src/teptris/api.c"), "")
    File.write(File.join(dir, "engine/src/teptris/parse/parser.c"), "")
  end

  # Bundler's RUBYOPT/-rbundler/setup has no business in the extconf child.
  def child_env
    env = ENV.keys.grep(/\A(?:BUNDLE_|BUNDLER)/).to_h { |key| [key, nil] }
    env["RUBYOPT"] = nil
    env
  end

  # Run extconf.rb in a child with the given RbConfig overrides applied
  # before mkmf loads, and return the generated Makefile.
  def run_extconf(dir, overrides: "", env: child_env)
    script = <<~RUBY
      require "rbconfig"
      #{overrides}
      load #{File.join(dir, "extconf.rb").inspect}
    RUBY
    out, err, status = Open3.capture3(env, RbConfig.ruby, "-e", script, chdir: dir)
    expect(status.success?).to be(true), "extconf failed:\n#{out}\n#{err}"
    expect(err).to eq("")
    File.read(File.join(dir, "Makefile"))
  end

  it "writes a no-op Makefile on JRuby so gem install succeeds" do
    Dir.mktmpdir("teptris-extconf-jruby-") do |dir|
      stage_ext(dir, extconf_src)
      script = <<~RUBY
        Object.send(:remove_const, :RUBY_ENGINE)
        RUBY_ENGINE = "jruby"
        load #{File.join(dir, "extconf.rb").inspect}
      RUBY
      out, err, status = Open3.capture3(child_env, RbConfig.ruby, "-e", script, chdir: dir)
      expect(status.success?).to be(true), "extconf failed:\n#{out}\n#{err}"
      expect(err).to eq("")
      # the targets RubyGems' ExtConfBuilder drives: default (all),
      # install, clean — all empty so they succeed on GNU make and nmake
      expect(File.read(File.join(dir, "Makefile")))
        .to eq("all:\ninstall:\nclean:\n")
      # mkmf never ran: no conftest/mkmf.log side effects
      expect(Dir[File.join(dir, "conftest*"), File.join(dir, "mkmf.log")]).to be_empty
    end
  end

  it "puts the engine directories in VPATH and basenames in OBJS on mswin (OBJEXT obj)" do
    Dir.mktmpdir("teptris-extconf-mswin-") do |dir|
      stage_ext(dir, extconf_src)
      overrides = <<~RUBY
        RbConfig::CONFIG["OBJEXT"] = "obj"
        RbConfig::MAKEFILE_CONFIG["OBJEXT"] = "obj"
        RbConfig::MAKEFILE_CONFIG["COMPILE_RULES"] = "{$(*VPATH*)}.%s.%s: .%s.%s:"
      RUBY
      makefile = run_extconf(dir, overrides: overrides)
      vpath = makefile[/^VPATH = .*$/]
      expect(vpath).to include("$(srcdir)/engine/src/teptris")
      expect(vpath).to include("$(srcdir)/engine/src/teptris/parse")
      expect(makefile).to include("{$(srcdir)/engine/src/teptris}.c.obj:")
      expect(makefile).to include("{$(srcdir)/engine/src/teptris/parse}.c.obj:")
      expect(makefile).to match(/^OBJS = materialize\.obj api\.obj parser\.obj$/)
    end
  end

  it "keeps the nested object paths on Unix/mingw (OBJEXT o)" do
    Dir.mktmpdir("teptris-extconf-unix-") do |dir|
      stage_ext(dir, extconf_src)
      overrides = <<~RUBY
        RbConfig::CONFIG["OBJEXT"] = "o"
        RbConfig::MAKEFILE_CONFIG["OBJEXT"] = "o"
        RbConfig::MAKEFILE_CONFIG["COMPILE_RULES"] = ".%s.%s:"
      RUBY
      makefile = run_extconf(dir, overrides: overrides)
      vpath = makefile[/^VPATH = .*$/]
      expect(vpath).not_to include("engine")
      expect(makefile).to match(
        %r{^OBJS = materialize\.o engine/src/teptris/api\.o engine/src/teptris/parse/parser\.o$}
      )
    end
  end
end

# frozen_string_literal: true

# The shared org verify-gems lane installs the assembled gem with
# `gem install --local <gemfile> --force` (--force skips dependency
# resolution) and the published-gem smoke's musl branch installs the
# fetched .gem file with --local. teptris's one runtime dependency
# (yeptris, the family's YAML+JSON engine, which pulls ffi) is ensured
# here when a lane left it missing, so scripts/gem_smoke.rb and
# scripts/gem_verify.rb can require the installed binding on every
# cell.
module EnsureRuntimeDeps
  module_function

  def install!
    begin
      Gem::Specification.reset
      require "yeptris"
    rescue LoadError => first
      # not loadable yet — install the runtime dependency and retry
      begin
        install_yeptris
        Gem::Specification.reset
        require "yeptris"
      rescue LoadError => e
        abort "ensure_runtime_deps: yeptris is still not loadable after " \
              "install (#{e.message}; first failure: #{first.message})"
      end
    end
  end

  def install_yeptris
    musl? ? install_musl : install_platform
  end

  def musl?
    RUBY_PLATFORM.include?("musl") || File.exist?("/etc/alpine-release")
  end

  def musl_platform
    cpu = RbConfig::CONFIG["host_cpu"].to_s
    case cpu
    when /x86_64/ then "x86_64-linux-musl"
    when /aarch64|arm64/ then "aarch64-linux-musl"
    when /arm/ then "arm-linux-musl"
    when /s390x/ then "s390x-linux-musl"
    end
  end

  # Alpine images that ran the verify container carry build-base and
  # cmake already; the dependency build (ffi from source on ruby 4.1,
  # yeptris from source on s390x-musl) also wants linux-headers. The
  # container is disposable — install what is missing quietly.
  def ensure_alpine_build_tools!
    return unless File.exist?("/etc/alpine-release")
    return unless Process.uid.zero?
    return unless system("sh", "-c", "command -v apk >/dev/null 2>&1")

    system("apk", "add", "--no-cache", "build-base", "linux-headers", "cmake", "make",
           out: File::NULL, err: File::NULL)
  end

  def install_musl
    ensure_alpine_build_tools!
    platform = musl_platform
    if platform.nil?
      cpu = RbConfig::CONFIG["host_cpu"].inspect
      raise "ensure_runtime_deps: no yeptris mapping for musl cpu #{cpu}"
    end
    script = File.expand_path("ci_install_musl_deps.sh", __dir__)
    ok = system("sh", script, platform, chdir: File.expand_path("..", __dir__))
    raise "ensure_runtime_deps: ci_install_musl_deps.sh #{platform} failed" unless ok

    true
  end

  def yeptris_requirement
    spec = Gem::Specification.find_by_name("teptris")
    dep = spec.dependencies.find { |d| d.type == :runtime && d.name == "yeptris" }
    dep ? dep.requirement.to_s : "~> 0.6.51"
  rescue Gem::MissingSpecError
    "~> 0.6.51"
  end

  def install_platform
    requirement = yeptris_requirement
    # PLATFORM (the platform under test, exported by the shared
    # verify/smoke lanes) pins the dependency to the matching platform
    # gem: on Ruby 3.0-3.2 an unpinned install inside a glibc container
    # can resolve the dependency's musl variant (RubyGems parses both
    # linux platforms as version-nil "linux").
    platform = ENV["PLATFORM"].to_s
    pin = platform.empty? ? [] : ["--platform", platform]
    attempts = 0
    success = false
    until success || attempts >= 3
      attempts += 1
      success = system(RbConfig.ruby, "-S", "gem", "install", "yeptris",
                       "-v", requirement, *pin, "--no-document",
                       out: File::NULL, err: File::NULL)
      sleep(5) unless success
    end
    raise "ensure_runtime_deps: gem install yeptris -v '#{requirement}' failed" unless success

    true
  end
end

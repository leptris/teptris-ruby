# frozen_string_literal: true

require_relative "error"

# The multi-error face of Teptris::TOML (engine 0.3.40, issue #249).
module Teptris::TOML
  class << self
    # Every error the engine's recovery pass confirms, in source order,
    # as Teptris::Diagnostic objects ([] = valid). load/safe_load keep
    # raising the first error (the tomlib contract). strict: :toml_1_0
    # applies the strict TOML 1.0 grammar (the TOML 1.1 extensions are
    # reported as diagnostics too); nil = the permissive default.
    def validate(toml, strict: nil)
      raise ArgumentError, "input must be a String" unless toml.is_a?(String)

      _validate_strict!(strict)
      raw = if strict.nil?
              TeptrisExt.diagnostics(toml)
            else
              TeptrisExt.diagnostics(toml, { strict_toml_1_0: true })
            end
      raw.map { |h| Teptris::Diagnostic.new(h) }
    end
  end
end

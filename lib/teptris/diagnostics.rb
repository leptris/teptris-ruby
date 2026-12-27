# frozen_string_literal: true

require_relative "error"

# The multi-error face of Teptris::TOML (engine 0.3.40, issue #249).
module Teptris::TOML
  class << self
    # Every error the engine's recovery pass confirms, in source order,
    # as Teptris::Diagnostic objects ([] = valid). load/safe_load keep
    # raising the first error (the tomlib contract).
    def validate(toml)
      raise ArgumentError, "input must be a String" unless toml.is_a?(String)

      TeptrisExt.diagnostics(toml).map { |h| Teptris::Diagnostic.new(h) }
    end
  end
end

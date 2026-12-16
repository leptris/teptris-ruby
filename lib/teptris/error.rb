# frozen_string_literal: true

module Teptris
  class Error < StandardError; end

  class ParseError < Error
    attr_reader :line, :column
    # E5: machine-readable byte-offset range of the offending position
    # as [start, end] — point spans carry start == end
    attr_reader :span
    # batch context: load_batch/load_slice set this to the 0-based
    # position of the failing document in the batch
    attr_accessor :index

    def initialize(message, line = 0, column = 0, span = nil)
      @line = line
      @column = column
      @span = span || [0, 0]
      super(message)
    end
  end
end

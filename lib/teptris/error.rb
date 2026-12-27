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

  # One statement span from a load_doc document's source map (issue
  # #250): UTF-8 byte offsets into the source (start/end: the
  # statement's bytes; key_start/key_end: the key text; value_start/
  # value_end: the value bytes of a key/value line) and the 1-based
  # line/column of the statement's first byte. The key is the dotted
  # path text as written (nil for a comment).
  class Span
    attr_reader :kind, :start, :end, :line, :column, :key,
                :key_start, :key_end, :value_start, :value_end

    def initialize(hash)
      @kind = hash[:kind]
      @start = hash[:start]
      @end = hash[:end]
      @line = hash[:line]
      @column = hash[:column]
      @key = hash[:key]
      @key_start = hash[:key_start]
      @key_end = hash[:key_end]
      @value_start = hash[:value_start]
      @value_end = hash[:value_end]
    end

    def keyvalue?
      @kind == :keyvalue
    end
  end

  # One engine diagnostic from Teptris::TOML.validate (issue #249):
  # status, 1-based line/column, message and the E5 [start, end] byte
  # offset span.
  class Diagnostic
    attr_reader :status, :line, :column, :message, :span

    def initialize(hash)
      @status = hash[:status]
      @line = hash[:line]
      @column = hash[:column]
      @message = hash[:message]
      @span = hash[:span]
    end
  end
end

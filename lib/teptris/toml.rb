# frozen_string_literal: true

require "date"

require_relative "error"

require_relative "version"

# API shape mirrors the tomlib gem: load/dump, String keys, and the
# tomlib datetime contract (Time with zone for offset datetimes, local
# Time for local datetimes, Date for dates, String "HH:MM:SS" for
# local times).
module Teptris::TOML
  class << self
    def load(toml, strict: nil)
      raise ArgumentError, "input must be a String" unless toml.is_a?(String)

      # the default path is the hot one: skip the validation helper's
      # extra frame on every load
      return TeptrisExt.load(toml) if strict.nil?
      raise ArgumentError, "strict must be :toml_1_0 or nil" unless strict == :toml_1_0

      TeptrisExt.load(toml, { strict_toml_1_0: true })
    end

    # Parse into a RETAINED engine document (an opaque TeptrisExt::Doc
    # handle; no Ruby objects are materialized). Pair with dump_doc for
    # a roundtrip that runs entirely at C speed - reserialization of
    # an unchanged document skips both Ruby-object walks. The doc owns
    # a private copy of the input: its values are views into it, so
    # mutating the source string afterwards is invisible (and the doc
    # keeps the copy alive).
    #
    # The handle also carries the source map (Doc#sourcemap, Doc#span),
    # the read-only path lookup (Doc#get) and the CST mutation face
    # (Doc#set_value, Doc#table_set, Doc#table_remove, Doc#rename_key,
    # Doc#remove_table, Doc#array_append, Doc#emit_preserving) — the
    # format-preserving edit path; pair with dump_preserving. Paths are
    # resolved by the engine's TOML path grammar (bare/quoted key
    # components and 0-based decimal array indices).
    def load_doc(toml, strict: nil)
      raise ArgumentError, "input must be a String" unless toml.is_a?(String)

      _validate_strict!(strict)
      return TeptrisExt.load_doc(toml) if strict.nil?

      TeptrisExt.load_doc(toml, { strict_toml_1_0: true })
    end

    # Emit a load_doc() document at C speed (canonical TOML).
    def dump_doc(doc)
      TeptrisExt.dump_doc(doc)
    end

    # Format-preserving CST emit (engine 0.3.41+): the document's
    # original source bytes with only the mutations applied through
    # doc.set_value / doc.table_set / doc.table_remove /
    # doc.array_append spliced in — comments, blank lines, indentation,
    # spacing and CRLF endings survive on every untouched statement.
    # Raises Teptris::Error when the document has no source or an
    # inserted key has no statement to anchor to.
    def dump_preserving(doc)
      TeptrisExt.dump_preserving(doc)
    end

    # Safe-load shaped entry point for frameworks: permitted_classes
    # restricts datetime materialization (raise when a value would
    # materialize an unpermitted class); datetime_policy :string keeps
    # every datetime kind as its canonical ISO string instead.
    def safe_load(toml, permitted_classes: nil, datetime_policy: :native,
                  strict: nil)
      unless %i[native string].include?(datetime_policy)
        raise ArgumentError, "datetime_policy must be :native or :string"
      end

      _validate_strict!(strict)

      # @type var opts: Hash[Symbol, untyped]
      opts = {}
      opts[:string_datetimes] = true if datetime_policy == :string
      opts[:strict_toml_1_0] = true if strict == :toml_1_0
      if permitted_classes && datetime_policy == :native
        permitted = permitted_classes + [:__scalar]
        opts[:forbid_time] = true unless permitted.include?(Time)
        opts[:forbid_date] = true unless permitted.include?(Date)
      end
      load(toml) if opts.empty?
      TeptrisExt.load(toml, opts)
    end

    # Lazy load: returns a wrapper that parses eagerly (one pass)
    # but materializes host objects only along the paths actually
    # accessed. Same datetime contract as load; to_h/to_a flatten to
    # the eager shape.
    def load_lazy(toml)
      raise ArgumentError, "input must be a String" unless toml.is_a?(String)

      TeptrisExt.load_lazy(toml)
    end

    # Many-small batch path (teptris-ruby#108 ask 3): parse N inputs
    # in one C call, share the safe_load/datetime_policy options
    # struct across the batch, return one eager Hash per document.
    # Same datetime contract as load. A failing document raises
    # Teptris::ParseError carrying the first failure's line/column.
    def load_batch(tomls, safe_load: nil, datetime_policy: :native,
                   threads: 1)
      _validate_batch!(tomls, safe_load, datetime_policy)
      opts = _safe_load_opts(safe_load, datetime_policy)
      return TeptrisExt.load_batch(tomls, opts) if threads <= 1

      # threads > 1: slice across Ruby threads. The C parse releases
      # the GVL, so parses overlap; materialization serializes on the
      # GVL. Contiguous slices keep error order deterministic: the
      # lowest-index failure raises after all threads join.
      n = tomls.size
      threads = [threads, n].min
      return TeptrisExt.load_batch(tomls, opts) if threads <= 1

      # load_slice releases the GVL once per slice (no per-document
      # ping-pong) and shares one key cache across its documents.
      # Repeated objects are dup'd once each HERE: a repeat landing in
      # two slices would double-lock across threads (the slice-level
      # guard cannot see across slices); frozen dup'ing is C-side.
      # compare_by_identity: object-identity keys without the
      # object_id indirection (same dup-once contract, less aliasing)
      # @type var seen: Hash[Object, bool]
      seen = {}
      seen.compare_by_identity
      tomls = tomls.map do |s|
        next s.dup if seen[s]

        seen[s] = true
        s
      end
      per = (n.to_f / threads).ceil
      results = Array.new(n)
      # @type var first_error: [Integer, untyped]?
      first_error = nil
      mutex = Mutex.new
      threads.times.map do |ti|
        Thread.new(ti) do |i|
          base = i * per
          slice = tomls[base, per] || []
          begin
            loaded = TeptrisExt.load_slice(slice, opts)
            slice.each_with_index { |_, j| results[base + j] = loaded[j] }
          rescue StandardError => e
            mutex.synchronize do
              first_error ||= [base, e]
            end
          end
        end
      end.each(&:join)
      raise_batch_error!(first_error) if first_error
      results
    end

    # the slice's error is slice-local (its message and @index count
    # from the slice's first document); translate both to batch-global
    def raise_batch_error!(first_error)
      return unless first_error

      base, err = first_error
      return unless err

      global = (base || 0) + (err.index || 0)
      text = err.message.sub(/\Adocument \d+: /, "")
      wrapped = Teptris::ParseError.new("document #{global}: #{text}",
                                        err.line, err.column, err.span)
      wrapped.index = global
      raise wrapped
    end

    # Lazy twin of load_batch: parse N inputs eagerly, hand back an
    # Array of Lazy wrappers — materialization happens only on access.
    # Same per-doc error semantics as load_lazy (first failure raises).
    def load_lazy_batch(tomls)
      _validate_batch!(tomls, nil, :native)
      TeptrisExt.load_lazy_batch(tomls)
    end

    # Many-small path with file paths: read each file, then call
    # load_batch. Symmetric with load_file's single-doc shape.
    def load_files(paths, safe_load: nil, datetime_policy: :native)
      _validate_batch!(paths, safe_load, datetime_policy, kind: :paths)
      load_batch(paths.map { |p| File.read(p) },
                 safe_load: safe_load, datetime_policy: datetime_policy)
    end

    # One-pass schema materialization over a compiled
    # Teptris::Descriptor: unplanned keys are never materialized
    # (teptris#46).
    def load_schema(toml, descriptor)
      unless descriptor.is_a?(Teptris::Descriptor)
        raise ArgumentError,
              "descriptor must be a Teptris::Descriptor (use " \
              "Teptris::Descriptor.build), got #{descriptor.class}"
      end
      descriptor.walk(toml)
    end

    def engine_version
      TeptrisExt.engine_version
    end

    # Format-preserving edit: rewrite exactly the value bytes of one
    # key = value line; every other byte of the source survives
    # (comments, blank lines, formatting, CRLF endings). key_path may
    # carry a [table] prefix ("t.x" edits x inside [t]); replacement
    # is the value's TEXT, validated by the engine. Returns the edited
    # document as a String. Raises Teptris::Error on an absent key or
    # a malformed span/replacement.
    def edit(source, key_path, replacement)
      TeptrisExt.edit(source, key_path, replacement)
    end

    def load_file(path, strict: nil)
      load(File.read(path), strict: strict)
    end

    def dump(obj)
      TeptrisExt.dump(obj)
    end

    # Natural JSON (engine 0.3.0): real numbers, booleans, RFC 3339
    # datetime strings. Non-finite floats become null — the same
    # documented lossy mapping as teptris.h's natural-JSON contract.
    def dump_json_natural(obj)
      TeptrisExt.dump_json_natural(obj)
    end

    private

    # strict: :toml_1_0 = the engine's strict TOML 1.0 grammar (the 1.1
    # extensions reject with ParseError); nil = the permissive default.
    def _validate_strict!(strict)
      return if strict.nil? || strict == :toml_1_0

      raise ArgumentError, "strict must be :toml_1_0 or nil"
    end

    def _validate_batch!(input, safe_load, datetime_policy, kind: :strings)
      raise ArgumentError, "expected Array of #{kind}, got #{input.class}" unless input.is_a?(Array)
      if !safe_load.nil? && !safe_load.is_a?(Array) && !safe_load.is_a?(Symbol)
        raise ArgumentError, "safe_load must be nil, an Array, or a Symbol"
      end
      return if %i[native string].include?(datetime_policy)

      raise ArgumentError, "datetime_policy must be :native or :string"
    end

    def _safe_load_opts(safe_load, datetime_policy)
      # @type var opts: Hash[Symbol, untyped]
      opts = {}
      opts[:string_datetimes] = true if datetime_policy == :string
      if safe_load && datetime_policy == :native
        permitted = Array(safe_load) + [:__scalar]
        opts[:forbid_time] = true unless permitted.include?(Time)
        opts[:forbid_date] = true unless permitted.include?(Date)
      end
      opts.empty? ? nil : opts
    end
  end
end

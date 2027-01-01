#include <ruby.h>
#include <ruby/thread.h>
#include <ruby/encoding.h>
#include "teptris/schema.h"
#include "teptris/teptris.h"
#include "teptris/plan.h"

/* flags: bit0 = datetimes as strings, bit1 = forbid Time, bit2 = forbid Date */
#define FMT_STRING_DATES 1
#define FMT_FORBID_TIME 2
#define FMT_FORBID_DATE 4

static VALUE eParseError, eError, cDate, cDoc, cSchema, gregorian_start;

/* E5: the engine error carries the point span as byte offsets; Ruby
 * adds it to @line/@column as [start, end] (point spans start == end) */
static void set_error_fields(VALUE ex, const teptris_error *e)
{
    rb_iv_set(ex, "@line", SIZET2NUM(e->line));
    rb_iv_set(ex, "@column", SIZET2NUM(e->column));
    VALUE span = rb_ary_new_from_args(2, SIZET2NUM(e->start_offset),
                                      SIZET2NUM(e->end_offset));
    rb_iv_set(ex, "@span", span);
}
/* rb_raise's varargs formatting segfaults in its format dispatch on
 * windows x64-mingw-ucrt ruby 4.0 (diag #158/#160: the identical raise
 * crashes across PGO on/off while direct exception construction runs
 * clean, and every rb_exc_new site has always been fine) — build the
 * message with snprintf and raise via rb_exc_new. */
static void raise_teptris(const char *msg) {
    rb_exc_raise(rb_exc_new(eError, msg, (long)strlen(msg)));
}

/* civil date -> days since epoch (Hinnant, inverse of the dump side) */
static int64_t days_from_civil(int32_t y, uint8_t m, uint8_t d) {
    y -= m <= 2;
    int64_t era = (y >= 0 ? y : y - 399) / 400;
    uint32_t yoe = (uint32_t)(y - era * 400);
    uint32_t doy = (uint32_t)(153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1;
    uint32_t doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + (int64_t)doe - 719468;
}

/* exact (no double) Time materialization: nsec stays nsec. Offset
 * datetimes carry a fixed utc offset via rb_time_num_new; local
 * datetimes go through Time.local with Rational seconds (both treat
 * the epoch value as wall-clock for locals / instant+offset for
 * fixed zones). No struct timespec crosses the Ruby boundary:
 * armhf glibc rubies build with _TIME_BITS=64 (16-byte timespec)
 * while an ext compiled without it lays out 8 bytes — the struct
 * APIs then read (load) or write (dump) past each side's layout. */
static VALUE time_from_dt(const teptris_datetime *d, bool has_offset) {
    if (has_offset) {
        int64_t days = days_from_civil(d->year, d->month, d->day);
        int64_t secs =
            days * 86400 + d->hour * 3600 + d->minute * 60 + d->second;
        VALUE num = LL2NUM(secs - d->offset_seconds);
        if (d->nanosecond != 0) {
            num = rb_funcall(num, '+', 1,
                             rb_Rational(LL2NUM((int64_t)d->nanosecond),
                                         LL2NUM(1000000000)));
        }
        return rb_time_num_new(num, INT2FIX(d->offset_seconds));
    }
    /* whole seconds skip the Rational: Time.local normalizes
     * Rational(s * 1e9, 1e9) to exactly s, so an Integer is the same
     * result without the allocation or the rational path */
    VALUE sec = (d->nanosecond != 0)
                    ? rb_Rational(LL2NUM((int64_t)d->second * 1000000000 +
                                         d->nanosecond),
                                  LL2NUM(1000000000))
                    : INT2FIX(d->second);
    VALUE args[6] = {INT2FIX(d->year), INT2FIX(d->month), INT2FIX(d->day),
                     INT2FIX(d->hour), INT2FIX(d->minute), sec};
    return rb_funcallv(rb_cTime, rb_intern("local"), 6, args);
}

static VALUE dt_string(const teptris_datetime *d, int kind) {
    char buf[48];
    int l;
    if (kind == TEPTRIS_DATE_LOCAL) {
        l = snprintf(buf, sizeof buf, "%04d-%02u-%02u", d->year, d->month, d->day);
    } else {
        const char *head = (kind == TEPTRIS_TIME_LOCAL) ? "" : "";
        (void)head;
        if (kind == TEPTRIS_TIME_LOCAL) {
            /* tomlib's contract keeps the fraction at millisecond
             * precision (00:32:00.999); drop it entirely when zero.
             * The engine preserves full nanoseconds — the binding
             * truncates to the reference shape. */
            if (d->nanosecond != 0) {
                unsigned ms = (d->nanosecond + 500000u) / 1000000u;
                if (ms == 1000u) ms = 999u; /* rounding overflow guard */
                l = snprintf(buf, sizeof buf, "%02u:%02u:%02u.%03u",
                             d->hour, d->minute, d->second, ms);
            } else {
                l = snprintf(buf, sizeof buf, "%02u:%02u:%02u",
                             d->hour, d->minute, d->second);
            }
        } else {
            l = snprintf(buf, sizeof buf, "%04d-%02u-%02uT%02u:%02u:%02u",
                         d->year, d->month, d->day, d->hour, d->minute, d->second);
            if (kind == TEPTRIS_DATETIME_OFFSET) {
                if (d->offset_seconds == 0) {
                    buf[l++] = 'Z';
                } else {
                    int off = d->offset_seconds, neg = off < 0;
                    if (neg) off = -off;
                    l += snprintf(buf + l, sizeof buf - l, "%c%02d:%02d",
                                  neg ? '-' : '+', off / 3600, (off % 3600) / 60);
                }
            }
        }
    }
    return rb_utf8_str_new(buf, l);
}

/* ---- per-load table-key cache ------------------------------------------------
 * TOML keys repeat within a document and across a batch; a fresh String
 * per occurrence costs an allocation and a full Hash re-hash each time.
 * This cache maps key CONTENT to one frozen String, shared everywhere:
 * repeated keys become a single GC-pinned object with its hash already
 * computed. It is document-local (dies with the load call), capped at
 * KC_CAP entries so unique-key corpora pay only a cheap failed probe
 * after the cap, and never touches the VM's global fstring table (the
 * intern-always attempt regressed there — teptris-ruby#122: unique
 * keys make the intern table pure overhead). Strings are frozen so the
 * sharing cannot alias a mutation. NULL cache = fresh strings (the
 * low-volume schema-RAW path).
 *
 * The slot table is sized from the input bytes and skipped below
 * KC_MIN_BYTES: a fixed 8192-slot (64 KB) calloc plus a pinned Ruby
 * Array cost ~0.8us on EVERY load, dwarfing the whole parse of a small
 * document (teptris-ruby, issue #273), and a small document has too
 * few unique keys for the cache to pay for itself anyway. */

#define KC_CAP 4096
#define KC_MIN_BYTES 256u

typedef struct {
    VALUE str; /* Qfalse = empty slot */
} kc_slot;

typedef struct {
    VALUE keep; /* Ruby Array pinning every cached String */
    kc_slot *slots;
    size_t used;
    size_t cap;     /* max cached entries (= slots_n / 2: <=50% full) */
    size_t slots_n; /* power of two */
} keycache;

static uint64_t kc_hash(const char *p, size_t len)
{
    uint64_t h = 1469598103934665603ULL;
    for (size_t i = 0; i < len; i++) {
        h ^= (unsigned char)p[i];
        h *= 1099511628211ULL;
    }
    return h;
}

/* one slot per ~8 input bytes (a TOML key with its value is at least
 * that long), rounded to a power of two in 64..(KC_CAP * 2) */
static size_t kc_slot_count(size_t bytes)
{
    size_t want = bytes / 8;
    size_t n = 64;
    while (n < want && n < (KC_CAP * 2)) {
        n <<= 1;
    }
    return n;
}

static void kc_init(keycache *kc, size_t bytes)
{
    kc->keep = Qnil;
    kc->slots = NULL;
    kc->used = 0;
    kc->cap = 0;
    kc->slots_n = 0;
    if (bytes < KC_MIN_BYTES) {
        return; /* small document: no cache, no allocation */
    }
    size_t n = kc_slot_count(bytes);
    kc->slots = calloc(n, sizeof(kc_slot)); /* zero = Qfalse empty */
    if (kc->slots == NULL) {
        /* no cache is a correctness-preserving fallback */
        return;
    }
    kc->slots_n = n;
    kc->cap = n / 2;
    kc->keep = rb_ary_new_capa((long)(kc->cap < 64 ? kc->cap : 64));
}

static void kc_free(keycache *kc)
{
    free(kc->slots);
    kc->slots = NULL;
}

static VALUE kc_key(keycache *kc, const char *p, size_t len)
{
    if (kc == NULL || kc->slots == NULL) {
        return rb_utf8_str_new(p, (long)len);
    }
    size_t mask = kc->slots_n - 1;
    size_t slot = (size_t)kc_hash(p, len) & mask;
    while (kc->slots[slot].str != Qfalse) {
        VALUE s = kc->slots[slot].str;
        if ((size_t)RSTRING_LEN(s) == len &&
            memcmp(RSTRING_PTR(s), p, len) == 0) {
            return s; /* hit: one shared object, hash already cached */
        }
        slot = (slot + 1) & mask;
    }
    VALUE fresh = rb_utf8_str_new(p, (long)len);
    if (kc->used >= kc->cap) {
        return fresh; /* table full: uncached fresh string, no freeze */
    }
    rb_obj_freeze(fresh);
    rb_ary_push(kc->keep, fresh); /* GC pin before it enters the slots */
    kc->slots[slot].str = fresh;
    kc->used++;
    return fresh;
}

static VALUE obj_from_node(const teptris_node *n, unsigned flags,
                           keycache *kc) {
    switch (teptris_node_kind(n)) {
    case TEPTRIS_TABLE: {
        size_t len = teptris_node_table_length(n);
#if RUBY_API_VERSION_MAJOR > 3 || \
    (RUBY_API_VERSION_MAJOR == 3 && RUBY_API_VERSION_MINOR >= 2)
        VALUE h = rb_hash_new_capa((long)len);
#else
        VALUE h = rb_hash_new();
#endif
#ifdef HAVE_RB_HASH_BULK_INSERT
        if (len > 0 && len <= 64) {
            /* one bulk insert instead of len rb_hash_aset calls: the
             * hash is capacity-sized above, so the pairs land without
             * the per-entry aset dispatch (small documents) */
            VALUE pair[128];
            for (size_t i = 0; i < len; i++) {
                teptris_view key;
                const teptris_node *v = teptris_node_table_at(n, i, &key);
                pair[2 * i] = kc_key(kc, key.ptr, (size_t)key.len);
                pair[2 * i + 1] = obj_from_node(v, flags, kc);
            }
            rb_hash_bulk_insert((long)(2 * len), pair, h);
            return h;
        }
#endif
        for (size_t i = 0; i < len; i++) {
            teptris_view key;
            const teptris_node *v = teptris_node_table_at(n, i, &key);
            rb_hash_aset(h, kc_key(kc, key.ptr, (size_t)key.len),
                         obj_from_node(v, flags, kc));
        }
        return h;
    }
    case TEPTRIS_ARRAY: {
        size_t len = teptris_node_array_length(n);
        VALUE a = rb_ary_new_capa((long)len);
        for (size_t i = 0; i < len; i++)
            rb_ary_push(a, obj_from_node(teptris_node_array_at(n, i), flags, kc));
        return a;
    }
    case TEPTRIS_STRING: {
        teptris_view s;
        teptris_node_string(n, &s);
        return rb_utf8_str_new(s.ptr, (long)s.len);
    }
    case TEPTRIS_INTEGER: {
        int64_t v = 0; teptris_node_integer(n, &v);
        return LL2NUM(v);
    }
    case TEPTRIS_FLOAT: {
        double v = 0; teptris_node_float(n, &v);
        return DBL2NUM(v);
    }
    case TEPTRIS_BOOLEAN: {
        bool v = false; teptris_node_boolean(n, &v);
        return v ? Qtrue : Qfalse;
    }
    default: {
        teptris_datetime d; teptris_node_datetime(n, &d);
        int kind = teptris_node_kind(n);
        if (flags & FMT_STRING_DATES) return dt_string(&d, kind);
        if (kind == TEPTRIS_DATETIME_OFFSET || kind == TEPTRIS_DATETIME_LOCAL) {
            if (flags & FMT_FORBID_TIME)
                raise_teptris("value materializes Time, which is not in "
                          "permitted_classes (use datetime_policy: :string)");
            return time_from_dt(&d, kind == TEPTRIS_DATETIME_OFFSET);
        }
        if (kind == TEPTRIS_DATE_LOCAL) {
            if (flags & FMT_FORBID_DATE)
                raise_teptris("value materializes Date, which is not in "
                          "permitted_classes (use datetime_policy: :string)");
            return rb_funcall(cDate, rb_intern("new"), 4,
                              INT2FIX(d.year), INT2FIX(d.month),
                              INT2FIX(d.day), gregorian_start);
        }
        return dt_string(&d, kind); /* local time: canonical string */
    }}
}

/* the parse is pure C over the buffer with no VM access: run it
 * GVL-free so other threads progress during long parses (and parallel
 * batch loads overlap). The string is locked (pinned) across the
 * release so a concurrent compacting GC cannot relocate the buffer. */
struct gvl_parse_arg {
    const char *data;
    size_t len;
    const teptris_options *opts;
    teptris_document **doc;
    teptris_status st;
};

static void *parse_without_gvl(void *p)
{
    struct gvl_parse_arg *a = (struct gvl_parse_arg *)p;
    a->st = teptris_parse(a->data, a->len, a->opts, a->doc);
    return NULL;
}

/* A release/reacquire of the GVL costs about as much as parsing a
 * small document outright (~0.3us against a ~0.3us parse of the
 * 151-byte small fixture), so inputs below TEPTRIS_NOGVL_MIN_BYTES
 * parse inline under the GVL. Longer documents keep the GVL-free
 * parse so other threads progress during long parses. */
#define TEPTRIS_NOGVL_MIN_BYTES (4u * 1024u)

static teptris_status parse_document(const char *cbuf, size_t len,
                                     const teptris_options *opts,
                                     teptris_document **doc)
{
    if (len < TEPTRIS_NOGVL_MIN_BYTES) {
        return teptris_parse(cbuf, len, opts, doc);
    }
    struct gvl_parse_arg arg = {cbuf, len, opts, doc, TEPTRIS_OK};
    rb_thread_call_without_gvl(parse_without_gvl, &arg, RUBY_UBF_IO, NULL);
    return arg.st;
}

/* Engine-level parse options: opts[:strict_toml_1_0] truthy takes the
 * strict TOML 1.0 grammar mode (TEPTRIS_OPT_STRICT_TOML_1_0). Fills
 * *out and returns it when a flag is set, else NULL (the default
 * permissive parse path). */
static const teptris_options *engine_opts_from(VALUE opts,
                                               teptris_options *out)
{
    if (NIL_P(opts)) return NULL;
    VALUE strict = rb_hash_aref(opts, ID2SYM(rb_intern("strict_toml_1_0")));
    if (!RTEST(strict)) return NULL;
    memset(out, 0, sizeof(*out));
    out->flags = TEPTRIS_OPT_STRICT_TOML_1_0;
    return out;
}


static VALUE ext_load(int argc, VALUE *argv, VALUE self) {
    VALUE str, opts;
    rb_scan_args(argc, argv, "11", &str, &opts);
    StringValue(str);
    unsigned flags = 0;
    if (!NIL_P(opts)) {
        VALUE sd = rb_hash_aref(opts, ID2SYM(rb_intern("string_datetimes")));
        VALUE ft = rb_hash_aref(opts, ID2SYM(rb_intern("forbid_time")));
        VALUE fd = rb_hash_aref(opts, ID2SYM(rb_intern("forbid_date")));
        if (RTEST(sd)) flags |= FMT_STRING_DATES;
        if (RTEST(ft)) flags |= FMT_FORBID_TIME;
        if (RTEST(fd)) flags |= FMT_FORBID_DATE;
    }
    /* the parse is pure C; its key views point into the input until
     * materialization copies them, so the input must stay stable and
     * outlive materialization. Small inputs (the common case) copy
     * into a stack buffer instead of paying an ALLOC_N/xfree round
     * trip per load; larger inputs keep the heap copy, also because
     * their parse releases the GVL (parse_document). */
    long len = RSTRING_LEN(str);
    char stack_buf[1024];
    char *heap_buf = NULL;
    const char *cbuf;
    if (len < (long)sizeof stack_buf) {
        memcpy(stack_buf, RSTRING_PTR(str), (size_t)len);
        cbuf = stack_buf;
    } else {
        heap_buf = ALLOC_N(char, (size_t)len + 1);
        memcpy(heap_buf, RSTRING_PTR(str), (size_t)len);
        cbuf = heap_buf;
    }
    teptris_document *doc = NULL;
    teptris_options eopts;
    const teptris_options *eoptsp = engine_opts_from(opts, &eopts);
    teptris_status st =
        parse_document(cbuf, (size_t)len, eoptsp, &doc);
    if (st != TEPTRIS_OK) {
        const teptris_error *e = teptris_document_error(doc);
        VALUE ex = rb_exc_new(eParseError, e->message, (long)strlen(e->message));
        set_error_fields(ex, e);
        if (heap_buf != NULL) xfree(heap_buf);
        teptris_document_free(doc);
        rb_exc_raise(ex);
    }
    keycache kc;
    kc_init(&kc, (size_t)len);
    VALUE out = obj_from_node(teptris_document_root(doc), flags, &kc);
    kc_free(&kc);
    if (heap_buf != NULL) xfree(heap_buf);
    teptris_document_free(doc);
    return out;
}

/* ---------------- native-doc API: the retained DOM ----------------
 * load_doc parses into an engine document the wrapper OWNS, together
 * with a private copy of the input - the doc's keys/values are
 * zero-copy views into that copy, so both live and die together.
 * dump_doc serializes with the C emitter: the roundtrip
 * dump_doc(load_doc(s)) never materializes Ruby objects. */

static void dump_check(teptris_status st);

typedef struct {
    teptris_document *doc;
    char *buf;
    size_t len;    /* input bytes: sizes the key cache on materialization */
    int cst_ready; /* the CST is attached (a mutation primed it) */
} doc_owner;

static void doc_owner_free(void *p) {
    doc_owner *o = (doc_owner *)p;
    if (o->doc != NULL) teptris_document_free(o->doc);
    if (o->buf != NULL) xfree(o->buf);
    xfree(o);
}
static size_t doc_owner_size(const void *p) { return sizeof(doc_owner); }
static const rb_data_type_t doc_owner_type = {
    "TeptrisExt/Doc",
    {0, doc_owner_free, doc_owner_size, NULL, 0},
    NULL, NULL, RUBY_TYPED_FREE_IMMEDIATELY};

static VALUE ext_load_doc(int argc, VALUE *argv, VALUE self) {
    VALUE str, opts;
    rb_scan_args(argc, argv, "11", &str, &opts);
    StringValue(str);
    long len = RSTRING_LEN(str);
    char *cbuf = ALLOC_N(char, (size_t)len + 1);
    memcpy(cbuf, RSTRING_PTR(str), (size_t)len);
    teptris_document *doc = NULL;
    teptris_options eopts;
    const teptris_options *eoptsp = engine_opts_from(opts, &eopts);
    teptris_status st =
        parse_document(cbuf, (size_t)len, eoptsp, &doc);
    if (st != TEPTRIS_OK) {
        const teptris_error *e = teptris_document_error(doc);
        VALUE ex = rb_exc_new(eParseError, e->message, (long)strlen(e->message));
        set_error_fields(ex, e);
        xfree(cbuf);
        teptris_document_free(doc);
        rb_exc_raise(ex);
    }
    doc_owner *o = ALLOC(doc_owner);
    o->doc = doc;
    o->buf = cbuf;
    o->len = (size_t)len;
    o->cst_ready = 0;
    return TypedData_Wrap_Struct(cDoc, &doc_owner_type, o);
}

static VALUE ext_dump_doc(VALUE self, VALUE rbdoc) {
    doc_owner *o;
    TypedData_Get_Struct(rbdoc, doc_owner, &doc_owner_type, o);
    char *buf = NULL;
    size_t len = 0;
    dump_check(teptris_document_emit(o->doc, &buf, &len));
    VALUE out = rb_utf8_str_new(buf, (long)len);
    free(buf);
    return out;
}

static VALUE cSpan; /* Teptris::Span (defined in lib/teptris/error.rb) */

static VALUE span_kind_sym(teptris_span_kind k) {
    switch (k) {
    case TEPTRIS_SPAN_KEYVALUE: return ID2SYM(rb_intern("keyvalue"));
    case TEPTRIS_SPAN_TABLE: return ID2SYM(rb_intern("table"));
    case TEPTRIS_SPAN_TABLE_ARRAY: return ID2SYM(rb_intern("table_array"));
    case TEPTRIS_SPAN_COMMENT: return ID2SYM(rb_intern("comment"));
    default: return Qnil;
    }
}

static VALUE span_hash(const teptris_span_entry *e) {
    VALUE h = rb_hash_new();
    rb_hash_aset(h, ID2SYM(rb_intern("kind")), span_kind_sym(e->kind));
    rb_hash_aset(h, ID2SYM(rb_intern("start")), SIZET2NUM(e->start_offset));
    rb_hash_aset(h, ID2SYM(rb_intern("end")), SIZET2NUM(e->end_offset));
    rb_hash_aset(h, ID2SYM(rb_intern("line")), SIZET2NUM(e->line));
    rb_hash_aset(h, ID2SYM(rb_intern("column")), SIZET2NUM(e->column));
    rb_hash_aset(h, ID2SYM(rb_intern("key")),
                 e->key != NULL ? rb_utf8_str_new(e->key, (long)e->key_len)
                                : Qnil);
    rb_hash_aset(h, ID2SYM(rb_intern("key_start")), SIZET2NUM(e->key_start));
    rb_hash_aset(h, ID2SYM(rb_intern("key_end")), SIZET2NUM(e->key_end));
    rb_hash_aset(h, ID2SYM(rb_intern("value_start")),
                 SIZET2NUM(e->value_start));
    rb_hash_aset(h, ID2SYM(rb_intern("value_end")), SIZET2NUM(e->value_end));
    return h;
}

static doc_owner *doc_self(VALUE self) {
    doc_owner *d;
    TypedData_Get_Struct(self, doc_owner, &doc_owner_type, d);
    return d;
}

/* ---------------- engine path lookup (engine 0.3.42+, teptris#259)
 * One engine-owned TOML path grammar: bare, basic-quoted and
 * literal-quoted key components plus 0-based decimal array indices
 * (items.0.sku, arr.2), whitespace around components and dots
 * ignored. Lookup from the document root yields the addressed node;
 * *st carries the engine status: TEPTRIS_ERR_ARG (malformed path),
 * TEPTRIS_ERR_STATE (unresolved), TEPTRIS_ERR_ALLOC. */
static const teptris_node *lookup_path(const teptris_document *doc,
                                       const char *path, size_t len,
                                       teptris_status *st) {
    const teptris_node *n = NULL;
    *st = teptris_document_lookup(doc, path, len, &n);
    return *st == TEPTRIS_OK ? n : NULL;
}

/* ArgumentError for a malformed path on the read-only face */
static void raise_arg_error(const char *msg) {
    rb_exc_raise(rb_exc_new(rb_eArgError, msg, (long)strlen(msg)));
}

/* raise the path-resolution failure for the mutators: malformed path
 * text, an absent member, or allocation failure (NoMemoryError) */
static void raise_path_error(const char *what, VALUE path,
                             teptris_status st) {
    char msg[192];
    long n;
    if (st == TEPTRIS_ERR_ALLOC) rb_memerror();
    if (st == TEPTRIS_ERR_ARG) {
        snprintf(msg, sizeof msg, "%s: malformed key path", what);
        raise_teptris(msg);
        return;
    }
    n = RSTRING_LEN(path);
    if (n > 120) n = 120;
    snprintf(msg, sizeof msg, "%s: no such key: %.*s", what, (int)n,
             RSTRING_PTR(path));
    raise_teptris(msg);
}

/* resolve a path from the document root, raising on malformed or
 * unresolved paths */
static const teptris_node *resolve_node(doc_owner *d, const char *what,
                                        VALUE path) {
    teptris_status st;
    const teptris_node *n;
    StringValue(path);
    n = lookup_path(d->doc, RSTRING_PTR(path), (size_t)RSTRING_LEN(path), &st);
    if (n == NULL) raise_path_error(what, path, st);
    return n;
}

/* the table a table_set / table_remove / rename_key path names: nil is
 * the document root (the empty path resolves to the root node) */
static const teptris_node *resolve_table(doc_owner *d, const char *what,
                                         VALUE path) {
    teptris_status st;
    const teptris_node *tbl;
    if (NIL_P(path)) return teptris_document_root(d->doc);
    StringValue(path);
    tbl = lookup_path(d->doc, RSTRING_PTR(path), (size_t)RSTRING_LEN(path),
                      &st);
    if (tbl == NULL) raise_path_error(what, path, st);
    return tbl;
}

/* Doc#sourcemap: the byte-exact statement spans of the document's
 * source as an Array of Teptris::Span (issue #250). */
static VALUE doc_sourcemap(VALUE self) {
    doc_owner *d = doc_self(self);
    teptris_sourcemap *m = teptris_document_sourcemap(d->doc);
    if (m == NULL) raise_teptris("source map unavailable");
    size_t n = teptris_sourcemap_count(m);
    VALUE out = rb_ary_new_capa((long)n);
    for (size_t i = 0; i < n; i++) {
        teptris_span_entry e;
        if (teptris_sourcemap_get(m, i, &e) != TEPTRIS_OK) break;
        rb_ary_push(out, rb_funcall(cSpan, rb_intern("new"), 1,
                                    span_hash(&e)));
    }
    teptris_sourcemap_free(m);
    return out;
}

/* Doc#span(path): [start, end] byte offsets of the statement that
 * defines the node a TOML path names (the engine grammar: bare/quoted
 * components and array indices): a key/value statement's value bytes,
 * or a [table] / [[array-of-tables]] header's bytes. nil when the
 * path does not resolve or the node has no statement of its own (the
 * root, implicit tables, elements inside arrays or inline tables). */
static VALUE doc_span(VALUE self, VALUE path) {
    doc_owner *d = doc_self(self);
    teptris_status st;
    const teptris_node *n;
    size_t start = 0, end = 0;
    StringValue(path);
    n = lookup_path(d->doc, RSTRING_PTR(path), (size_t)RSTRING_LEN(path), &st);
    if (n == NULL) {
        if (st == TEPTRIS_ERR_ALLOC) rb_memerror();
        return Qnil;
    }
    st = teptris_document_node_span(d->doc, n, &start, &end);
    if (st == TEPTRIS_ERR_ALLOC) rb_memerror();
    if (st != TEPTRIS_OK) return Qnil;
    VALUE range = rb_ary_new_capa(2);
    rb_ary_push(range, SIZET2NUM(start));
    rb_ary_push(range, SIZET2NUM(end));
    return range;
}

/* Doc#get(path): the value at a TOML path, materialized exactly as
 * Teptris::TOML.load materializes the root (Hash/Array/String/Integer/
 * Float/true/false/Time/Date…). nil when the path does not resolve
 * (TEPTRIS_ERR_STATE); ArgumentError on a malformed path
 * (TEPTRIS_ERR_ARG). */
static VALUE doc_get(VALUE self, VALUE path) {
    doc_owner *d = doc_self(self);
    teptris_status st;
    const teptris_node *n;
    StringValue(path);
    n = lookup_path(d->doc, RSTRING_PTR(path), (size_t)RSTRING_LEN(path), &st);
    if (n == NULL) {
        if (st == TEPTRIS_ERR_ALLOC) rb_memerror();
        if (st == TEPTRIS_ERR_ARG) {
            char msg[192];
            long len = RSTRING_LEN(path);
            if (len > 120) len = 120;
            snprintf(msg, sizeof msg, "get: malformed key path: %.*s",
                     (int)len, RSTRING_PTR(path));
            raise_arg_error(msg);
        }
        return Qnil; /* TEPTRIS_ERR_STATE: unresolved */
    }
    keycache kc;
    kc_init(&kc, d->len);
    VALUE out = obj_from_node(n, 0, &kc);
    kc_free(&kc);
    return out;
}

/* ---------------- CST mutation: format-preserving edits (issue #241)
 * The engine's CST path (teptris#252, engine 0.3.41+): Doc#set_value /
 * table_set / table_remove / array_append mark nodes as changed, and
 * Doc#emit_preserving re-emits the original source with only those
 * edits spliced in — comments, blank lines, indentation, spacing and
 * CRLF endings survive. The engine setters address nodes by pointer,
 * so the Ruby face addresses them by a TOML path from the document
 * root, resolved through the engine's own grammar (teptris#259):
 * bare/quoted key components and 0-based decimal array indices. Value
 * text is TOML text ("42", '"s"', "{a = 1}", "[1, 2]"), validated by
 * the engine — a rejected text leaves the document unchanged. */


/* The engine links every CST statement to the DOM node it produced
 * when the CST is built (TEPTRIS_OPT_CST at parse, or on demand at the
 * first preserving emit). A removal detaches its node from the table,
 * so an on-demand build after the mutation could no longer link that
 * statement — prime the CST while the DOM still matches the source,
 * before the first mutation. The prime emit is read-only on an
 * unmutated document: no node carries a mark yet. */
static void cst_prime(doc_owner *d) {
    char *buf = NULL;
    size_t len = 0;
    teptris_status st;
    if (d->cst_ready) return;
    st = teptris_document_emit_preserving(d->doc, &buf, &len);
    if (st == TEPTRIS_ERR_ALLOC) rb_memerror();
    if (st != TEPTRIS_OK) raise_teptris("CST unavailable for this document");
    free(buf);
    d->cst_ready = 1;
}

/* Doc#set_value(path, text): replace the value a TOML path names
 * with TOML text (engine-validated). Only the value's own bytes
 * change in emit_preserving. Returns self. */
static VALUE doc_set_value(VALUE self, VALUE path, VALUE text) {
    doc_owner *d = doc_self(self);
    const teptris_node *n;
    teptris_status st;
    StringValue(text);
    n = resolve_node(d, "set_value", path);
    cst_prime(d);
    st = teptris_node_set_value(d->doc, n, RSTRING_PTR(text),
                                (size_t)RSTRING_LEN(text));
    if (st == TEPTRIS_ERR_ALLOC) rb_memerror();
    if (st != TEPTRIS_OK)
        raise_teptris("set_value: a section is structure, not a value, "
                      "or the text is not exactly one TOML value");
    return self;
}

/* Doc#table_set(path, key, text): replace an existing key's value or
 * insert a new key/value statement in the table a TOML path names
 * (nil or "" = the document root). Returns self. */
static VALUE doc_table_set(VALUE self, VALUE path, VALUE key, VALUE text) {
    doc_owner *d = doc_self(self);
    const teptris_node *tbl;
    teptris_status st;
    StringValue(key);
    StringValue(text);
    tbl = resolve_table(d, "table_set", path);
    cst_prime(d);
    st = teptris_node_table_set_value(d->doc, tbl, RSTRING_PTR(key),
                                      (size_t)RSTRING_LEN(key),
                                      RSTRING_PTR(text),
                                      (size_t)RSTRING_LEN(text));
    if (st == TEPTRIS_ERR_ALLOC) rb_memerror();
    if (st != TEPTRIS_OK)
        raise_teptris("table_set: the target is not a table, or the key "
                      "or value text is invalid");
    return self;
}

/* Doc#table_remove(path, key): remove a key from the table a TOML
 * path names (nil or "" = the document root); the statement's whole
 * line goes with it. Returns self. */
static VALUE doc_table_remove(VALUE self, VALUE path, VALUE key) {
    doc_owner *d = doc_self(self);
    const teptris_node *tbl;
    teptris_status st;
    StringValue(key);
    tbl = resolve_table(d, "table_remove", path);
    cst_prime(d);
    st = teptris_node_table_remove(d->doc, tbl, RSTRING_PTR(key),
                                   (size_t)RSTRING_LEN(key));
    if (st == TEPTRIS_ERR_ALLOC) rb_memerror();
    if (st == TEPTRIS_ERR_STATE) raise_teptris("table_remove: no such key");
    if (st != TEPTRIS_OK)
        raise_teptris("table_remove: the target is not a table, or the "
                      "key names a section");
    return self;
}

/* Doc#rename_key(table_path, key, new_key): rename an existing key in
 * the table a TOML path names (nil = the document root), keeping its
 * value and the line's other bytes; a quoted key re-emits in the
 * canonical TOML spelling of new_key. `key` and `new_key` are the
 * DECODED key names (the byte name, not its TOML spelling). Returns
 * self. */
static VALUE doc_rename_key(VALUE self, VALUE path, VALUE key,
                            VALUE new_key) {
    doc_owner *d = doc_self(self);
    const teptris_node *tbl;
    teptris_status st;
    StringValue(key);
    StringValue(new_key);
    tbl = resolve_table(d, "rename_key", path);
    cst_prime(d);
    st = teptris_node_table_rename_key(
        d->doc, tbl, RSTRING_PTR(key), (size_t)RSTRING_LEN(key),
        RSTRING_PTR(new_key), (size_t)RSTRING_LEN(new_key));
    if (st == TEPTRIS_ERR_ALLOC) rb_memerror();
    if (st == TEPTRIS_ERR_STATE) raise_teptris("rename_key: no such key");
    if (st != TEPTRIS_OK)
        raise_teptris("rename_key: the target is not a table, the new key "
                      "is invalid or already exists, or the key names a "
                      "section");
    return self;
}

/* Doc#remove_table(path): remove a section table ([t]) or an
 * array-of-tables element ([[t]]) and its whole subtree, format-
 * preserving; an array-of-tables array node removes every element.
 * The root, implicit tables, inline tables and values are rejected.
 * Returns self. */
static VALUE doc_remove_table(VALUE self, VALUE path) {
    doc_owner *d = doc_self(self);
    const teptris_node *tbl;
    teptris_status st;
    tbl = resolve_table(d, "remove_table", path);
    cst_prime(d);
    st = teptris_document_table_remove(d->doc, tbl);
    if (st == TEPTRIS_ERR_ALLOC) rb_memerror();
    if (st == TEPTRIS_ERR_STATE)
        raise_teptris("remove_table: the node does not belong to this "
                      "document");
    if (st != TEPTRIS_OK)
        raise_teptris("remove_table: the target is not an explicit section "
                      "(the root, an implicit table, an inline table or a "
                      "value)");
    return self;
}

/* Doc#array_append(path, text): append one element to the array value
 * a TOML path names (the array re-emits in canonical form). Returns
 * self. */
static VALUE doc_array_append(VALUE self, VALUE path, VALUE text) {
    doc_owner *d = doc_self(self);
    const teptris_node *arr;
    teptris_status st;
    StringValue(text);
    arr = resolve_node(d, "array_append", path);
    cst_prime(d);
    st = teptris_node_array_append(d->doc, arr, RSTRING_PTR(text),
                                   (size_t)RSTRING_LEN(text));
    if (st == TEPTRIS_ERR_ALLOC) rb_memerror();
    if (st != TEPTRIS_OK)
        raise_teptris("array_append: the target is not an array value, or "
                      "the text is not exactly one TOML value");
    return self;
}

/* Doc#emit_preserving: the document's original bytes with only the
 * CST mutations spliced in. Teptris::Error when the document has no
 * source or an inserted key has no statement to anchor to. */
static VALUE doc_emit_preserving(VALUE self) {
    doc_owner *d = doc_self(self);
    char *buf = NULL;
    size_t len = 0;
    teptris_status st = teptris_document_emit_preserving(d->doc, &buf, &len);
    if (st == TEPTRIS_ERR_ALLOC) rb_memerror();
    if (st != TEPTRIS_OK)
        raise_teptris("emit_preserving: the document has no source, or an "
                      "inserted key has no statement to anchor to");
    d->cst_ready = 1;
    VALUE out = rb_utf8_str_new(buf, (long)len);
    free(buf);
    return out;
}

/* TeptrisExt.dump_preserving(doc): Doc#emit_preserving on a checked
 * document handle (TypeError on anything else, like dump_doc). */
static VALUE ext_dump_preserving(VALUE self, VALUE rbdoc) {
    (void)self;
    (void)doc_self(rbdoc); /* TypedData_Get_Struct: TypeError on non-docs */
    return doc_emit_preserving(rbdoc);
}

/* TeptrisExt.diagnostics(toml, opts): every diagnostic the recovery
 * pass confirms, in source order, as an Array of Symbol-keyed Hashes
 * (issue #249). opts[:strict_toml_1_0] takes the strict TOML 1.0
 * grammar mode (the same options bag as load). */
static VALUE ext_diagnostics(int argc, VALUE *argv, VALUE self) {
    VALUE str, opts;
    rb_scan_args(argc, argv, "11", &str, &opts);
    StringValue(str);
    teptris_options eopts;
    const teptris_options *eoptsp = engine_opts_from(opts, &eopts);
    teptris_diagnostics *d = NULL;
    teptris_status st = teptris_parse_diagnostics(
        RSTRING_PTR(str), (size_t)RSTRING_LEN(str), eoptsp, &d);
    if (d == NULL) raise_teptris("out of memory");
    size_t n = teptris_diagnostics_count(d);
    VALUE out = rb_ary_new_capa((long)n);
    for (size_t i = 0; i < n; i++) {
        const teptris_error *e = teptris_diagnostics_at(d, i);
        VALUE h = rb_hash_new();
        rb_hash_aset(h, ID2SYM(rb_intern("status")), INT2NUM((int)e->status));
        rb_hash_aset(h, ID2SYM(rb_intern("line")), SIZET2NUM(e->line));
        rb_hash_aset(h, ID2SYM(rb_intern("column")), SIZET2NUM(e->column));
        rb_hash_aset(h, ID2SYM(rb_intern("message")),
                     rb_utf8_str_new_cstr(e->message));
        VALUE span = rb_ary_new_capa(2);
        rb_ary_push(span, SIZET2NUM(e->start_offset));
        rb_ary_push(span, SIZET2NUM(e->end_offset));
        rb_hash_aset(h, ID2SYM(rb_intern("span")), span);
        rb_ary_push(out, h);
    }
    teptris_diagnostics_free(d);
    (void)st;
    return out;
}

static VALUE ext_version(VALUE self) {
    return rb_str_new_cstr(teptris_version_string());
}

/* ------------------------------------------------------------- edit */

/* Format-preserving edit: rewrite exactly the value bytes of one
 * key = value line; every other byte of the source survives. Returns
 * the edited document as a String. Teptris::Error on an absent key or
 * a malformed span/replacement. */
static VALUE ext_edit(VALUE self, VALUE src, VALUE keypath, VALUE replacement) {
    StringValue(src);
    StringValue(keypath);
    StringValue(replacement);
    char *buf = NULL;
    size_t out_len = 0;
    teptris_status st = teptris_edit_scalar(
        RSTRING_PTR(src), (size_t)RSTRING_LEN(src),
        StringValueCStr(keypath), StringValueCStr(replacement),
        &buf, &out_len);
    if (st != TEPTRIS_OK) {
        if (st == TEPTRIS_ERR_STATE)
            raise_teptris("edit: key not found");
        else if (st == TEPTRIS_ERR_ALLOC)
            rb_memerror();
        else
            raise_teptris("edit: malformed key path or replacement");
    }
    VALUE out = rb_str_new(buf, (long)out_len);
    free(buf);
    return out;
}

/* ------------------------------------------------------------------ dump */

static ID id_utc_offset, id_to_s, id_to_i, id_nsec;


static void dump_check(teptris_status st) {
    if (st == TEPTRIS_OK) return;
    if (st == TEPTRIS_ERR_ALLOC)
        raise_teptris("out of memory while dumping");
    char msg[128];
    snprintf(msg, sizeof msg, "cannot dump value (%s)",
             teptris_status_string(st));
    raise_teptris(msg);
}

/* days since 1970-01-01 -> proleptic-Gregorian y/m/d (Hinnant) */
static void civil_from_days(int64_t z, int32_t *y, uint8_t *m, uint8_t *d) {
    z += 719468;
    int64_t era = (z >= 0 ? z : z - 146096) / 146097;
    uint32_t doe = (uint32_t)(z - era * 146097);
    uint32_t yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    int64_t yy = (int64_t)yoe + era * 400;
    uint32_t doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    uint32_t mp = (5 * doy + 2) / 153;
    uint32_t dd = doy - (153 * mp + 2) / 5 + 1;
    uint32_t mm = mp < 10 ? mp + 3 : mp - 9;
    if (mm <= 2) yy++;
    *y = (int32_t)yy;
    *m = (uint8_t)mm;
    *d = (uint8_t)dd;
}

/* the instant and its subsecond part come back as Integers (to_i
 * floors, nsec stays in [0, 1e9) — same split the timespec gave);
 * the civil fields are integer math on epoch + offset */
static void fill_dt_from_time(VALUE v, teptris_datetime *dt) {
    dt->offset_seconds = NUM2INT(rb_funcall(v, id_utc_offset, 0));
    int64_t secs = NUM2LL(rb_funcall(v, id_to_i, 0)) + dt->offset_seconds;
    int64_t days = secs / 86400;
    int32_t rem = (int32_t)(secs % 86400);
    if (rem < 0) { /* floor division: keep rem in [0, 86400) */
        rem += 86400;
        days -= 1;
    }
    civil_from_days(days, &dt->year, &dt->month, &dt->day);
    dt->hour = (uint8_t)(rem / 3600);
    dt->minute = (uint8_t)((rem / 60) % 60);
    dt->second = (uint8_t)(rem % 60);
    dt->nanosecond = (uint32_t)NUM2LL(rb_funcall(v, id_nsec, 0));
}

static void dump_scalar(teptris_builder *b, const char *key, size_t klen,
                        VALUE v) {
    switch (TYPE(v)) {
    case T_STRING:
        dump_check(teptris_builder_put_string(b, key, klen, RSTRING_PTR(v),
                                              (size_t)RSTRING_LEN(v)));
        return;
    case T_TRUE:
    case T_FALSE:
        dump_check(teptris_builder_put_boolean(b, key, klen, RTEST(v)));
        return;
    case T_FIXNUM: /* T_INTEGER on 3.2+; T_FIXNUM spans every ruby we build */
    case T_BIGNUM: /* NUM2LL raises RangeError outside int64 */
        dump_check(teptris_builder_put_integer(b, key, klen, NUM2LL(v)));
        return;
    case T_FLOAT:
        dump_check(teptris_builder_put_float(b, key, klen, RFLOAT_VALUE(v)));
        return;
    default:
        if (rb_obj_is_kind_of(v, rb_cTime)) {
            teptris_datetime dt = {0};
            fill_dt_from_time(v, &dt);
            dump_check(teptris_builder_put_datetime(
                b, key, klen, TEPTRIS_DATETIME_OFFSET, &dt));
            return;
        }
        if (rb_obj_is_kind_of(v, cDate)) {
            /* DateTime is a Date subclass: dumps its date part, as the
             * Ruby-era dump writers did. The civil fields come
             * DIRECTLY off the Date: Date#jd is interpreted with the
             * date's calendar reform (default ITALY), so the old
             * jd -> civil crossing shifted pre-1582 dates by the
             * reform offset (0001-01-01 roundtripped as 0000-12-30).
             * year/month/day are exact under every reform. */
            teptris_datetime dt = {0};
            dt.year = (int32_t)NUM2LL(rb_funcall(v, rb_intern("year"), 0));
            dt.month = (uint8_t)NUM2LL(rb_funcall(v, rb_intern("month"), 0));
            dt.day = (uint8_t)NUM2LL(rb_funcall(v, rb_intern("day"), 0));
            dump_check(teptris_builder_put_datetime(b, key, klen,
                                                    TEPTRIS_DATE_LOCAL, &dt));
            return;
        }
        char msg[192];
        snprintf(msg, sizeof msg, "cannot dump %s", rb_obj_classname(v));
        raise_teptris(msg);
    }
}

static void build_value(teptris_builder *b, VALUE v);

static int table_each(VALUE key, VALUE val, VALUE data) {
    teptris_builder *b = (teptris_builder *)data;
    if (!RB_TYPE_P(key, T_STRING))
        key = rb_funcall(key, id_to_s, 0);
    const char *kp = RSTRING_PTR(key);
    size_t kl = (size_t)RSTRING_LEN(key);
    if (RB_TYPE_P(val, T_HASH)) {
        dump_check(teptris_builder_open_table(b, kp, kl));
        rb_hash_foreach(val, table_each, (VALUE)b);
        dump_check(teptris_builder_close(b));
    } else if (RB_TYPE_P(val, T_ARRAY)) {
        long n = RARRAY_LEN(val);
        bool all_hash = n > 0;
        for (long i = 0; i < n; i++) {
            if (!RB_TYPE_P(RARRAY_AREF(val, i), T_HASH)) {
                all_hash = false;
                break;
            }
        }
        dump_check(all_hash ? teptris_builder_open_array(b, kp, kl)
                            : teptris_builder_open_inline_array(b, kp, kl));
        for (long i = 0; i < n; i++)
            build_value(b, RARRAY_AREF(val, i));
        dump_check(teptris_builder_close(b));
    } else {
        dump_scalar(b, kp, kl, val);
    }
    return ST_CONTINUE;
}

/* element position: no key */
static void build_value(teptris_builder *b, VALUE v) {
    if (RB_TYPE_P(v, T_HASH)) {
        dump_check(teptris_builder_open_table(b, NULL, 0));
        rb_hash_foreach(v, table_each, (VALUE)b);
        dump_check(teptris_builder_close(b));
    } else if (RB_TYPE_P(v, T_ARRAY)) {
        long n = RARRAY_LEN(v);
        /* element arrays are inline territory: the builder pins them */
        dump_check(teptris_builder_open_array(b, NULL, 0));
        for (long i = 0; i < n; i++)
            build_value(b, RARRAY_AREF(v, i));
        dump_check(teptris_builder_close(b));
    } else {
        dump_scalar(b, NULL, 0, v);
    }
}

static VALUE dump_with(VALUE obj,
                       teptris_status (*emit)(const teptris_document *,
                                              char **, size_t *)) {
    if (!RB_TYPE_P(obj, T_HASH))
        rb_raise(rb_eArgError, "cannot dump %s (root must be a Hash)",
                 rb_obj_classname(obj));
    teptris_builder *b = teptris_builder_new();
    if (b == NULL)
        raise_teptris("out of memory while dumping");
    rb_hash_foreach(obj, table_each, (VALUE)b);
    teptris_document *doc = NULL;
    teptris_status st = teptris_builder_finish(b, &doc);
    if (st != TEPTRIS_OK) {
        teptris_builder_free(b);
        char msg[128];
        snprintf(msg, sizeof msg, "cannot dump (%s)",
                 teptris_status_string(st));
        raise_teptris(msg);
    }
    char *buf = NULL;
    size_t len = 0;
    st = emit(doc, &buf, &len);
    teptris_document_free(doc);
    teptris_builder_free(b); /* doc already transferred/freed */
    if (st != TEPTRIS_OK) {
        char msg[128];
        snprintf(msg, sizeof msg, "dump failed (%s)",
                 teptris_status_string(st));
        raise_teptris(msg);
    }
    VALUE out = rb_enc_str_new(buf, (long)len, rb_utf8_encoding());
    free(buf);
    return out;
}

static VALUE ext_dump(VALUE self, VALUE obj) {
    return dump_with(obj, teptris_document_emit);
}

/* Natural JSON (engine 0.3.0): real numbers, booleans, RFC 3339
 * datetime strings — the mappings Teptris.dump_json_natural
 * documents. Non-finite floats become null. */
static VALUE ext_dump_json_natural(VALUE self, VALUE obj) {
    return dump_with(obj, teptris_document_emit_json_natural);
}

/* ------------------------------------------------- plan-walk (teptris#46) */

static void plan_free(void *p) { teptris_plan_free((teptris_plan *)p); }

static const rb_data_type_t plan_type = {
    "Teptris/plan",
    {0, plan_free, 0, {0, 0}},
    0, 0, RUBY_TYPED_FREE_IMMEDIATELY
};

/* Native assembly over a walked result: plan row metadata drives a
 * recursive builder; RAW rows re-use obj_from_node; datetime scalars
 * mirror obj_from_node's native policy (Time/Date/canonical time
 * string). Unmatched rows materialize as nil. */
static VALUE asm_rows(const teptris_plan *p, const teptris_plan_result *res,
                      uint32_t plan_idx)
{
    uint32_t n = teptris_plan_row_count(p, plan_idx);
    VALUE h = rb_hash_new();
    for (uint32_t i = 0; i < n; i++) {
        VALUE k = rb_str_new_cstr(teptris_plan_row_name_at(p, plan_idx, i));
        VALUE val = Qnil;
        switch (teptris_plan_result_kind_at(res, i)) {
        case TEPTRIS_PLAN_SCALAR_RESULT: {
            teptris_datetime d;
            switch (teptris_plan_result_value_kind_at(res, i)) {
            case TEPTRIS_STRING: {
                teptris_view v;
                if (teptris_plan_result_string_at(res, i, &v) == TEPTRIS_OK) {
                    val = rb_enc_str_new(v.ptr, (long)v.len, rb_utf8_encoding());
                }
                break;
            }
            case TEPTRIS_INTEGER: {
                int64_t iv;
                if (teptris_plan_result_integer_at(res, i, &iv) == TEPTRIS_OK) {
                    val = LL2NUM(iv);
                }
                break;
            }
            case TEPTRIS_FLOAT: {
                double dv;
                if (teptris_plan_result_float_at(res, i, &dv) == TEPTRIS_OK) {
                    val = DBL2NUM(dv);
                }
                break;
            }
            case TEPTRIS_BOOLEAN: {
                bool bv;
                if (teptris_plan_result_boolean_at(res, i, &bv) == TEPTRIS_OK) {
                    val = bv ? Qtrue : Qfalse;
                }
                break;
            }
            case TEPTRIS_DATETIME_OFFSET:
            case TEPTRIS_DATETIME_LOCAL:
                if (teptris_plan_result_datetime_at(res, i, &d) == TEPTRIS_OK) {
                    val = time_from_dt(&d,
                                       teptris_plan_result_value_kind_at(res, i) ==
                                           TEPTRIS_DATETIME_OFFSET);
                }
                break;
            case TEPTRIS_DATE_LOCAL:
                if (teptris_plan_result_datetime_at(res, i, &d) == TEPTRIS_OK) {
                    val = rb_funcall(cDate, rb_intern("new"), 4,
                                     INT2FIX(d.year), INT2FIX(d.month),
                                     INT2FIX(d.day), gregorian_start);
                }
                break;
            case TEPTRIS_TIME_LOCAL:
                if (teptris_plan_result_datetime_at(res, i, &d) == TEPTRIS_OK) {
                    val = dt_string(&d, TEPTRIS_TIME_LOCAL);
                }
                break;
            default:
                break;
            }
            break;
        }
        case TEPTRIS_PLAN_ARRAY: {
            uint32_t n2 = teptris_plan_result_array_len_at(res, i);
            val = rb_ary_new_capa(n2);
            for (uint32_t j = 0; j < n2; j++) {
                switch (teptris_plan_result_array_kind_at(res, i, j)) {
                case TEPTRIS_PLAN_SCALAR_RESULT: {
                    teptris_datetime d;
                    switch (teptris_plan_result_array_value_kind_at(res, i,
                                                                    j)) {
                    case TEPTRIS_STRING: {
                        teptris_view v;
                        if (teptris_plan_result_array_string_at(res, i, j, &v) ==
                            TEPTRIS_OK) {
                            rb_ary_push(val, rb_enc_str_new(
                                                 v.ptr, (long)v.len,
                                                 rb_utf8_encoding()));
                        }
                        break;
                    }
                    case TEPTRIS_INTEGER: {
                        int64_t iv;
                        if (teptris_plan_result_array_integer_at(res, i, j,
                                                                 &iv) ==
                            TEPTRIS_OK) {
                            rb_ary_push(val, LL2NUM(iv));
                        }
                        break;
                    }
                    case TEPTRIS_FLOAT: {
                        double dv;
                        if (teptris_plan_result_array_float_at(res, i, j, &dv) ==
                            TEPTRIS_OK) {
                            rb_ary_push(val, DBL2NUM(dv));
                        }
                        break;
                    }
                    case TEPTRIS_BOOLEAN: {
                        bool bv;
                        if (teptris_plan_result_array_boolean_at(res, i, j,
                                                                 &bv) ==
                            TEPTRIS_OK) {
                            rb_ary_push(val, bv ? Qtrue : Qfalse);
                        }
                        break;
                    }
                    case TEPTRIS_DATETIME_OFFSET:
                    case TEPTRIS_DATETIME_LOCAL:
                    case TEPTRIS_DATE_LOCAL:
                    case TEPTRIS_TIME_LOCAL:
                        if (teptris_plan_result_array_datetime_at(res, i, j,
                                                                  &d) ==
                            TEPTRIS_OK) {
                            rb_ary_push(
                                val,
                                teptris_plan_result_array_value_kind_at(
                                    res, i, j) == TEPTRIS_DATE_LOCAL
                                    ? rb_funcall(cDate, rb_intern("new"), 4,
                                                 INT2FIX(d.year),
                                                 INT2FIX(d.month),
                                                 INT2FIX(d.day), gregorian_start)
                                    : dt_string(&d, TEPTRIS_TIME_LOCAL));
                        }
                        break;
                    default:
                        rb_ary_push(val, Qnil);
                        break;
                    }
                    break;
                }
                case TEPTRIS_PLAN_TABLE: {
                    teptris_plan_result *sub =
                        teptris_plan_result_array_entry_at(res, i, j);
                    if (sub != NULL) {
                        rb_ary_push(val, asm_rows(
                                             p, sub,
                                             teptris_plan_row_sub_at(p, plan_idx,
                                                                  i)));
                        teptris_plan_result_view_free(sub);
                    }
                    break;
                }
                default:
                    rb_ary_push(val, Qnil);
                    break;
                }
            }
            break;
        }
        case TEPTRIS_PLAN_TABLE: {
            teptris_plan_result *sub = teptris_plan_result_row_view(res, i);
            if (sub != NULL) {
                val = asm_rows(p, sub, teptris_plan_row_sub_at(p, plan_idx, i));
                teptris_plan_result_view_free(sub);
            }
            break;
        }
        case TEPTRIS_PLAN_RAW_RESULT: {
            const teptris_node *raw = teptris_plan_result_raw_at(res, i);
            if (raw != NULL) {
                val = obj_from_node(raw, 0, NULL);
            }
            break;
        }
        default:
            break;
        }
        rb_hash_aset(h, k, val);
    }
    return h;
}

static VALUE ext_plan_build(VALUE self, VALUE rows, VALUE first_row)
{
    Check_Type(rows, T_ARRAY);
    Check_Type(first_row, T_ARRAY);
    long nrows = RARRAY_LEN(rows);
    long nplans = RARRAY_LEN(first_row) - 1;
    if (nplans < 1 || nrows < 1) {
        raise_teptris("plan needs >= 1 plan and >= 1 row");
    }
    teptris_plan_row *crows = calloc((size_t)nrows, sizeof(*crows));
    /* bytes-vs-count: this must be (nplans+1) * sizeof(uint32_t) — the
     * byte-sized malloc overflows the heap and musl's allocator segfaults
     * where glibc/darwin absorb it */
    uint32_t *cfirst = malloc(((size_t)nplans + 1) * sizeof(*cfirst));
    if (crows == NULL || cfirst == NULL) {
        free(crows);
        free(cfirst);
        raise_teptris("out of memory building plan");
    }
    for (long i = 0; i < nrows; i++) {
        VALUE row = rb_ary_entry(rows, i);
        Check_Type(row, T_ARRAY);
        VALUE name = rb_ary_entry(row, 0);
        SafeStringValue(name);
        crows[i].name = strdup(StringValueCStr(name));
        crows[i].kind = (uint8_t)NUM2UINT(rb_ary_entry(row, 1));
        crows[i].sub = (uint32_t)NUM2UINT(rb_ary_entry(row, 2));
    }
    for (long i = 0; i <= nplans; i++) {
        cfirst[i] = (uint32_t)NUM2UINT(rb_ary_entry(first_row, i));
    }
    teptris_plan_spec spec = {TEPTRIS_PLAN_ABI_VERSION, (uint32_t)nplans,
                              crows, cfirst};
    teptris_status st;
    teptris_plan *plan = teptris_plan_build(&spec, &st);
    free(crows);
    free(cfirst);
    if (plan == NULL) {
        char msg[96];
        snprintf(msg, sizeof msg, "invalid plan spec (status %d)", (int)st);
        raise_teptris(msg);
    }
    return TypedData_Wrap_Struct(rb_cObject, &plan_type, plan);
}

static VALUE ext_plan_emit(VALUE self, VALUE rb_plan, VALUE toml)
{
    teptris_plan *plan;
    TypedData_Get_Struct(rb_plan, teptris_plan, &plan_type, plan);
    StringValue(toml);
    teptris_document *doc = NULL;
    teptris_status st =
        teptris_parse(RSTRING_PTR(toml), (size_t)RSTRING_LEN(toml), NULL, &doc);
    if (st != TEPTRIS_OK) {
        const teptris_error *e = teptris_document_error(doc);
        VALUE ex = rb_exc_new(eParseError, e->message, (long)strlen(e->message));
        set_error_fields(ex, e);
        teptris_document_free(doc);
        rb_exc_raise(ex);
    }
    teptris_plan_result *res =
        teptris_plan_walk(plan, teptris_document_root(doc), &st);
    if (res == NULL) {
        teptris_document_free(doc);
        char msg[96];
        snprintf(msg, sizeof msg, "plan walk failed (status %d)", (int)st);
        raise_teptris(msg);
    }
    VALUE out = asm_rows(plan, res, 0);
    teptris_plan_result_free(res);
    teptris_document_free(doc);
    return out;
}

/* The retained-document walk (teptris_plan_walk's own face): walk a
 * load_doc() handle against the plan — one parse, many walks (and
 * one document may serve several plans). Same shape as plan_emit. */
static VALUE ext_plan_emit_doc(VALUE self, VALUE rb_plan, VALUE rbdoc)
{
    teptris_plan *plan;
    TypedData_Get_Struct(rb_plan, teptris_plan, &plan_type, plan);
    doc_owner *d;
    TypedData_Get_Struct(rbdoc, doc_owner, &doc_owner_type, d);
    teptris_status st;
    teptris_plan_result *res =
        teptris_plan_walk(plan, teptris_document_root(d->doc), &st);
    if (res == NULL) {
        char msg[96];
        snprintf(msg, sizeof msg, "plan walk failed (status %d)", (int)st);
        raise_teptris(msg);
    }
    VALUE out = asm_rows(plan, res, 0);
    teptris_plan_result_free(res);
    return out;
}


/* ---- lazy mode (#79) ----------------------------------------------
 * load_lazy returns a LazyValue wrapping the parsed tree: scalar
 * access materializes scalars only, tables/arrays stay wrapped until
 * walked. The document and the borrowed-input String live in a
 * single owner object every wrapper references, so GC lifetime is
 * one edge deep. Free order is GC-driven via TypedData dfree. */

static VALUE cLazyOwner, cLazyValue;

typedef struct {
    teptris_document *doc;
    VALUE input; /* single-doc path: owned frozen copy (GC-marked) */
    char *buf;   /* batch path: owned input copy the doc's views use */
    size_t len;  /* input bytes: sizes the key cache on materialization */
} lazy_owner;

typedef struct {
    VALUE owner; /* LazyOwner: keeps doc + input alive */
    const teptris_node *node;
} lazy_value;

static void lazy_owner_free(void *p) {
    lazy_owner *o = (lazy_owner *)p;
    if (o->doc != NULL) teptris_document_free(o->doc);
    if (o->buf != NULL) xfree(o->buf);
    xfree(o);
}
static size_t lazy_owner_size(const void *p) { return sizeof(lazy_owner); }
static void lazy_owner_mark(void *p)
{
    lazy_owner *o = (lazy_owner *)p;
    if (o->input) rb_gc_mark(o->input); /* roots the single-path copy */
}
static const rb_data_type_t lazy_owner_type = {
    "TeptrisExt/LazyOwner",
    {lazy_owner_mark, lazy_owner_free, lazy_owner_size, NULL, 0},
    NULL, NULL, RUBY_TYPED_FREE_IMMEDIATELY};

static void lazy_value_mark(void *p) {
    lazy_value *v = (lazy_value *)p;
    rb_gc_mark(v->owner);
}
static void lazy_value_free(void *p) { xfree(p); }
static size_t lazy_value_size(const void *p) { return sizeof(lazy_value); }
static const rb_data_type_t lazy_value_type = {
    "TeptrisExt/LazyValue",
    {lazy_value_mark, lazy_value_free, lazy_value_size, NULL, 0},
    NULL, NULL, RUBY_TYPED_FREE_IMMEDIATELY};

static VALUE lazy_wrap(VALUE owner, const teptris_node *n) {
    lazy_value *v;
    VALUE obj = TypedData_Make_Struct(cLazyValue, lazy_value,
                                      &lazy_value_type, v);
    v->owner = owner;
    v->node = n;
    return obj;
}

static lazy_value *lazy_self(VALUE self) {
    lazy_value *v;
    TypedData_Get_Struct(self, lazy_value, &lazy_value_type, v);
    return v;
}

static VALUE ext_load_lazy(VALUE self, VALUE toml) {
    StringValue(toml);
    lazy_owner *o;
    VALUE owner = TypedData_Make_Struct(cLazyOwner, lazy_owner,
                                        &lazy_owner_type, o);
    o->doc = NULL;
    o->buf = NULL;
    o->input = rb_str_new_frozen(toml); /* owned frozen copy */
    o->len = (size_t)RSTRING_LEN(o->input);
    teptris_status st = teptris_parse(RSTRING_PTR(o->input),
                                      (size_t)RSTRING_LEN(o->input),
                                      NULL, &o->doc);
    if (st != TEPTRIS_OK) {
        const teptris_error *e = teptris_document_error(o->doc);
        VALUE ex = rb_exc_new(eParseError, e->message,
                              (long)strlen(e->message));
        set_error_fields(ex, e);
        rb_exc_raise(ex); /* owner GC-frees the failed doc */
    }
    return lazy_wrap(owner, teptris_document_root(o->doc));
}

static VALUE lazy_kind(VALUE self) {
    switch (teptris_node_kind(lazy_self(self)->node)) {
    case TEPTRIS_TABLE: return ID2SYM(rb_intern("table"));
    case TEPTRIS_ARRAY: return ID2SYM(rb_intern("array"));
    default: return ID2SYM(rb_intern("scalar"));
    }
}

static VALUE lazy_size(VALUE self) {
    const teptris_node *n = lazy_self(self)->node;
    switch (teptris_node_kind(n)) {
    case TEPTRIS_TABLE: return SIZET2NUM(teptris_node_table_length(n));
    case TEPTRIS_ARRAY: return SIZET2NUM(teptris_node_array_length(n));
    default: return Qnil;
    }
}

/* table: iterate entries; array: iterate items; scalar: raise */
static VALUE lazy_each(VALUE self) {
    RETURN_SIZED_ENUMERATOR(self, 0, 0, 0);
    const teptris_node *n = lazy_self(self)->node;
    switch (teptris_node_kind(n)) {
    case TEPTRIS_TABLE: {
        size_t len = teptris_node_table_length(n);
        for (size_t i = 0; i < len; i++) {
            teptris_view key;
            const teptris_node *v = teptris_node_table_at(n, i, &key);
            VALUE kv = rb_ary_new_capa(2);
            rb_ary_push(kv, rb_enc_str_new(key.ptr, (long)key.len,
                                           rb_utf8_encoding()));
            rb_ary_push(kv, lazy_wrap(lazy_self(self)->owner, v));
            rb_yield(kv);
        }
        break;
    }
    case TEPTRIS_ARRAY: {
        size_t len = teptris_node_array_length(n);
        for (size_t i = 0; i < len; i++)
            rb_yield(lazy_wrap(lazy_self(self)->owner,
                               teptris_node_array_at(n, i)));
        break;
    }
    default:
        raise_teptris("scalar node has nothing to iterate");
    }
    return self;
}

/* [] is polymorphic by node kind: tables take string keys (hash
 * index), arrays take integer indices (contiguous array) - both O(1)
 * per access, which is the whole point of the lazy mode */
static VALUE lazy_get(VALUE self, VALUE key) {
    lazy_value *v = lazy_self(self);
    const teptris_node *child = NULL;
    switch (teptris_node_kind(v->node)) {
    case TEPTRIS_TABLE: {
        const char *k;
        long kl;
        if (RB_TYPE_P(key, T_STRING)) {
            k = RSTRING_PTR(key); kl = RSTRING_LEN(key);
        } else {
            key = rb_funcall(key, rb_intern("to_s"), 0);
            k = RSTRING_PTR(key); kl = RSTRING_LEN(key);
        }
        child = teptris_node_table_get(v->node, k, (size_t)kl);
        break;
    }
    case TEPTRIS_ARRAY: {
        long i = NUM2LONG(key);
        if (i < 0) i += (long)teptris_node_array_length(v->node);
        child = teptris_node_array_at(v->node, (size_t)i);
        break;
    }
    default:
        raise_teptris("scalar node is not subscriptable");
    }
    if (child == NULL) return Qnil;
    return lazy_wrap(v->owner, child);
}

static VALUE lazy_dig(int argc, VALUE *argv, VALUE self) {
    VALUE cur = self;
    for (long i = 0; i < argc; i++) {
        VALUE nxt = rb_funcall(cur, rb_intern("[]"), 1, argv[i]);
        if (nxt == Qnil || nxt == Qundef) return Qnil;
        cur = nxt;
    }
    return cur;
}

/* full materialization: the eager path, owned */
static VALUE lazy_to(VALUE self) {
    lazy_value *v = lazy_self(self);
    lazy_owner *o;
    TypedData_Get_Struct(v->owner, lazy_owner, &lazy_owner_type, o);
    keycache kc;
    kc_init(&kc, o->len);
    VALUE out = obj_from_node(v->node, 0, &kc);
    kc_free(&kc);
    return out;
}

/* ---------------------------------------------------------------- batch --
 * Many-small batch path (teptris-ruby#108 ask 3, complements the C
 * `teptris_parse_batch`): accept an Array of TOML strings + an options
 * hash, parse every entry in one C call (one opts struct, one
 * per-doc-status report), and return one Ruby Hash per document. The
 * options bag is parsed ONCE and shared across the batch — per-doc
 * safe_load/datetime_policy work happens in C, not in N Ruby frames.
 * On the alloc-fail path the C call leaves no partial docs; the Ruby
 * caller sees a Teptris::Error. Per-doc parse failures are collected
 * alongside the successes in a parallel array (the lazy variant
 * raises on the first failure so callers can `rescue` without losing
 * the partial batch). */

/* Combined scratch layout — one alloc, four arrays packed end-to-end.
 * Splitting into four mallocs showed up as the dominant cost in the
 * per-doc benchmark for tiny docs (4× malloc/free per call, 16–64 KB
 * of scratch per call). One alloc amortizes the heap and the cache. */
typedef struct {
    const char **data;
    size_t *lens;
    teptris_document **docs;
    teptris_status *statuses;
} batch_scratch;

static void batch_scratch_free(batch_scratch *s) {
    free(s->data);
    free(s);
}

static batch_scratch *batch_scratch_alloc(long n) {
    batch_scratch *s = (batch_scratch *)malloc(sizeof(*s));
    if (s == NULL) return NULL;
    size_t bytes =
        (size_t)n * (sizeof(const char *) + sizeof(size_t) +
                     sizeof(teptris_document *) + sizeof(teptris_status));
    void *blob = malloc(bytes);
    if (blob == NULL) {
        free(s);
        return NULL;
    }
    char *p = (char *)blob;
    s->data = (const char **)p;
    p += (size_t)n * sizeof(const char *);
    s->lens = (size_t *)p;
    p += (size_t)n * sizeof(size_t);
    s->docs = (teptris_document **)p;
    p += (size_t)n * sizeof(teptris_document *);
    s->statuses = (teptris_status *)p;
    return s;
}

static unsigned flags_from_opts(VALUE opts) {
    unsigned flags = 0;
    if (NIL_P(opts)) return 0;
    VALUE sd = rb_hash_aref(opts, ID2SYM(rb_intern("string_datetimes")));
    VALUE ft = rb_hash_aref(opts, ID2SYM(rb_intern("forbid_time")));
    VALUE fd = rb_hash_aref(opts, ID2SYM(rb_intern("forbid_date")));
    if (RTEST(sd)) flags |= FMT_STRING_DATES;
    if (RTEST(ft)) flags |= FMT_FORBID_TIME;
    if (RTEST(fd)) flags |= FMT_FORBID_DATE;
    return flags;
}

/* Parse-only batch (returns an Array of Lazy wrappers, one per doc):
 * eager parse, deferred materialization. Same per-doc error semantics
 * as ext_load_lazy. */
struct batch_parse_arg {
    const char **data;
    size_t *lens;
    size_t n;
    teptris_document **docs;
    teptris_status *statuses;
    teptris_status batch;
};

static void *batch_parse_without_gvl(void *p)
{
    struct batch_parse_arg *a = (struct batch_parse_arg *)p;
    a->batch = teptris_parse_batch(a->data, a->lens, a->n, NULL,
                                   a->docs, a->statuses);
    return NULL;
}

static VALUE ext_load_lazy_batch(VALUE self, VALUE strings) {
    Check_Type(strings, T_ARRAY);
    long n = RARRAY_LEN(strings);
    if (n == 0) return rb_ary_new();
    batch_scratch *s = batch_scratch_alloc(n);
    if (s == NULL) {
        char msg[96];
        snprintf(msg, sizeof msg,
                 "out of memory batching %ld documents", n);
        raise_teptris(msg);
    }
    /* the batch parse is pure C: pin every input (one tmp lock per
     * string - repeated objects dup; frozen strings cannot take the
     * lock, yet compaction can move them) and release the GVL for the
     * whole parse */
    /* the batch parse is pure C over private copies: a Ruby-string
     * buffer can move under a concurrent compacting GC, and locktmp
     * does not pin on every platform - copies are C memory, immovable
     * by construction. Each LazyOwner owns its copy (freed with the
     * owner): the lazy nodes view these buffers until materialized. */
    char **bufs = ALLOC_N(char *, n);
    for (long i = 0; i < n; i++) {
        VALUE str = rb_ary_entry(strings, i);
        StringValue(str); /* raises TypeError if not coercible */
        long len = RSTRING_LEN(str);
        bufs[i] = ALLOC_N(char, (size_t)len + 1);
        memcpy(bufs[i], RSTRING_PTR(str), (size_t)len);
        s->data[i] = bufs[i];
        s->lens[i] = (size_t)len;
    }
    struct batch_parse_arg arg = {s->data, s->lens, (size_t)n,
                                  s->docs, s->statuses, TEPTRIS_OK};
    rb_thread_call_without_gvl(batch_parse_without_gvl, &arg,
                               RUBY_UBF_IO, NULL);
    teptris_status batch = arg.batch;
    long first_fail = -1;
    for (long i = 0; i < n; i++) {
        if (s->statuses[i] != TEPTRIS_OK && first_fail == -1) first_fail = i;
    }
    if (first_fail != -1) {
        const teptris_error *e = teptris_document_error(s->docs[first_fail]);
        char msg[192];
        snprintf(msg, sizeof msg, "document %ld: %s", first_fail,
                 e->message);
        VALUE ex = rb_exc_new(eParseError, msg, (long)strlen(msg));
        set_error_fields(ex, e);
        rb_iv_set(ex, "@index", LONG2NUM(first_fail));
        for (long i = 0; i < n; i++) teptris_document_free(s->docs[i]);
        batch_scratch_free(s);
        rb_exc_raise(ex);
    }
    VALUE out = rb_ary_new_capa(n);
    for (long i = 0; i < n; i++) {
        lazy_owner *o;
        VALUE owner = TypedData_Make_Struct(cLazyOwner, lazy_owner,
                                            &lazy_owner_type, o);
        o->doc = s->docs[i];
        o->buf = bufs[i]; /* the owner owns this copy */
        o->len = s->lens[i];
        rb_ary_push(out, lazy_wrap(owner, teptris_document_root(s->docs[i])));
    }
    batch_scratch_free(s);
    return out;
}

/* Eager batch: returns Array of Hashes with the same datetime contract
 * as ext_load. opts is parsed once; safe_load semantics apply uniformly.
 * The caller's input Array is read-only; its strings stay referenced
 * for the duration of the C call (no separate keeper Array). */
/* slice-level GVL release: one thread parses K documents under a
 * single release (no per-document GVL ping-pong), then materializes
 * them under the GVL with one shared key cache (batch semantics).
 * All inputs are pinned (dup'd when frozen) across the release. */
struct slice_parse_arg {
    long n;
    const char **data;
    size_t *lens;
    teptris_document **docs;
    teptris_status *stats;
};

static void *slice_parse_without_gvl(void *p)
{
    struct slice_parse_arg *a = (struct slice_parse_arg *)p;
    for (long i = 0; i < a->n; i++) {
        a->docs[i] = NULL;
        a->stats[i] = teptris_parse(a->data[i], a->lens[i], NULL, &a->docs[i]);
    }
    return NULL;
}

static VALUE ext_load_slice(int argc, VALUE *argv, VALUE self) {
    VALUE strs, opts;
    rb_scan_args(argc, argv, "11", &strs, &opts);
    Check_Type(strs, T_ARRAY);
    long n = RARRAY_LEN(strs);
    if (n == 0) return rb_ary_new();
    unsigned flags = flags_from_opts(opts);

    /* the GVL-free parse reads private copies: a Ruby-string buffer
     * can move under a concurrent compacting GC, and locktmp does not
     * pin on every platform (windows ruby 3.3 parsed garbage). Copies
     * are C memory - immovable by construction. Freed after
     * materialization (the docs view them until then). */
    const char **data = ALLOC_N(const char *, n);
    size_t *lens = ALLOC_N(size_t, n);
    teptris_document **docs = ALLOC_N(teptris_document *, n);
    teptris_status *stats = ALLOC_N(teptris_status, n);
    char **bufs = ALLOC_N(char *, n);
    long i;
    for (i = 0; i < n; i++) {
        VALUE str = rb_ary_entry(strs, i);
        StringValue(str);
        long len = RSTRING_LEN(str);
        bufs[i] = ALLOC_N(char, (size_t)len + 1);
        memcpy(bufs[i], RSTRING_PTR(str), (size_t)len);
        data[i] = bufs[i];
        lens[i] = (size_t)len;
    }
    struct slice_parse_arg arg = {n, data, lens, docs, stats};
    rb_thread_call_without_gvl(slice_parse_without_gvl, &arg,
                               RUBY_UBF_IO, NULL);

    VALUE out = rb_ary_new_capa(n);
    size_t total = 0;
    for (i = 0; i < n; i++) total += lens[i];
    keycache kc;
    kc_init(&kc, total);
    for (i = 0; i < n; i++) {
        if (stats[i] != TEPTRIS_OK && docs[i] == NULL) {
            const char *msg = "parse failed (out of memory)";
            VALUE ex = rb_exc_new(eParseError, msg, (long)strlen(msg));
            kc_free(&kc);
            xfree(data); xfree(lens); xfree(docs); xfree(stats);
            rb_exc_raise(ex);
        }
        const teptris_error *e = teptris_document_error(docs[i]);
        if (stats[i] != TEPTRIS_OK) {
            char msg[192];
            snprintf(msg, sizeof msg, "document %ld: %s", i, e->message);
            VALUE ex = rb_exc_new(eParseError, msg, (long)strlen(msg));
            set_error_fields(ex, e);
            rb_iv_set(ex, "@index", LONG2NUM(i));
            long j;
            for (j = i; j < n; j++) teptris_document_free(docs[j]);
            kc_free(&kc);
            xfree(data); xfree(lens); xfree(docs); xfree(stats);
            rb_exc_raise(ex);
        }
    }
    for (i = 0; i < n; i++) {
        rb_ary_store(out, i,
                     obj_from_node(teptris_document_root(docs[i]), flags, &kc));
        teptris_document_free(docs[i]);
    }
    kc_free(&kc);
    xfree(data); xfree(lens); xfree(docs); xfree(stats);
    return out;
}

static VALUE ext_load_batch(int argc, VALUE *argv, VALUE self) {
    VALUE strings, opts;
    rb_scan_args(argc, argv, "11", &strings, &opts);
    Check_Type(strings, T_ARRAY);
    long n = RARRAY_LEN(strings);
    if (n == 0) return rb_ary_new();
    unsigned flags = flags_from_opts(opts);
    batch_scratch *s = batch_scratch_alloc(n);
    if (s == NULL) {
        char msg[96];
        snprintf(msg, sizeof msg,
                 "out of memory batching %ld documents", n);
        raise_teptris(msg);
    }
    for (long i = 0; i < n; i++) {
        VALUE str = rb_ary_entry(strings, i);
        StringValue(str);
        s->data[i] = RSTRING_PTR(str);
        s->lens[i] = (size_t)RSTRING_LEN(str);
    }
    teptris_status batch =
        teptris_parse_batch(s->data, s->lens, (size_t)n, NULL,
                            s->docs, s->statuses);
    if (batch != TEPTRIS_OK) {
        batch_scratch_free(s);
        char msg[96];
        snprintf(msg, sizeof msg, "batch parse failed (status %d)",
                 (int)batch);
        raise_teptris(msg);
    }
    long first_fail = -1;
    for (long i = 0; i < n; i++) {
        if (s->statuses[i] != TEPTRIS_OK && first_fail == -1) first_fail = i;
    }
    if (first_fail != -1) {
        const teptris_error *e = teptris_document_error(s->docs[first_fail]);
        char msg[192];
        snprintf(msg, sizeof msg, "document %ld: %s", first_fail,
                 e->message);
        VALUE ex = rb_exc_new(eParseError, msg, (long)strlen(msg));
        set_error_fields(ex, e);
        rb_iv_set(ex, "@index", LONG2NUM(first_fail));
        for (long i = 0; i < n; i++) teptris_document_free(s->docs[i]);
        batch_scratch_free(s);
        rb_exc_raise(ex);
    }
    VALUE out = rb_ary_new_capa(n);
    size_t total = 0;
    for (long i = 0; i < n; i++) total += s->lens[i];
    keycache kc;
    /* one cache across the batch: keys repeat across docs */
    kc_init(&kc, total);
    for (long i = 0; i < n; i++) {
        const teptris_node *root = teptris_document_root(s->docs[i]);
        rb_ary_store(out, i, obj_from_node(root, flags, &kc));
        teptris_document_free(s->docs[i]);
    }
    kc_free(&kc);
    batch_scratch_free(s);
    return out;
}

static VALUE ext_schema_compile(VALUE self, VALUE str);
static VALUE ext_schema_validate(VALUE self, VALUE rsch, VALUE str);
static VALUE ext_schema_validate_doc(VALUE self, VALUE rsch, VALUE rbdoc);

#ifndef TEPTRIS_INIT_SYMBOL
#define TEPTRIS_INIT_SYMBOL Init_teptris_ext
#endif
void TEPTRIS_INIT_SYMBOL(void) {
    /* every module static is written once here and read-only after;
     * call state (key cache, arenas, types) is per-object or per-call */
    rb_ext_ractor_safe(true);
    VALUE m = rb_define_module("TeptrisExt");
    cDoc = rb_define_class_under(m, "Doc", rb_cObject);
    /* opaque handle: no Ruby-side allocation (silences the
     * allocator-undefine warning on reload) */
    rb_undef_alloc_func(cDoc);
    rb_define_method(cDoc, "sourcemap", doc_sourcemap, 0);
    rb_define_method(cDoc, "span", doc_span, 1);
    rb_define_method(cDoc, "get", doc_get, 1);
    rb_define_method(cDoc, "set_value", doc_set_value, 2);
    rb_define_method(cDoc, "table_set", doc_table_set, 3);
    rb_define_method(cDoc, "table_remove", doc_table_remove, 2);
    rb_define_method(cDoc, "rename_key", doc_rename_key, 3);
    rb_define_method(cDoc, "remove_table", doc_remove_table, 1);
    rb_define_method(cDoc, "array_append", doc_array_append, 2);
    rb_define_method(cDoc, "emit_preserving", doc_emit_preserving, 0);
    rb_define_module_function(m, "load", ext_load, -1);
    rb_define_module_function(m, "load_doc", ext_load_doc, -1);
    rb_define_module_function(m, "dump_doc", ext_dump_doc, 1);
    rb_define_module_function(m, "dump_preserving", ext_dump_preserving, 1);
    rb_define_module_function(m, "load_lazy", ext_load_lazy, 1);
    rb_define_module_function(m, "load_batch", ext_load_batch, -1);
    rb_define_module_function(m, "load_slice", ext_load_slice, -1);
    rb_define_module_function(m, "load_lazy_batch", ext_load_lazy_batch, 1);
    cSchema = rb_define_class_under(m, "Schema", rb_cObject);
    rb_undef_alloc_func(cSchema);
    rb_define_module_function(m, "schema_compile", ext_schema_compile, 1);
    rb_define_module_function(m, "schema_validate", ext_schema_validate, 2);
    rb_define_module_function(m, "schema_validate_doc",
                              ext_schema_validate_doc, 2);
    cLazyOwner = rb_define_class_under(m, "LazyOwner", rb_cObject);
    cLazyValue = rb_define_class_under(m, "LazyValue", rb_cObject);
    /* T_DATA-only handles: undefining the allocator silences Ruby's
     * "undefining the allocator of T_DATA class" warning on the first
     * TypedData_Make_Struct and rejects plain .new (cDoc/cSchema do
     * the same above) */
    rb_undef_alloc_func(cLazyOwner);
    rb_undef_alloc_func(cLazyValue);
    rb_define_method(cLazyValue, "kind", lazy_kind, 0);
    rb_define_method(cLazyValue, "size", lazy_size, 0);
    rb_define_method(cLazyValue, "each", lazy_each, 0);
    rb_define_method(cLazyValue, "[]", lazy_get, 1);
    rb_define_method(cLazyValue, "at", lazy_get, 1);
    rb_define_method(cLazyValue, "dig", lazy_dig, -1);
    rb_define_method(cLazyValue, "to_h", lazy_to, 0);
    rb_define_method(cLazyValue, "to_a", lazy_to, 0);
    rb_define_method(cLazyValue, "value", lazy_to, 0);
    rb_define_module_function(m, "dump", ext_dump, 1);
    rb_define_module_function(m, "dump_json_natural", ext_dump_json_natural,
                              1);
    rb_define_module_function(m, "engine_version", ext_version, 0);
    rb_define_module_function(m, "diagnostics", ext_diagnostics, -1);
    rb_define_module_function(m, "edit", ext_edit, 3);
    rb_define_module_function(m, "plan_build", ext_plan_build, 2);
    rb_define_module_function(m, "plan_emit", ext_plan_emit, 2);
    rb_define_module_function(m, "plan_emit_doc", ext_plan_emit_doc, 2);
    /* error/version load first (teptris.rb), then the ext bundle */
    VALUE t = rb_const_get(rb_cObject, rb_intern("Teptris"));
    eError = rb_const_get(t, rb_intern("Error"));
    eParseError = rb_const_get(t, rb_intern("ParseError"));
    cSpan = rb_const_get(t, rb_intern("Span"));
    rb_funcall(rb_mKernel, rb_intern("require"), 1, rb_str_new_cstr("date"));
    cDate = rb_const_get(rb_cObject, rb_intern("Date"));
    gregorian_start = rb_const_get(cDate, rb_intern("GREGORIAN"));
    id_utc_offset = rb_intern("utc_offset");
    id_to_s = rb_intern("to_s");
    id_to_i = rb_intern("to_i");
    id_nsec = rb_intern("nsec");
    /* Compaction safety: class objects stay reachable through their
     * constants (never swept), but GC.compact MOVES them — an
     * unregistered static slot then holds a stale RVALUE and the next
     * rb_raise/rb_funcall through it faults (the windows ruby-4.0
     * segfault, teptris-ruby#161: the suite's GC.compact spec moved
     * Teptris::Error out from under these slots). rb_gc_register_address
     * roots the SLOT, so compaction updates what it points at. */
    rb_gc_register_address(&eError);
    rb_gc_register_address(&eParseError);
    rb_gc_register_address(&cDate);
    rb_gc_register_address(&cDoc);
    rb_gc_register_address(&cLazyOwner);
    rb_gc_register_address(&cLazyValue);
    rb_gc_register_address(&cSchema);
    rb_gc_register_address(&gregorian_start);
}

/* ---------------- schema validation (engine 0.3.20) ----------------
 * compile once, validate many: the compiled schema is an immutable,
 * arena-backed handle wrapped as TypedData (freed by GC). validate
 * parses via the same parse step as load (so ParseError carries
 * line/column) and hands back the engine's JSON array string
 * ("[]" = valid); the Ruby wrapper decodes it. */

typedef struct {
    teptris_schema *sch;
} schema_owner;

static void schema_owner_free(void *p) {
    schema_owner *o = (schema_owner *)p;
    if (o->sch != NULL) teptris_schema_free(o->sch);
    xfree(o);
}
static size_t schema_owner_size(const void *p) { return sizeof(schema_owner); }
static const rb_data_type_t schema_owner_type = {
    "TeptrisExt/Schema",
    {0, schema_owner_free, schema_owner_size, NULL, 0},
    NULL, NULL, RUBY_TYPED_FREE_IMMEDIATELY};

static VALUE ext_schema_compile(VALUE self, VALUE str) {
    StringValue(str);
    long len = RSTRING_LEN(str);
    char *cbuf = ALLOC_N(char, (size_t)len + 1);
    memcpy(cbuf, RSTRING_PTR(str), (size_t)len);
    teptris_schema *sch = NULL;
    char *diag = NULL;
    size_t diag_len = 0;
    teptris_status st =
        teptris_schema_compile(cbuf, (size_t)len, &sch, &diag, &diag_len);
    xfree(cbuf);
    if (st != TEPTRIS_OK || sch == NULL) {
        VALUE msg = diag != NULL ? rb_str_new(diag, (long)diag_len)
                                 : rb_str_new_cstr("invalid schema");
        teptris_diag_free(diag);
        if (sch != NULL) teptris_schema_free(sch);
        rb_raise(eError, "schema rejected: %s", StringValueCStr(msg));
    }
    schema_owner *o;
    VALUE obj = TypedData_Make_Struct(cSchema, schema_owner,
                                      &schema_owner_type, o);
    o->sch = sch;
    return obj;
}

static VALUE ext_schema_validate(VALUE self, VALUE rsch, VALUE str) {
    schema_owner *o;
    TypedData_Get_Struct(rsch, schema_owner, &schema_owner_type, o);
    StringValue(str);
    long len = RSTRING_LEN(str);
    char *cbuf = ALLOC_N(char, (size_t)len + 1);
    memcpy(cbuf, RSTRING_PTR(str), (size_t)len);
    teptris_document *doc = NULL;
    teptris_status pst = parse_document(cbuf, (size_t)len, NULL, &doc);
    if (pst != TEPTRIS_OK) {
        const teptris_error *e = teptris_document_error(doc);
        VALUE ex = rb_exc_new(eParseError, e->message, (long)strlen(e->message));
        set_error_fields(ex, e);
        xfree(cbuf);
        teptris_document_free(doc);
        rb_exc_raise(ex);
    }
    char *buf = NULL;
    size_t out_len = 0;
    teptris_status st =
        teptris_schema_validate_doc(o->sch, doc, &buf, &out_len);
    teptris_document_free(doc);
    xfree(cbuf);
    dump_check(st);
    VALUE out = rb_str_new(buf, (long)out_len);
    free(buf);
    return out;
}

/* The retained-document validation (teptris_schema_validate_doc's
 * own face): validate a load_doc() handle against the compiled
 * schema — one parse, many validations. Same violations JSON as
 * schema_validate. */
static VALUE ext_schema_validate_doc(VALUE self, VALUE rsch, VALUE rbdoc) {
    schema_owner *o;
    TypedData_Get_Struct(rsch, schema_owner, &schema_owner_type, o);
    doc_owner *d;
    TypedData_Get_Struct(rbdoc, doc_owner, &doc_owner_type, d);
    char *buf = NULL;
    size_t out_len = 0;
    dump_check(teptris_schema_validate_doc(o->sch, d->doc, &buf, &out_len));
    VALUE out = rb_str_new(buf, (long)out_len);
    free(buf);
    return out;
}

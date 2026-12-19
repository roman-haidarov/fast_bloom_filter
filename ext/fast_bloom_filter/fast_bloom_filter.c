#include <ruby.h>
#include <float.h>
#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <string.h>

typedef char bloom_requires_binary64[(sizeof(double) == sizeof(uint64_t) && FLT_RADIX == 2 &&
                                      DBL_MANT_DIG == 53 && DBL_MAX_EXP == 1024)
                                         ? 1
                                         : -1];

#define DEFAULT_ERROR_RATE       0.01
#define DEFAULT_TIGHTENING       0.85
#define DEFAULT_INITIAL_CAPACITY 8192

#define MAX_HASHES 20

#define MIN_LAYER_BITS 1024

#define MIN_LOADED_LAYER_BYTES 8
#define MAX_LAYER_BITS         ((uint64_t)1 << 36)
#define MAX_LAYERS             1000

#define LAYER_FPR_FLOOR_RATIO 1e-9

#define MURMUR_SEED   0x9747b28cULL
#define CHECKSUM_SEED 0x2545f491ULL

#define FORMAT_V1       1
#define FORMAT_V2       2
#define FORMAT_V2_MAGIC "FBLF"
#define HEADER_SIZE     48
#define LAYER_META_SIZE 32
#define CHECKSUM_SIZE   8

enum { PROBE_LEGACY = 0, PROBE_MIXED = 1 };

typedef struct {
    size_t capacity;
    size_t count;
    size_t nbits;
    size_t nbytes;
    uint32_t num_hashes;
    uint32_t probe;
    uint8_t bits[];
} BloomLayer;

typedef struct {
    BloomLayer **layers;
    size_t num_layers;
    size_t layers_cap;
    double error_rate;
    double tightening;
    size_t initial_capacity;
    size_t total_count;
} ScalableBloom;

static VALUE cFilter;
static ID id_error_rate, id_initial_capacity, id_tightening, id_lt, id_add_all_each,
    id_count_matches_each;
static ID id_layer, id_capacity, id_count, id_size_bytes, id_num_hashes, id_bits_set, id_total_bits,
    id_fill_ratio, id_target_error_rate, id_estimated_error_rate, id_probe, id_legacy, id_mixed,
    id_total_count, id_num_layers, id_total_bytes, id_total_bits_set, id_layers;

static inline uint64_t read_le64(const uint8_t *p) {
    return (uint64_t)p[0] | (uint64_t)p[1] << 8 | (uint64_t)p[2] << 16 | (uint64_t)p[3] << 24 |
           (uint64_t)p[4] << 32 | (uint64_t)p[5] << 40 | (uint64_t)p[6] << 48 |
           (uint64_t)p[7] << 56;
}

static inline uint32_t read_le32(const uint8_t *p) {
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static inline uint64_t read_partial_le64(const uint8_t *p, size_t len) {
    uint64_t value = 0;
    for (size_t i = 0; i < len; i++)
        value |= (uint64_t)p[i] << (8 * i);
    return value;
}

static inline void write_le64(uint8_t *p, uint64_t v) {
    for (int i = 0; i < 8; i++)
        p[i] = (uint8_t)(v >> (8 * i));
}

static inline void write_le32(uint8_t *p, uint32_t v) {
    for (int i = 0; i < 4; i++)
        p[i] = (uint8_t)(v >> (8 * i));
}

static inline double read_le_double(const uint8_t *p) {
    uint64_t bits = read_le64(p);
    double v;
    memcpy(&v, &bits, sizeof v);
    return v;
}

static inline void write_le_double(uint8_t *p, double v) {
    uint64_t bits;
    memcpy(&bits, &v, sizeof bits);
    write_le64(p, bits);
}

static inline size_t popcount64(uint64_t x) {
#if defined(__GNUC__) || defined(__clang__)
    return (size_t)__builtin_popcountll(x);
#else
    x = x - ((x >> 1) & 0x5555555555555555ULL);
    x = (x & 0x3333333333333333ULL) + ((x >> 2) & 0x3333333333333333ULL);
    x = (x + (x >> 4)) & 0x0F0F0F0F0F0F0F0FULL;
    return (size_t)((x * 0x0101010101010101ULL) >> 56);
#endif
}

static inline uint64_t rotl64(uint64_t x, int r) {
    return (x << r) | (x >> (64 - r));
}

static inline uint64_t fmix64(uint64_t k) {
    k ^= k >> 33;
    k *= 0xff51afd7ed558ccdULL;
    k ^= k >> 33;
    k *= 0xc4ceb9fe1a85ec53ULL;
    k ^= k >> 33;
    return k;
}

static void murmur3_128(const uint8_t *key, size_t len, uint64_t seed, uint64_t *out_h1,
                        uint64_t *out_h2) {
    const size_t nblocks = len / 16;
    const uint64_t c1 = 0x87c37b91114253d5ULL;
    const uint64_t c2 = 0x4cf5ad432745937fULL;
    uint64_t h1 = seed, h2 = seed;

    for (size_t i = 0; i < nblocks; i++) {
        uint64_t k1 = read_le64(key + i * 16);
        uint64_t k2 = read_le64(key + i * 16 + 8);
        k1 *= c1;
        k1 = rotl64(k1, 31);
        k1 *= c2;
        h1 ^= k1;
        h1 = rotl64(h1, 27);
        h1 += h2;
        h1 = h1 * 5 + 0x52dce729;
        k2 *= c2;
        k2 = rotl64(k2, 33);
        k2 *= c1;
        h2 ^= k2;
        h2 = rotl64(h2, 31);
        h2 += h1;
        h2 = h2 * 5 + 0x38495ab5;
    }

    const uint8_t *tail = key + nblocks * 16;
    const size_t tail_len = len & 15;
    if (tail_len > 8) {
        uint64_t k2 = read_partial_le64(tail + 8, tail_len - 8);
        k2 *= c2;
        k2 = rotl64(k2, 33);
        k2 *= c1;
        h2 ^= k2;
    }
    if (tail_len != 0) {
        uint64_t k1 = read_partial_le64(tail, tail_len < 8 ? tail_len : 8);
        k1 *= c1;
        k1 = rotl64(k1, 31);
        k1 *= c2;
        h1 ^= k1;
    }

    h1 ^= (uint64_t)len;
    h2 ^= (uint64_t)len;
    h1 += h2;
    h2 += h1;
    h1 = fmix64(h1);
    h2 = fmix64(h2);
    h1 += h2;
    h2 += h1;
    *out_h1 = h1;
    *out_h2 = h2;
}

static inline void hash_key(VALUE str, uint64_t *h1, uint64_t *h2) {
    murmur3_128((const uint8_t *)RSTRING_PTR(str), (size_t)RSTRING_LEN(str), MURMUR_SEED, h1, h2);
}

static uint64_t layer_bits_limit(void) {
    uint64_t by_size_t = (uint64_t)(SIZE_MAX - sizeof(BloomLayer));
    if (by_size_t > (uint64_t)SIZE_MAX / 8)
        by_size_t = (uint64_t)SIZE_MAX / 8;
    by_size_t *= 8;
    return by_size_t < MAX_LAYER_BITS ? by_size_t : MAX_LAYER_BITS;
}

static double layer_required_bits(size_t capacity, double p, double k) {
    return ceil(k * (double)capacity / -log1p(-pow(p, 1.0 / k)));
}

static int layer_geometry(size_t capacity, double p, uint64_t *out_bits, uint32_t *out_k) {
    const double k_opt = -log2(p);
    const double candidates[2] = {floor(k_opt), ceil(k_opt)};
    double best_bits = HUGE_VAL;
    uint32_t best_k = 1;

    for (int i = 0; i < 2; i++) {
        double kd = candidates[i];
        if (kd < 1)
            kd = 1;
        if (kd > MAX_HASHES)
            kd = MAX_HASHES;
        const double bits = layer_required_bits(capacity, p, kd);
        if (bits < best_bits) {
            best_bits = bits;
            best_k = (uint32_t)kd;
        }
    }

    if (!(best_bits <= (double)layer_bits_limit()))
        return 0;
    uint64_t bits = (uint64_t)best_bits;
    if (bits < MIN_LAYER_BITS)
        bits = MIN_LAYER_BITS;
    bits = (bits + 7) & ~(uint64_t)7;
    *out_bits = bits;
    *out_k = best_k;
    return 1;
}

static double layer_target_fpr(const ScalableBloom *sb, size_t index) {
    const double p = sb->error_rate * (1.0 - sb->tightening) * pow(sb->tightening, (double)index);
    const double floor_p = sb->error_rate * LAYER_FPR_FLOOR_RATIO;
    return p > floor_p ? p : floor_p;
}

static BloomLayer *layer_alloc(size_t capacity, size_t nbits, uint32_t k, uint32_t probe,
                               int zero) {
    const size_t nbytes = nbits / 8;
    const size_t total = sizeof(BloomLayer) + nbytes;
    BloomLayer *l = zero ? (BloomLayer *)ruby_xcalloc(1, total) : (BloomLayer *)ruby_xmalloc(total);
    l->capacity = capacity;
    l->count = 0;
    l->nbits = nbits;
    l->nbytes = nbytes;
    l->num_hashes = k;
    l->probe = probe;
    return l;
}

static BloomLayer *layer_dup(const BloomLayer *src) {
    BloomLayer *l = layer_alloc(src->capacity, src->nbits, src->num_hashes, src->probe, 0);
    l->count = src->count;
    memcpy(l->bits, src->bits, src->nbytes);
    return l;
}

static inline void set_bit(uint8_t *bits, uint64_t pos) {
    bits[pos >> 3] |= (uint8_t)(1u << (pos & 7));
}

static inline int get_bit(const uint8_t *bits, uint64_t pos) {
    return (bits[pos >> 3] >> (pos & 7)) & 1u;
}

static inline uint64_t mulhi64(uint64_t a, uint64_t b) {
#if defined(__SIZEOF_INT128__) && !defined(FAST_BLOOM_FILTER_NO_INT128)
    return (uint64_t)(((unsigned __int128)a * b) >> 64);
#else
    const uint64_t a_lo = (uint32_t)a, a_hi = a >> 32, b_lo = (uint32_t)b, b_hi = b >> 32;
    const uint64_t lo_lo = a_lo * b_lo, hi_lo = a_hi * b_lo, lo_hi = a_lo * b_hi;
    const uint64_t cross = (lo_lo >> 32) + (uint32_t)hi_lo + lo_hi;
    return a_hi * b_hi + (hi_lo >> 32) + (cross >> 32);
#endif
}

static inline uint64_t mixed_position(uint64_t h1, uint64_t h2, uint32_t i, uint64_t m) {
    return mulhi64(fmix64(h1 + (uint64_t)i * h2), m);
}

static void layer_insert(BloomLayer *l, uint64_t h1, uint64_t h2) {
    const uint64_t m = l->nbits;
    const uint32_t k = l->num_hashes;
    if (l->probe == PROBE_MIXED) {
        for (uint32_t i = 0; i < k; i++)
            set_bit(l->bits, mixed_position(h1, h2, i, m));
    } else {
        for (uint32_t i = 0; i < k; i++)
            set_bit(l->bits, (h1 + (uint64_t)i * h2) % m);
    }
}

static int layer_contains(const BloomLayer *l, uint64_t h1, uint64_t h2) {
    const uint64_t m = l->nbits;
    const uint32_t k = l->num_hashes;
    if (l->probe == PROBE_MIXED) {
        for (uint32_t i = 0; i < k; i++)
            if (!get_bit(l->bits, mixed_position(h1, h2, i, m)))
                return 0;
    } else {
        for (uint32_t i = 0; i < k; i++)
            if (!get_bit(l->bits, (h1 + (uint64_t)i * h2) % m))
                return 0;
    }
    return 1;
}

static size_t bits_set(const uint8_t *bits, size_t nbytes) {
    size_t n = 0, i = 0;
    for (; i + 8 <= nbytes; i += 8) {
        uint64_t w;
        memcpy(&w, bits + i, 8);
        n += popcount64(w);
    }
    for (; i < nbytes; i++)
        n += popcount64(bits[i]);
    return n;
}

static size_t layer_bits_set(const BloomLayer *l) {
    return bits_set(l->bits, l->nbytes);
}

static void bloom_free(void *ptr) {
    ScalableBloom *sb = (ScalableBloom *)ptr;
    if (!sb)
        return;
    for (size_t i = 0; i < sb->num_layers; i++)
        ruby_xfree(sb->layers[i]);
    ruby_xfree(sb->layers);
    ruby_xfree(sb);
}

static size_t bloom_memsize(const void *ptr) {
    const ScalableBloom *sb = (const ScalableBloom *)ptr;
    if (!sb)
        return 0;
    size_t total = sizeof(ScalableBloom) + sb->layers_cap * sizeof(BloomLayer *);
    for (size_t i = 0; i < sb->num_layers; i++)
        total += sizeof(BloomLayer) + sb->layers[i]->nbytes;
    return total;
}

static const rb_data_type_t bloom_type = {
    "FastBloomFilter::Filter",
    {NULL, bloom_free, bloom_memsize},
    NULL,
    NULL,
    RUBY_TYPED_FREE_IMMEDIATELY | RUBY_TYPED_WB_PROTECTED,
};

static VALUE bloom_alloc(VALUE klass) {
    ScalableBloom *sb;
    return TypedData_Make_Struct(klass, ScalableBloom, &bloom_type, sb);
}

static ScalableBloom *bloom_struct(VALUE obj) {
    ScalableBloom *sb;
    TypedData_Get_Struct(obj, ScalableBloom, &bloom_type, sb);
    return sb;
}

static ScalableBloom *get_bloom(VALUE obj) {
    ScalableBloom *sb = bloom_struct(obj);
    if (sb->num_layers == 0)
        rb_raise(rb_eRuntimeError, "uninitialized FastBloomFilter::Filter");
    return sb;
}

static ScalableBloom *staging_new(VALUE *holder) {
    *holder = bloom_alloc(cFilter);
    rb_obj_hide(*holder);
    return (ScalableBloom *)RTYPEDDATA_DATA(*holder);
}

static void reserve_layers(ScalableBloom *sb, size_t extra) {
    if (extra > MAX_LAYERS - sb->num_layers)
        rb_raise(rb_eRangeError, "a filter can have at most %d layers", MAX_LAYERS);
    const size_t need = sb->num_layers + extra;
    if (need <= sb->layers_cap)
        return;
    size_t cap = sb->layers_cap ? sb->layers_cap : 4;
    while (cap < need)
        cap *= 2;
    sb->layers = (BloomLayer **)ruby_xrealloc2(sb->layers, cap, sizeof(BloomLayer *));
    sb->layers_cap = cap;
}

static BloomLayer *build_layer(const ScalableBloom *sb, size_t index, size_t capacity, VALUE exc) {
    uint64_t nbits;
    uint32_t k;
    if (!layer_geometry(capacity, layer_target_fpr(sb, index), &nbits, &k))
        rb_raise(exc, "a layer for %zu keys at this error rate would exceed %llu bits", capacity,
                 (unsigned long long)layer_bits_limit());
    return layer_alloc(capacity, (size_t)nbits, k, PROBE_MIXED, 1);
}

static BloomLayer *insertion_layer(ScalableBloom *sb) {
    BloomLayer *last = sb->layers[sb->num_layers - 1];
    if (last->count < last->capacity)
        return last;
    if (last->capacity > SIZE_MAX / 2)
        rb_raise(rb_eRangeError, "filter cannot grow: layer capacity would overflow");
    reserve_layers(sb, 1);
    BloomLayer *l = build_layer(sb, sb->num_layers, last->capacity * 2, rb_eRangeError);
    sb->layers[sb->num_layers++] = l;
    return l;
}

static int bloom_contains(const ScalableBloom *sb, uint64_t h1, uint64_t h2) {
    for (size_t i = sb->num_layers; i-- > 0;) {
        const BloomLayer *l = sb->layers[i];
        if (l->count != 0 && layer_contains(l, h1, h2))
            return 1;
    }
    return 0;
}

static void check_insert_count(const ScalableBloom *sb) {
    if (sb->total_count == SIZE_MAX)
        rb_raise(rb_eRangeError, "filter insertion count would overflow");
}

static void record_insert(ScalableBloom *sb, BloomLayer *l, uint64_t h1, uint64_t h2) {
    layer_insert(l, h1, h2);
    l->count++;
    sb->total_count++;
}

static double opt_probability(VALUE v, double dflt, const char *name) {
    if (v == Qundef || NIL_P(v))
        return dflt;
    const double x = NUM2DBL(v);
    if (!(x > 0.0 && x < 1.0))
        rb_raise(rb_eArgError, "%s must be greater than 0 and less than 1", name);
    return x;
}

static size_t float_capacity(double d) {
    if (!(d >= 1.0 && d == floor(d) && d < (double)SIZE_MAX))
        rb_raise(rb_eArgError, "initial_capacity must be a positive integer");
    return (size_t)d;
}

static size_t opt_capacity(VALUE v) {
    if (v == Qundef || NIL_P(v))
        return DEFAULT_INITIAL_CAPACITY;
    if (RB_FLOAT_TYPE_P(v))
        return float_capacity(RFLOAT_VALUE(v));
    if (!RB_INTEGER_TYPE_P(v))
        rb_raise(rb_eTypeError, "initial_capacity must be an Integer");
    if (RTEST(rb_funcall(v, id_lt, 1, INT2FIX(1))))
        rb_raise(rb_eArgError, "initial_capacity must be a positive integer");
    return NUM2SIZET(v);
}

static VALUE bloom_initialize(int argc, VALUE *argv, VALUE self) {
    ScalableBloom *sb = bloom_struct(self);
    VALUE opts = Qnil;
    VALUE vals[3] = {Qundef, Qundef, Qundef};
    const ID ids[3] = {id_error_rate, id_initial_capacity, id_tightening};

    rb_scan_args(argc, argv, "0:", &opts);
    if (!NIL_P(opts))
        rb_get_kwargs(opts, ids, 0, 3, vals);

    const double error_rate = opt_probability(vals[0], DEFAULT_ERROR_RATE, "error_rate");
    const size_t initial_capacity = opt_capacity(vals[1]);
    const double tightening = opt_probability(vals[2], DEFAULT_TIGHTENING, "tightening");

    rb_check_frozen(self);
    if (sb->num_layers != 0)
        rb_raise(rb_eRuntimeError, "FastBloomFilter::Filter is already initialized");

    sb->error_rate = error_rate;
    sb->tightening = tightening;
    sb->initial_capacity = initial_capacity;
    sb->total_count = 0;

    reserve_layers(sb, 1);
    BloomLayer *first = build_layer(sb, 0, initial_capacity, rb_eArgError);
    sb->layers[0] = first;
    sb->num_layers = 1;
    return self;
}

static VALUE bloom_init_copy(VALUE self, VALUE orig) {
    if (self == orig)
        return self;
    rb_check_frozen(self);
    ScalableBloom *dst = bloom_struct(self);
    const ScalableBloom *src = get_bloom(orig);
    if (dst->num_layers != 0)
        rb_raise(rb_eRuntimeError, "FastBloomFilter::Filter is already initialized");

    reserve_layers(dst, src->num_layers);
    VALUE holder;
    ScalableBloom *stage = staging_new(&holder);
    reserve_layers(stage, src->num_layers);
    for (size_t i = 0; i < src->num_layers; i++) {
        BloomLayer *copy = layer_dup(src->layers[i]);
        stage->layers[stage->num_layers] = copy;
        stage->num_layers++;
    }

    memcpy(dst->layers, stage->layers, src->num_layers * sizeof(BloomLayer *));
    stage->num_layers = 0;
    dst->num_layers = src->num_layers;
    dst->error_rate = src->error_rate;
    dst->tightening = src->tightening;
    dst->initial_capacity = src->initial_capacity;
    dst->total_count = src->total_count;
    RB_GC_GUARD(holder);
    return self;
}

static VALUE bloom_add(VALUE self, VALUE key) {
    uint64_t h1, h2;
    key = StringValue(key);
    hash_key(key, &h1, &h2);
    rb_check_frozen(self);
    ScalableBloom *sb = get_bloom(self);
    check_insert_count(sb);
    record_insert(sb, insertion_layer(sb), h1, h2);
    return self;
}

static VALUE bloom_add_if_absent(VALUE self, VALUE key) {
    uint64_t h1, h2;
    key = StringValue(key);
    hash_key(key, &h1, &h2);
    rb_check_frozen(self);
    ScalableBloom *sb = get_bloom(self);
    if (bloom_contains(sb, h1, h2))
        return Qfalse;
    check_insert_count(sb);
    record_insert(sb, insertion_layer(sb), h1, h2);
    return Qtrue;
}

static VALUE bloom_include(VALUE self, VALUE key) {
    uint64_t h1, h2;
    key = StringValue(key);
    hash_key(key, &h1, &h2);
    return bloom_contains(get_bloom(self), h1, h2) ? Qtrue : Qfalse;
}

static VALUE bloom_add_all(VALUE self, VALUE keys) {
    rb_check_frozen(self);
    get_bloom(self);
    if (CLASS_OF(keys) != rb_cArray)
        return rb_funcall(self, id_add_all_each, 1, keys);
    for (long i = 0; i < RARRAY_LEN(keys); i++)
        bloom_add(self, RARRAY_AREF(keys, i));
    return self;
}

static VALUE bloom_count_possible_matches(VALUE self, VALUE keys) {
    get_bloom(self);
    if (CLASS_OF(keys) != rb_cArray)
        return rb_funcall(self, id_count_matches_each, 1, keys);
    size_t hits = 0;
    for (long i = 0; i < RARRAY_LEN(keys); i++) {
        if (bloom_include(self, RARRAY_AREF(keys, i)) == Qtrue)
            hits++;
    }
    return SIZET2NUM(hits);
}

static VALUE bloom_clear(VALUE self) {
    rb_check_frozen(self);
    ScalableBloom *sb = get_bloom(self);
    BloomLayer *fresh = build_layer(sb, 0, sb->initial_capacity, rb_eRangeError);
    for (size_t i = 0; i < sb->num_layers; i++)
        ruby_xfree(sb->layers[i]);
    sb->layers[0] = fresh;
    sb->num_layers = 1;
    sb->total_count = 0;
    return self;
}

static VALUE bloom_count(VALUE self) {
    return SIZET2NUM(get_bloom(self)->total_count);
}

static VALUE bloom_num_layers(VALUE self) {
    return SIZET2NUM(get_bloom(self)->num_layers);
}

static void check_merge_layer(const BloomLayer *la, const BloomLayer *lb, size_t index) {
    if (la->capacity != lb->capacity || la->nbits != lb->nbits ||
        la->num_hashes != lb->num_hashes || la->probe != lb->probe)
        rb_raise(rb_eArgError, "cannot merge: layer %zu has a different layout", index);
    if (lb->count > la->capacity - la->count)
        rb_raise(rb_eArgError,
                 "cannot merge: layer %zu would hold %zu + %zu keys, more than its "
                 "capacity of %zu (the false-positive rate would exceed the target)",
                 index, la->count, lb->count, la->capacity);
}

static size_t merge_compatible_layers(const ScalableBloom *a, const ScalableBloom *b) {
    if (a->error_rate != b->error_rate || a->tightening != b->tightening ||
        a->initial_capacity != b->initial_capacity)
        rb_raise(rb_eArgError, "cannot merge filters created with different error_rate, "
                               "tightening or initial_capacity");

    const size_t common = a->num_layers < b->num_layers ? a->num_layers : b->num_layers;
    for (size_t i = 0; i < common; i++)
        check_merge_layer(a->layers[i], b->layers[i], i);
    return common;
}

static void or_bits(uint8_t *restrict dst, const uint8_t *restrict src, size_t nbytes) {
    size_t j = 0;
    for (; j + 8 <= nbytes; j += 8) {
        uint64_t a, b;
        memcpy(&a, dst + j, 8);
        memcpy(&b, src + j, 8);
        a |= b;
        memcpy(dst + j, &a, 8);
    }
    for (; j < nbytes; j++)
        dst[j] |= src[j];
}

static void merge_layer_bits(ScalableBloom *a, const ScalableBloom *b, size_t common) {
    for (size_t i = 0; i < common; i++) {
        BloomLayer *la = a->layers[i];
        const BloomLayer *lb = b->layers[i];
        or_bits(la->bits, lb->bits, la->nbytes);
        la->count += lb->count;
    }
}

static VALUE bloom_merge(VALUE self, VALUE other) {
    rb_check_frozen(self);
    ScalableBloom *a = get_bloom(self);
    const ScalableBloom *b = get_bloom(other);
    if (a == b)
        return self;

    const size_t common = merge_compatible_layers(a, b);
    if (b->total_count > SIZE_MAX - a->total_count)
        rb_raise(rb_eRangeError, "merged insertion count would overflow");

    const size_t extra = b->num_layers - common;
    VALUE holder = Qnil;
    ScalableBloom *stage = NULL;
    if (extra) {
        stage = staging_new(&holder);
        reserve_layers(stage, extra);
        for (size_t i = common; i < b->num_layers; i++) {
            BloomLayer *copy = layer_dup(b->layers[i]);
            stage->layers[stage->num_layers] = copy;
            stage->num_layers++;
        }
        reserve_layers(a, extra);
    }

    merge_layer_bits(a, b, common);
    if (stage) {
        for (size_t i = 0; i < extra; i++)
            a->layers[a->num_layers++] = stage->layers[i];
        stage->num_layers = 0;
    }
    a->total_count += b->total_count;
    RB_GC_GUARD(holder);
    return self;
}

#define HSET(h, id, v) rb_hash_aset((h), ID2SYM(id), (v))

static VALUE bloom_stats(VALUE self) {
    const ScalableBloom *sb = get_bloom(self);
    uint64_t total_bytes = 0, total_bits = 0, total_bits_set = 0;
    double log_pass = 0.0;
    VALUE layers = rb_ary_new_capa((long)sb->num_layers);

    for (size_t i = 0; i < sb->num_layers; i++) {
        const BloomLayer *l = sb->layers[i];
        const size_t set = layer_bits_set(l);
        const double fill = (double)set / (double)l->nbits;
        const double est = pow(fill, (double)l->num_hashes);
        const double target = layer_target_fpr(sb, i);
        total_bytes += l->nbytes;
        total_bits += l->nbits;
        total_bits_set += set;
        log_pass += log1p(-est);

        VALUE h = rb_hash_new();
        HSET(h, id_layer, SIZET2NUM(i));
        HSET(h, id_capacity, SIZET2NUM(l->capacity));
        HSET(h, id_count, SIZET2NUM(l->count));
        HSET(h, id_size_bytes, SIZET2NUM(l->nbytes));
        HSET(h, id_num_hashes, UINT2NUM(l->num_hashes));
        HSET(h, id_bits_set, SIZET2NUM(set));
        HSET(h, id_total_bits, SIZET2NUM(l->nbits));
        HSET(h, id_fill_ratio, DBL2NUM(fill));
        HSET(h, id_error_rate, DBL2NUM(target));
        HSET(h, id_target_error_rate, DBL2NUM(target));
        HSET(h, id_estimated_error_rate, DBL2NUM(est));
        HSET(h, id_probe, ID2SYM(l->probe == PROBE_MIXED ? id_mixed : id_legacy));
        rb_ary_push(layers, h);
    }

    VALUE h = rb_hash_new();
    HSET(h, id_total_count, SIZET2NUM(sb->total_count));
    HSET(h, id_num_layers, SIZET2NUM(sb->num_layers));
    HSET(h, id_total_bytes, ULL2NUM(total_bytes));
    HSET(h, id_total_bits, ULL2NUM(total_bits));
    HSET(h, id_total_bits_set, ULL2NUM(total_bits_set));
    HSET(h, id_fill_ratio, DBL2NUM((double)total_bits_set / (double)total_bits));
    HSET(h, id_error_rate, DBL2NUM(sb->error_rate));
    HSET(h, id_target_error_rate, DBL2NUM(sb->error_rate));
    HSET(h, id_estimated_error_rate, DBL2NUM(log_pass == 0.0 ? 0.0 : -expm1(log_pass)));
    HSET(h, id_tightening, DBL2NUM(sb->tightening));
    HSET(h, id_initial_capacity, SIZET2NUM(sb->initial_capacity));
    HSET(h, id_layers, layers);
    return h;
}

static VALUE bloom_inspect(VALUE self) {
    const ScalableBloom *sb = bloom_struct(self);
    VALUE klass = rb_class_name(rb_obj_class(self));
    if (sb->num_layers == 0)
        return rb_sprintf("#<%" PRIsVALUE " (uninitialized)>", klass);
    size_t bytes = 0;
    for (size_t i = 0; i < sb->num_layers; i++)
        bytes += sb->layers[i]->nbytes;
    return rb_sprintf("#<%" PRIsVALUE " count=%zu layers=%zu bytes=%zu error_rate=%g>", klass,
                      sb->total_count, sb->num_layers, bytes, sb->error_rate);
}

static size_t add_size(size_t a, size_t b) {
    if (b > SIZE_MAX - a)
        rb_raise(rb_eRangeError, "serialized size overflows size_t");
    return a + b;
}

static VALUE bloom_dump(VALUE self) {
    const ScalableBloom *sb = get_bloom(self);
    size_t total = HEADER_SIZE + CHECKSUM_SIZE;
    for (size_t i = 0; i < sb->num_layers; i++)
        total = add_size(total, add_size(LAYER_META_SIZE, sb->layers[i]->nbytes));
    if (total > (size_t)LONG_MAX)
        rb_raise(rb_eRangeError, "filter is too large to serialize");

    VALUE str = rb_str_new(NULL, (long)total);
    uint8_t *buf = (uint8_t *)RSTRING_PTR(str);
    size_t off = 0;

    memcpy(buf, FORMAT_V2_MAGIC, 4);
    write_le32(buf + 4, FORMAT_V2);
    write_le_double(buf + 8, sb->error_rate);
    write_le_double(buf + 16, sb->tightening);
    write_le64(buf + 24, (uint64_t)sb->initial_capacity);
    write_le64(buf + 32, (uint64_t)sb->total_count);
    write_le64(buf + 40, (uint64_t)sb->num_layers);
    off = HEADER_SIZE;

    for (size_t i = 0; i < sb->num_layers; i++) {
        const BloomLayer *l = sb->layers[i];
        write_le64(buf + off, (uint64_t)l->capacity);
        write_le64(buf + off + 8, (uint64_t)l->count);
        write_le64(buf + off + 16, (uint64_t)l->nbytes);
        write_le32(buf + off + 24, l->num_hashes);
        write_le32(buf + off + 28, l->probe);
        off += LAYER_META_SIZE;
        memcpy(buf + off, l->bits, l->nbytes);
        off += l->nbytes;
    }

    uint64_t sum, unused;
    murmur3_128(buf, off, CHECKSUM_SEED, &sum, &unused);
    write_le64(buf + off, sum);
    return str;
}

static size_t read_size_field(const uint8_t *p, uint64_t lo, uint64_t hi, const char *what) {
    const uint64_t v = read_le64(p);
    if (v < lo || v > hi || v > (uint64_t)SIZE_MAX)
        rb_raise(rb_eArgError, "invalid serialized filter: %s out of range", what);
    return (size_t)v;
}

typedef struct {
    VALUE data;
    size_t len;
    size_t off;
    size_t sum_counts;
    uint32_t format;
    int has_legacy;
    int has_mixed;
} BloomLoadState;

typedef struct {
    double error_rate;
    double tightening;
    size_t initial_capacity;
    size_t total_count;
    size_t num_layers;
} LoadedHeader;

static LoadedHeader load_header(BloomLoadState *cursor) {
    const uint8_t *buf = (const uint8_t *)RSTRING_PTR(cursor->data);
    if (cursor->len >= HEADER_SIZE + CHECKSUM_SIZE && memcmp(buf, FORMAT_V2_MAGIC, 4) == 0 &&
        read_le32(buf + 4) == FORMAT_V2) {
        cursor->format = FORMAT_V2;
        uint64_t sum, unused;
        cursor->len -= CHECKSUM_SIZE;
        murmur3_128(buf, cursor->len, CHECKSUM_SEED, &sum, &unused);
        if (sum != read_le64(buf + cursor->len))
            rb_raise(rb_eArgError, "invalid serialized filter: checksum mismatch");
    } else if (cursor->len >= HEADER_SIZE && read_le32(buf) == FORMAT_V1 &&
               read_le32(buf + 4) == 0) {
        cursor->format = FORMAT_V1;
    } else {
        rb_raise(rb_eArgError, "invalid serialized filter: unknown format or truncated header");
    }

    LoadedHeader header;
    header.error_rate = read_le_double(buf + 8);
    header.tightening = read_le_double(buf + 16);
    if (!(header.error_rate > 0.0 && header.error_rate < 1.0) ||
        !(header.tightening > 0.0 && header.tightening < 1.0))
        rb_raise(rb_eArgError, "invalid serialized filter: error_rate or tightening out of range");
    header.initial_capacity = read_size_field(buf + 24, 1, UINT64_MAX, "initial_capacity");
    header.total_count = read_size_field(buf + 32, 0, UINT64_MAX, "total_count");
    header.num_layers = read_size_field(buf + 40, 1, MAX_LAYERS, "layer count");
    return header;
}

typedef struct {
    size_t capacity;
    size_t count;
    size_t nbytes;
    uint32_t hashes;
    uint32_t probe;
} LoadedLayerMeta;

static void validate_layer_probe(uint32_t format, uint32_t probe, size_t index) {
    if (format == FORMAT_V1 ? probe != PROBE_LEGACY
                            : (probe != PROBE_LEGACY && probe != PROBE_MIXED))
        rb_raise(rb_eArgError, "invalid serialized filter: layer %zu probe scheme", index);
}

static void validate_layer_meta(BloomLoadState *cursor, const LoadedLayerMeta *meta, size_t index) {
    if (meta->hashes < 1 || meta->hashes > MAX_HASHES)
        rb_raise(rb_eArgError, "invalid serialized filter: layer %zu hash count", index);
    validate_layer_probe(cursor->format, meta->probe, index);
    if (cursor->len - cursor->off < meta->nbytes)
        rb_raise(rb_eArgError, "invalid serialized filter: truncated at layer %zu", index);
    if (meta->count > SIZE_MAX - cursor->sum_counts)
        rb_raise(rb_eArgError, "invalid serialized filter: counts overflow");
    cursor->sum_counts += meta->count;
}

static LoadedLayerMeta read_layer_meta(BloomLoadState *cursor, size_t index) {
    if (cursor->len - cursor->off < LAYER_META_SIZE)
        rb_raise(rb_eArgError, "invalid serialized filter: truncated at layer %zu", index);
    const uint8_t *buf = (const uint8_t *)RSTRING_PTR(cursor->data) + cursor->off;
    LoadedLayerMeta meta;
    meta.capacity = read_size_field(buf, 1, UINT64_MAX, "layer capacity");
    meta.count = read_size_field(buf + 8, 0, meta.capacity, "layer count");
    meta.nbytes =
        read_size_field(buf + 16, MIN_LOADED_LAYER_BYTES, layer_bits_limit() / 8, "layer size");
    meta.hashes = read_le32(buf + 24);
    meta.probe = read_le32(buf + 28);
    cursor->off += LAYER_META_SIZE;
    validate_layer_meta(cursor, &meta, index);
    return meta;
}

static void validate_layer_state(BloomLoadState *cursor, const LoadedLayerMeta *meta,
                                 const ScalableBloom *sb, size_t index) {
    if (meta->probe == PROBE_LEGACY) {
        if (cursor->has_mixed)
            rb_raise(rb_eArgError, "invalid serialized filter: legacy layer after modern layer");
        cursor->has_legacy = 1;
    } else {
        cursor->has_mixed = 1;
        size_t expected = sb->initial_capacity;
        if (index != 0) {
            const size_t previous = sb->layers[index - 1]->capacity;
            if (previous > SIZE_MAX / 2)
                rb_raise(rb_eArgError, "invalid serialized filter: layer capacity overflow");
            expected = previous * 2;
        }
        if (meta->capacity != expected)
            rb_raise(rb_eArgError, "invalid serialized filter: layer %zu capacity sequence", index);

        const size_t nbits = meta->nbytes * 8;
        const double required =
            layer_required_bits(meta->capacity, layer_target_fpr(sb, index), (double)meta->hashes);
        if (nbits < MIN_LAYER_BITS || !(required <= (double)nbits + 1.0))
            rb_raise(rb_eArgError, "invalid serialized filter: layer %zu geometry", index);
    }

    const uint8_t *bits = (const uint8_t *)RSTRING_PTR(cursor->data) + cursor->off;
    const size_t set = bits_set(bits, meta->nbytes);
    if ((meta->count == 0) != (set == 0))
        rb_raise(rb_eArgError, "invalid serialized filter: layer %zu count and bits disagree",
                 index);
    if (meta->probe == PROBE_MIXED && meta->count < set / meta->hashes + (set % meta->hashes != 0))
        rb_raise(rb_eArgError, "invalid serialized filter: layer %zu has too many set bits", index);
}

static BloomLayer *load_layer(BloomLoadState *cursor, const ScalableBloom *sb, size_t index) {
    const LoadedLayerMeta meta = read_layer_meta(cursor, index);
    validate_layer_state(cursor, &meta, sb, index);
    BloomLayer *l = layer_alloc(meta.capacity, meta.nbytes * 8, meta.hashes, meta.probe, 0);
    memcpy(l->bits, (const uint8_t *)RSTRING_PTR(cursor->data) + cursor->off, meta.nbytes);
    l->count = meta.count;
    cursor->off += meta.nbytes;
    return l;
}

static VALUE bloom_load(VALUE klass, VALUE data) {
    StringValue(data);
    data = rb_str_new_frozen(data);
    VALUE obj = bloom_alloc(klass);
    ScalableBloom *sb = bloom_struct(obj);
    BloomLoadState cursor = {data, (size_t)RSTRING_LEN(data), HEADER_SIZE, 0, 0, 0, 0};
    const LoadedHeader header = load_header(&cursor);

    sb->error_rate = header.error_rate;
    sb->tightening = header.tightening;
    sb->initial_capacity = header.initial_capacity;
    reserve_layers(sb, header.num_layers);

    for (size_t i = 0; i < header.num_layers; i++) {
        BloomLayer *layer = load_layer(&cursor, sb, i);
        sb->layers[sb->num_layers++] = layer;
    }
    if (cursor.off != cursor.len)
        rb_raise(rb_eArgError, "invalid serialized filter: unexpected trailing data (%zu bytes)",
                 cursor.len - cursor.off);

    if (header.total_count < cursor.sum_counts ||
        (!cursor.has_legacy && header.total_count != cursor.sum_counts))
        rb_raise(rb_eArgError,
                 "invalid serialized filter: total count disagrees with layer counts");
    sb->total_count = header.total_count;

    RB_GC_GUARD(data);
    return obj;
}

void Init_fast_bloom_filter(void) {
    VALUE mFastBloomFilter = rb_define_module("FastBloomFilter");
    cFilter = rb_define_class_under(mFastBloomFilter, "Filter", rb_cObject);
    rb_gc_register_address(&cFilter);

#define INTERN(var, name) var = rb_intern(name)
    INTERN(id_error_rate, "error_rate");
    INTERN(id_initial_capacity, "initial_capacity");
    INTERN(id_tightening, "tightening");
    INTERN(id_lt, "<");
    INTERN(id_add_all_each, "__add_all_each");
    INTERN(id_count_matches_each, "__count_matches_each");
    INTERN(id_layer, "layer");
    INTERN(id_capacity, "capacity");
    INTERN(id_count, "count");
    INTERN(id_size_bytes, "size_bytes");
    INTERN(id_num_hashes, "num_hashes");
    INTERN(id_bits_set, "bits_set");
    INTERN(id_total_bits, "total_bits");
    INTERN(id_fill_ratio, "fill_ratio");
    INTERN(id_target_error_rate, "target_error_rate");
    INTERN(id_estimated_error_rate, "estimated_error_rate");
    INTERN(id_probe, "probe");
    INTERN(id_legacy, "legacy");
    INTERN(id_mixed, "mixed");
    INTERN(id_total_count, "total_count");
    INTERN(id_num_layers, "num_layers");
    INTERN(id_total_bytes, "total_bytes");
    INTERN(id_total_bits_set, "total_bits_set");
    INTERN(id_layers, "layers");
#undef INTERN

    rb_define_alloc_func(cFilter, bloom_alloc);
    rb_define_method(cFilter, "initialize", bloom_initialize, -1);
    rb_define_method(cFilter, "initialize_copy", bloom_init_copy, 1);
    rb_define_method(cFilter, "add", bloom_add, 1);
    rb_define_method(cFilter, "<<", bloom_add, 1);
    rb_define_method(cFilter, "add_if_absent", bloom_add_if_absent, 1);
    rb_define_method(cFilter, "add_all", bloom_add_all, 1);
    rb_define_method(cFilter, "include?", bloom_include, 1);
    rb_define_method(cFilter, "member?", bloom_include, 1);
    rb_define_method(cFilter, "count_possible_matches", bloom_count_possible_matches, 1);
    rb_define_method(cFilter, "clear", bloom_clear, 0);
    rb_define_method(cFilter, "count", bloom_count, 0);
    rb_define_method(cFilter, "size", bloom_count, 0);
    rb_define_method(cFilter, "num_layers", bloom_num_layers, 0);
    rb_define_method(cFilter, "merge!", bloom_merge, 1);
    rb_define_method(cFilter, "stats", bloom_stats, 0);
    rb_define_method(cFilter, "inspect", bloom_inspect, 0);
    rb_define_method(cFilter, "to_s", bloom_inspect, 0);
    rb_define_method(cFilter, "dump", bloom_dump, 0);
    rb_define_singleton_method(cFilter, "load", bloom_load, 1);
}

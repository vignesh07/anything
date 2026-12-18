// Vectorised scanning for the two things a viewer does to every byte of a big
// file: finding line breaks and finding a string. Runs only in the sandbox.

#include "fastscan.h"
#include <stdlib.h>
#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#elif defined(__SSE2__)
#include <emmintrin.h>
#endif

// ---------------------------------------------------------------------------
// 64 bytes -> 64-bit mask of positions equal to c.

#if defined(__aarch64__)
static inline uint64_t eq_mask64(const uint8_t *p, uint8_t c) {
    const uint8x16_t v = vdupq_n_u8(c);
    static const uint8_t bits[16] = {1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128};
    const uint8x16_t bit = vld1q_u8(bits);
    uint8x16_t a = vandq_u8(vceqq_u8(vld1q_u8(p), v), bit);
    uint8x16_t b = vandq_u8(vceqq_u8(vld1q_u8(p + 16), v), bit);
    uint8x16_t d = vandq_u8(vceqq_u8(vld1q_u8(p + 32), v), bit);
    uint8x16_t e = vandq_u8(vceqq_u8(vld1q_u8(p + 48), v), bit);
    uint8x16_t s0 = vpaddq_u8(a, b), s1 = vpaddq_u8(d, e);
    s0 = vpaddq_u8(s0, s1);
    s0 = vpaddq_u8(s0, s0);
    return vgetq_lane_u64(vreinterpretq_u64_u8(s0), 0);
}
#elif defined(__SSE2__)
static inline uint64_t eq_mask64(const uint8_t *p, uint8_t c) {
    const __m128i v = _mm_set1_epi8((char)c);
    uint64_t m = 0;
    for (int k = 0; k < 4; k++) {
        __m128i x = _mm_loadu_si128((const __m128i *)(p + 16 * k));
        m |= (uint64_t)(uint16_t)_mm_movemask_epi8(_mm_cmpeq_epi8(x, v)) << (16 * k);
    }
    return m;
}
#else
static inline uint64_t eq_mask64(const uint8_t *p, uint8_t c) {
    uint64_t m = 0;
    for (int k = 0; k < 64; k++) m |= (uint64_t)(p[k] == c) << k;
    return m;
}
#endif

// ---------------------------------------------------------------------------
// Line index

typedef struct {
    const uint8_t *base;
    size_t max_row, stride;
    fs_checkpoint *v;
    size_t n, cap;
    uint64_t rows, line;
    int failed;
} scan;

static void push(scan *s, size_t offset, uint8_t cont) {
    if (s->n == s->cap) {
        size_t cap = s->cap ? s->cap * 2 : 256;
        fs_checkpoint *v = realloc(s->v, cap * sizeof(fs_checkpoint));
        if (!v) {
            s->failed = 1;
            return;
        }
        s->v = v;
        s->cap = cap;
    }
    s->v[s->n++] = (fs_checkpoint){offset, s->line, cont};
}

// One line occupying [start, end): a single row, or several if it is long.
// This is the reference definition of where rows break.
static inline void emit_line(scan *s, size_t start, size_t end) {
    size_t p = start;
    uint8_t cont = 0;
    for (;;) {
        if (s->rows % s->stride == 0) push(s, p, cont);
        s->rows++;
        if (end - p <= s->max_row) break;
        size_t cut = p + s->max_row;
        int back = 0;
        while (back < 3 && (s->base[cut] & 0xC0) == 0x80) {
            cut--;
            back++;
        }
        if (back == 3 && (s->base[cut] & 0xC0) == 0x80) cut = p + s->max_row;
        p = cut;
        cont = 1;
    }
    s->line++;
}

int fs_index_segment(const uint8_t *base, size_t size, size_t start, size_t limit,
                     size_t max_row, size_t stride, fs_segment *out) {
    scan s = {base, max_row < 8 ? 8 : max_row, stride ? stride : 1, NULL, 0, 0, 0, 1, 0};
    size_t ls = start;  // start of the line currently open
    size_t pos = start; // scan cursor
    if (limit > size) limit = size;

    while (ls < limit && pos < size) {
        if (pos + 64 <= size) {
            uint64_t m = eq_mask64(base + pos, '\n');
            if (m) {
                size_t first = pos + (size_t)__builtin_ctzll(m);
                unsigned count = (unsigned)__builtin_popcountll(m);
                uint64_t phase = s.rows % s.stride;
                // Fast path: every line ending in this block is one row, none of
                // them starts a checkpoint, and none starts past the limit. Then
                // the block is fully described by how many newlines it holds.
                if (pos + 64 <= limit && first - ls <= s.max_row && phase != 0 && phase + count <= s.stride) {
                    s.rows += count;
                    s.line += count;
                    ls = pos + 64 - (size_t)__builtin_clzll(m);
                } else {
                    while (m) {
                        size_t q = pos + (size_t)__builtin_ctzll(m);
                        m &= m - 1;
                        emit_line(&s, ls, q);
                        ls = q + 1;
                        if (ls >= limit) goto done;
                    }
                }
            }
            pos += 64;
        } else {
            for (; pos < size; pos++) {
                if (base[pos] == '\n') {
                    emit_line(&s, ls, pos);
                    ls = pos + 1;
                    if (ls >= limit) goto done;
                }
            }
        }
    }
    // A final line with no trailing newline.
    if (pos >= size && ls < size && ls < limit) {
        emit_line(&s, ls, size);
        ls = size;
    }
done:
    if (s.failed) {
        free(s.v);
        return -1;
    }
    out->checkpoints = s.v;
    out->count = s.n;
    out->rows = s.rows;
    out->lines = s.line - 1;
    out->end = ls;
    return 0;
}

void fs_free(void *p) { free(p); }

// ---------------------------------------------------------------------------
// Substring search: compare two well-chosen needle bytes across 16 haystack
// positions at once, and only verify where both agree (Muła's "generic SIMD"
// method, with the two bytes picked for rarity as ripgrep's memchr does).

static inline uint8_t fold_byte(uint8_t c) { return (c >= 'A' && c <= 'Z') ? (uint8_t)(c | 0x20) : c; }

static inline int is_lower(uint8_t c) { return c >= 'a' && c <= 'z'; }

// Rough commonness of a byte in text and code; lower is rarer.
static int rank(uint8_t c) {
    if (c == ' ' || c == 'e' || c == 't' || c == 'a' || c == 'o' || c == 'i' || c == 'n') return 9;
    if (c == 's' || c == 'r' || c == 'h' || c == 'l' || c == 'd' || c == '0' || c == '\n') return 8;
    if (c >= 'a' && c <= 'z') return c == 'q' || c == 'z' || c == 'x' || c == 'j' || c == 'k' ? 3 : 6;
    if (c >= '0' && c <= '9') return 5;
    if (c >= 'A' && c <= 'Z') return 4;
    if (c == 0) return 7;
    if (c < 0x80) return 3;
    return 2;
}

static inline int verify(const uint8_t *h, const uint8_t *needle, size_t n, int fold) {
    if (!fold) return memcmp(h, needle, n) == 0;
    for (size_t k = 0; k < n; k++)
        if (fold_byte(h[k]) != needle[k]) return 0;
    return 1;
}

size_t fs_find(const uint8_t *hay, size_t size, const uint8_t *needle, size_t n,
               size_t from, size_t stop, int fold) {
    if (n == 0 || n > size) return SIZE_MAX;
    size_t last = size - n;
    if (stop > last + 1) stop = last + 1;
    if (from >= stop) return SIZE_MAX;

    // Pick the two rarest needle bytes, preferring ones far apart.
    size_t i0 = 0, i1 = n - 1;
    for (size_t k = 0; k < n; k++)
        if (rank(needle[k]) < rank(needle[i0])) i0 = k;
    for (size_t k = n; k-- > 0;)
        if (k != i0 && (i1 == i0 || rank(needle[k]) < rank(needle[i1]))) i1 = k;
    if (n == 1) i1 = 0;
    size_t reach = (i0 > i1 ? i0 : i1) + 16;
    size_t i = from;

#if defined(__aarch64__)
    const uint8_t c0 = needle[i0], c1 = needle[i1];
    const int f0 = fold && is_lower(c0), f1 = fold && is_lower(c1);
    const uint8x16_t v0 = vdupq_n_u8(c0), v1 = vdupq_n_u8(c1);
    const uint8x16_t case0 = vdupq_n_u8(f0 ? 0x20 : 0), case1 = vdupq_n_u8(f1 ? 0x20 : 0);
    while (i + 16 <= stop && i + reach <= size) {
        uint8x16_t a = vceqq_u8(vorrq_u8(vld1q_u8(hay + i + i0), case0), v0);
        uint8x16_t b = vceqq_u8(vorrq_u8(vld1q_u8(hay + i + i1), case1), v1);
        // Narrowing shift gives 4 bits per byte: a cheap movemask for NEON.
        uint64_t m = vget_lane_u64(vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(vandq_u8(a, b)), 4)), 0);
        while (m) {
            size_t k = (size_t)__builtin_ctzll(m) >> 2;
            if (verify(hay + i + k, needle, n, fold)) return i + k;
            m &= ~(0xFULL << (k * 4));
        }
        i += 16;
    }
#elif defined(__SSE2__)
    const uint8_t c0 = needle[i0], c1 = needle[i1];
    const __m128i v0 = _mm_set1_epi8((char)c0), v1 = _mm_set1_epi8((char)c1);
    const __m128i case0 = _mm_set1_epi8(fold && is_lower(c0) ? 0x20 : 0);
    const __m128i case1 = _mm_set1_epi8(fold && is_lower(c1) ? 0x20 : 0);
    while (i + 16 <= stop && i + reach <= size) {
        __m128i a = _mm_cmpeq_epi8(_mm_or_si128(_mm_loadu_si128((const __m128i *)(hay + i + i0)), case0), v0);
        __m128i b = _mm_cmpeq_epi8(_mm_or_si128(_mm_loadu_si128((const __m128i *)(hay + i + i1)), case1), v1);
        unsigned m = (unsigned)_mm_movemask_epi8(_mm_and_si128(a, b));
        while (m) {
            size_t k = (size_t)__builtin_ctz(m);
            if (verify(hay + i + k, needle, n, fold)) return i + k;
            m &= m - 1;
        }
        i += 16;
    }
#else
    (void)reach;
    (void)i1;
#endif
    for (; i < stop; i++)
        if (verify(hay + i, needle, n, fold)) return i;
    return SIZE_MAX;
}

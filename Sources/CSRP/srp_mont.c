#include "srp_mont.h"

#include <stdlib.h>
#include <string.h>

#define SRP_STACK_LIMBS 64

static int cmp_limbs(const uint64_t *a, const uint64_t *b, size_t s) {
    for (size_t i = s; i > 0; i--) {
        uint64_t ai = a[i - 1];
        uint64_t bi = b[i - 1];
        if (ai != bi) return ai > bi ? 1 : -1;
    }
    return 0;
}

static void sub_limbs(uint64_t *out, const uint64_t *a, const uint64_t *b, size_t s) {
    __uint128_t borrow = 0;
    for (size_t i = 0; i < s; i++) {
        __uint128_t sub = (__uint128_t)b[i] + borrow;
        uint64_t ai = a[i];
        out[i] = ai - (uint64_t)sub;
        borrow = (ai < sub) ? 1 : 0;
    }
}

/// CIOS Montgomery multiplication: `out = a * b * R^-1 mod n`.
/// Alias-safe (`out` may alias `a` or `b`). `t` must have at least `s + 2` limbs.
static void mont_mul_buf(uint64_t *out,
                         const uint64_t *a,
                         const uint64_t *b,
                         const uint64_t *n,
                         uint64_t inv,
                         size_t s,
                         uint64_t *t) {
    memset(t, 0, (s + 2) * sizeof(uint64_t));
    for (size_t i = 0; i < s; i++) {
        uint64_t bi = b[i];
        __uint128_t carry = 0;
        for (size_t j = 0; j < s; j++) {
            __uint128_t x = (__uint128_t)t[j] + (__uint128_t)a[j] * bi + carry;
            t[j] = (uint64_t)x;
            carry = x >> 64;
        }
        __uint128_t x = (__uint128_t)t[s] + carry;
        t[s] = (uint64_t)x;
        t[s + 1] = (uint64_t)(x >> 64);

        uint64_t m = t[0] * inv;
        x = (__uint128_t)t[0] + (__uint128_t)m * n[0];
        carry = x >> 64;
        for (size_t j = 1; j < s; j++) {
            x = (__uint128_t)t[j] + (__uint128_t)m * n[j] + carry;
            t[j - 1] = (uint64_t)x;
            carry = x >> 64;
        }
        x = (__uint128_t)t[s] + carry;
        t[s - 1] = (uint64_t)x;
        t[s] = t[s + 1] + (uint64_t)(x >> 64);
        t[s + 1] = 0;
    }

    if (t[s] != 0 || cmp_limbs(t, n, s) >= 0) {
        sub_limbs(out, t, n, s);
    } else {
        memcpy(out, t, s * sizeof(uint64_t));
    }
}

void srp_mont_init(const uint64_t *n, size_t s, uint64_t *out_inv, uint64_t *out_r2) {
    if (s == 0) {
        *out_inv = 0;
        return;
    }
    // -n[0]^-1 mod 2^64 via Newton's iteration (6 steps for 64 bits).
    uint64_t inv = 1;
    for (int i = 0; i < 6; i++) {
        inv *= (2ULL - n[0] * inv);
    }
    *out_inv = 0ULL - inv;

    memset(out_r2, 0, s * sizeof(uint64_t));
    if (s == 1 && n[0] == 1) {
        return;
    }

    // R^2 mod n = 2^(128 * s) mod n by repeated modular doubling of 1.
    out_r2[0] = 1;
    size_t doublings = 128 * s;
    for (size_t step = 0; step < doublings; step++) {
        uint64_t carry = 0;
        for (size_t i = 0; i < s; i++) {
            uint64_t next_carry = out_r2[i] >> 63;
            out_r2[i] = (out_r2[i] << 1) | carry;
            carry = next_carry;
        }
        if (carry != 0 || cmp_limbs(out_r2, n, s) >= 0) {
            sub_limbs(out_r2, out_r2, n, s);
        }
    }
}

void srp_mod_mul(uint64_t *out,
                 const uint64_t *a,
                 const uint64_t *b,
                 const uint64_t *n,
                 uint64_t inv,
                 const uint64_t *r2,
                 size_t s) {
    if (s == 0) return;
    if (s == 1 && n[0] == 1) {
        out[0] = 0;
        return;
    }
    uint64_t stack_buf[4 * SRP_STACK_LIMBS + 2];
    uint64_t *buf = (s <= SRP_STACK_LIMBS)
        ? stack_buf
        : (uint64_t *)malloc((4 * s + 2) * sizeof(uint64_t));
    uint64_t *ma = buf;
    uint64_t *mb = ma + s;
    uint64_t *one = mb + s;
    uint64_t *scratch = one + s;

    memset(one, 0, s * sizeof(uint64_t));
    one[0] = 1;

    mont_mul_buf(ma, a, r2, n, inv, s, scratch);
    mont_mul_buf(mb, b, r2, n, inv, s, scratch);
    mont_mul_buf(ma, ma, mb, n, inv, s, scratch);
    mont_mul_buf(out, ma, one, n, inv, s, scratch);

    if (buf != stack_buf) free(buf);
}

static uint32_t exp_nibble(const uint64_t *exp, size_t exp_limbs, size_t nibble_idx) {
    size_t limb_idx = nibble_idx >> 4; // / 16
    if (limb_idx >= exp_limbs) return 0;
    unsigned shift = (unsigned)((nibble_idx & 15) << 2); // * 4
    return (uint32_t)((exp[limb_idx] >> shift) & 0xFULL);
}

void srp_mod_pow(uint64_t *out,
                 const uint64_t *base,
                 const uint64_t *exp,
                 size_t exp_limbs,
                 const uint64_t *n,
                 uint64_t inv,
                 const uint64_t *r2,
                 size_t s) {
    if (s == 0) return;
    if (s == 1 && n[0] == 1) {
        out[0] = 0;
        return;
    }

    // Trim trailing zero limbs of exp.
    while (exp_limbs > 0 && exp[exp_limbs - 1] == 0) {
        exp_limbs--;
    }
    if (exp_limbs == 0) {
        memset(out, 0, s * sizeof(uint64_t));
        out[0] = 1;
        return;
    }

    // Highest set bit index in exp.
    uint64_t top_limb = exp[exp_limbs - 1];
    unsigned top_bit_in_limb = 63U - (unsigned)__builtin_clzll(top_limb);
    size_t top_bit = (exp_limbs - 1) * 64 + top_bit_in_limb;
    size_t top_nibble = top_bit >> 2;

    // Allocate 16 table entries + acc + one + scratch (s + 2).
    // For s <= 64: (18 * 64 + 66) * 8 = 9,744 bytes on stack.
    uint64_t stack_buf[18 * SRP_STACK_LIMBS + (SRP_STACK_LIMBS + 2)];
    uint64_t *buf = (s <= SRP_STACK_LIMBS)
        ? stack_buf
        : (uint64_t *)malloc((18 * s + s + 2) * sizeof(uint64_t));
    uint64_t *tbl = buf;                 // 16 * s
    uint64_t *acc = tbl + 16 * s;        // s
    uint64_t *one = acc + s;             // s
    uint64_t *scratch = one + s;         // s + 2

    memset(one, 0, s * sizeof(uint64_t));
    one[0] = 1;

    // tbl[0] = R mod n, tbl[1] = base * R mod n, tbl[w] = base^w * R mod n
    mont_mul_buf(tbl, one, r2, n, inv, s, scratch);
    mont_mul_buf(tbl + s, base, r2, n, inv, s, scratch);
    for (size_t w = 2; w < 16; w++) {
        mont_mul_buf(tbl + w * s, tbl + (w - 1) * s, tbl + s, n, inv, s, scratch);
    }

    uint32_t first_nib = exp_nibble(exp, exp_limbs, top_nibble);
    memcpy(acc, tbl + (size_t)first_nib * s, s * sizeof(uint64_t));

    for (size_t k = top_nibble; k > 0; k--) {
        mont_mul_buf(acc, acc, acc, n, inv, s, scratch);
        mont_mul_buf(acc, acc, acc, n, inv, s, scratch);
        mont_mul_buf(acc, acc, acc, n, inv, s, scratch);
        mont_mul_buf(acc, acc, acc, n, inv, s, scratch);
        uint32_t nib = exp_nibble(exp, exp_limbs, k - 1);
        if (nib != 0) {
            mont_mul_buf(acc, acc, tbl + (size_t)nib * s, n, inv, s, scratch);
        }
    }

    mont_mul_buf(out, acc, one, n, inv, s, scratch);

    if (buf != stack_buf) free(buf);
}

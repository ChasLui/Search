#ifndef SRP_MONT_H
#define SRP_MONT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Initializes Montgomery constants for an odd modulus `n` of `s` little-endian
/// 64-bit limbs (`n[0] & 1 == 1`). Writes `-n[0]^-1 mod 2^64` to `*out_inv`
/// and `R^2 mod n` (where `R = 2^(64*s)`) into `out_r2[0..<s]`.
void srp_mont_init(const uint64_t *n, size_t s, uint64_t *out_inv, uint64_t *out_r2);

/// Computes `out = (a * b) mod n` for `0 <= a, b < n` (standard domain, `s` limbs).
void srp_mod_mul(uint64_t *out,
                 const uint64_t *a,
                 const uint64_t *b,
                 const uint64_t *n,
                 uint64_t inv,
                 const uint64_t *r2,
                 size_t s);

/// Computes `out = base^exp mod n` for `0 <= base < n` (`s` limbs) and
/// non-negative `exp` (`exp_limbs` little-endian 64-bit limbs).
void srp_mod_pow(uint64_t *out,
                 const uint64_t *base,
                 const uint64_t *exp,
                 size_t exp_limbs,
                 const uint64_t *n,
                 uint64_t inv,
                 const uint64_t *r2,
                 size_t s);

#ifdef __cplusplus
}
#endif

#endif /* SRP_MONT_H */

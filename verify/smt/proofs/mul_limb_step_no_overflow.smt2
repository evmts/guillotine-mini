; u256_math.mulFull256 inner step (src/u256_math.zig):
;   prod = ai * b[j] + p[i + j] + carry   computed in u128.
; All four inputs are u64 values (carry is prod >> 64 of the previous
; step). The sum must fit u128, so the unchecked arithmetic cannot trap
; and the next carry again fits u64.
(set-logic QF_NIA)
(declare-const a Int)
(declare-const b Int)
(declare-const p Int)
(declare-const c Int)
(define-fun u64max () Int 18446744073709551615)
(define-fun u128max () Int 340282366920938463463374607431768211455)
(assert (and (<= 0 a u64max) (<= 0 b u64max) (<= 0 p u64max) (<= 0 c u64max)))
(check-sat)
(assert (or (> (+ (* a b) p c) u128max)
            (> (div (+ (* a b) p c) 18446744073709551616) u64max)))
(check-sat)

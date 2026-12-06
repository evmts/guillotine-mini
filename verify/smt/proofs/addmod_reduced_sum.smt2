; u256_math.addmod (src/u256_math.zig) after both operands are reduced.
; With am < m and bm < m the function computes space = m - am and returns
; bm - space when bm >= space, else am + bm. Over the integers: no u256
; operation leaves [0, 2^256), the result r is below m, and the exact sum
; am + bm equals r or r + m, so r = (am + bm) mod m.
(set-logic QF_LIA)
(declare-const am Int)
(declare-const bm Int)
(declare-const m Int)
(define-fun u256max () Int
  115792089237316195423570985008687907853269984665640564039457584007913129639935)
(assert (and (<= 0 am) (<= 0 bm) (<= m u256max) (< am m) (< bm m)))
(define-fun space () Int (- m am))
(define-fun wraps () Bool (>= bm space))
(define-fun r () Int (ite wraps (- bm space) (+ am bm)))
(check-sat)
(assert (or (< space 0) (< r 0) (> r u256max) (>= r m)
            (not (or (= (+ am bm) r) (= (+ am bm) (+ r m))))))
(check-sat)

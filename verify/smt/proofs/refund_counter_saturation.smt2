; Refund counter (src/evm.zig add_refund, sub_refund, get_effective_refund).
; gas_refund is i64. Amounts are u64, clamped to maxInt(i64) before the
; @intCast, then applied with saturating +| and -|. Check: the cast is in
; range, the counter stays inside i64, the effective refund fits u64 and is
; never negative, and add followed by sub of the same amount restores the
; counter whenever the add did not saturate.
(set-logic QF_LIA)
(declare-const g Int)
(declare-const amount Int)
(define-fun i64max () Int 9223372036854775807)
(define-fun i64min () Int (- 9223372036854775808))
(define-fun u64max () Int 18446744073709551615)
(define-fun sat ((t Int)) Int (ite (> t i64max) i64max (ite (< t i64min) i64min t)))
(define-fun clamped () Int (ite (< amount i64max) amount i64max))
(define-fun added () Int (sat (+ g clamped)))
(define-fun subbed () Int (sat (- g clamped)))
(define-fun effective ((t Int)) Int (ite (> t 0) t 0))
(assert (and (<= i64min g i64max) (<= 0 amount u64max)))
(check-sat)
(assert (or (> clamped i64max) (< clamped 0)
            (> added i64max) (< added i64min)
            (> subbed i64max) (< subbed i64min)
            (< (effective added) (effective g))
            (> (effective subbed) (effective g))
            (> (effective added) u64max)
            (and (<= (+ g clamped) i64max) (distinct (sat (- added clamped)) g))))
(check-sat)

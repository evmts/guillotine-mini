; Model a successful getOrPut keyed by the full 20-byte address and slot.
; It warms the selected tuple and preserves membership for all other tuples.
(set-logic QF_AUFBV)
(declare-const a (_ BitVec 160))
(declare-const b (_ BitVec 160))
(declare-const x (_ BitVec 256))
(declare-const y (_ BitVec 256))
(declare-const before (Array (_ BitVec 416) Bool))
(define-fun after () (Array (_ BitVec 416) Bool) (store before (concat a x) true))
(check-sat)
(assert (distinct (select after (concat b y))
 (or (and (= a b) (= x y)) (select before (concat b y)))))
(check-sat)

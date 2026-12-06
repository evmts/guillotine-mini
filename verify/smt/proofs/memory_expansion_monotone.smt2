; Frame.calculateMemoryExpansionCost (src/frame.zig).
; cost(w) = 3 * w + w * w / 512. Memory sizes are u32 byte counts, so word
; counts are at most 2^27. On that domain no checked u64 operation fails,
; cost is monotone (the final checked subtraction cannot underflow), and
; growing by d >= 1 words costs at least MemoryGas * d.
(set-logic QF_NIA)
(declare-const cur Int)
(declare-const d Int)
(define-fun new () Int (+ cur d))
(define-fun u64max () Int 18446744073709551615)
(assert (and (<= 0 cur) (<= 0 d) (<= new 134217728)))
(define-fun cur_cost () Int (+ (* 3 cur) (div (* cur cur) 512)))
(define-fun new_cost () Int
  (+ (* 3 new) (div (+ (* cur cur) (* 2 cur d) (* d d)) 512)))
(check-sat)
(assert (or (> (* new new) u64max) (> new_cost u64max)
            (< (- new_cost cur_cost) (* 3 d))))
(check-sat)

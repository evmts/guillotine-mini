; EIP-150 forwarding cap (src/instructions/handlers_system.zig):
;   max_gas = remaining - remaining / 64;  forwarded = min(gas_limit, max_gas)
; Over the integers with u64 inputs: the subtraction cannot go negative,
; max_gas is the ceiling of 63 * remaining / 64, at least one unit is kept
; back once remaining >= 64, and charging `forwarded` never exceeds the
; gas that remains.
(set-logic QF_LIA)
(declare-const remaining Int)
(declare-const gas_limit Int)
(define-fun u64max () Int 18446744073709551615)
(assert (and (<= 0 remaining u64max) (<= 0 gas_limit u64max)))
(define-fun kept () Int (div remaining 64))
(define-fun max_gas () Int (- remaining kept))
(define-fun forwarded () Int (ite (< gas_limit max_gas) gas_limit max_gas))
(check-sat)
(assert (or (< max_gas 0) (> max_gas remaining) (> forwarded remaining) (< forwarded 0)
            (< (* 64 max_gas) (* 63 remaining))
            (>= (* 64 max_gas) (+ (* 63 remaining) 64))
            (and (>= remaining 64) (>= max_gas remaining))))
(check-sat)

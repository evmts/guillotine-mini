; For any nonnegative legacy refund, the fork switch removes the entire
; contribution of SELFDESTRUCT, preserving all independently earned refunds.
(set-logic QF_NIA)
(declare-const legacy Int)
(declare-const other Int)
(declare-const count Int)
(assert (and (> legacy 0) (> count 0)))
(define-fun total ((london Bool)) Int (+ other (* count (ite london 0 legacy))))
(check-sat)
(assert (or (distinct (total true) other) (<= (total false) (total true))))
(check-sat)

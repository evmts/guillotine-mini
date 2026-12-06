; peekStack accepts index_from_top < len, and indexes len - 1 - index_from_top.
; Verify unsigned subtraction cannot wrap and indexes are reversed bijectively.
(set-logic QF_BV)
(declare-const len (_ BitVec 64))
(declare-const i (_ BitVec 64))
(define-fun reverse ((x (_ BitVec 64))) (_ BitVec 64)
  (bvsub (bvsub len (_ bv1 64)) x))
(assert (bvult i len))
(check-sat)
(assert (or (bvuge (reverse i) len) (distinct (reverse (reverse i)) i)))
(check-sat)

; Successful add(31) branch of memory expansion. Compare against quotient
; plus a partial-word increment (independent, overflow-free reference).
(set-logic QF_BV)
(declare-const end (_ BitVec 64))
(assert (bvule end #xffffffffffffffe0))
(check-sat)
(assert (distinct (bvlshr (bvadd end (_ bv31 64)) (_ bv5 64))
  (bvadd (bvlshr end (_ bv5 64))
    (ite (= ((_ extract 4 0) end) #b00000) (_ bv0 64) (_ bv1 64)))))
(check-sat)

; On the 23-byte path parseDelegation compares the first three bytes and
; returns the trailing twenty. Re-encoding that target must reconstruct code.
(set-logic QF_BV)
(declare-const code (_ BitVec 184))
(define-fun valid () Bool (= ((_ extract 183 160) code) #xef0100))
(define-fun encoded () (_ BitVec 184) (concat #xef0100 ((_ extract 159 0) code)))
(check-sat)
(assert (distinct valid (= code encoded)))
(check-sat)

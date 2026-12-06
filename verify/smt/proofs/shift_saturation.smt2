; SHL, SHR and SAR handlers (src/instructions/handlers_bitwise.zig).
; Each handler branches on shift >= 256 and otherwise narrows the shift to
; u8. SMT-LIB shifts are total, so the handlers must equal bvshl, bvlshr
; and bvashr over all 256-bit shift amounts, and the narrowing must be exact.
(set-logic QF_BV)
(declare-const s (_ BitVec 256))
(declare-const v (_ BitVec 256))
(define-fun big () Bool (bvuge s (_ bv256 256)))
(define-fun s8 () (_ BitVec 256) ((_ zero_extend 248) ((_ extract 7 0) s)))
(define-fun shl_impl () (_ BitVec 256) (ite big (_ bv0 256) (bvshl v s8)))
(define-fun shr_impl () (_ BitVec 256) (ite big (_ bv0 256) (bvlshr v s8)))
(define-fun sar_impl () (_ BitVec 256)
  (ite big (ite (bvslt v (_ bv0 256)) (bvnot (_ bv0 256)) (_ bv0 256)) (bvashr v s8)))
(check-sat)
(assert (or (distinct shl_impl (bvshl v s))
            (distinct shr_impl (bvlshr v s))
            (distinct sar_impl (bvashr v s))
            (and (not big) (distinct s8 s))))
(check-sat)

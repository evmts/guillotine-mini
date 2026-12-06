; SIGNEXTEND handler (src/instructions/handlers_arithmetic.zig).
; The handler builds a sign-bit mask from a truncated u8 bit index. The
; reference sign-extends by shifting the selected byte to bit 255 and back
; arithmetically. They must agree for every index and value.
(set-logic QF_BV)
(declare-const b (_ BitVec 256))
(declare-const x (_ BitVec 256))
(define-fun bit_index () (_ BitVec 256)
  ((_ zero_extend 248) ((_ extract 7 0) (bvadd (bvmul b (_ bv8 256)) (_ bv7 256)))))
(define-fun sign_bit () (_ BitVec 256) (bvshl (_ bv1 256) bit_index))
(define-fun mask () (_ BitVec 256) (bvsub sign_bit (_ bv1 256)))
(define-fun impl () (_ BitVec 256)
  (ite (bvuge b (_ bv31 256)) x
    (ite (distinct (bvand x sign_bit) (_ bv0 256)) (bvor x (bvnot mask)) (bvand x mask))))
(define-fun s () (_ BitVec 256) (bvsub (_ bv248 256) (bvmul b (_ bv8 256))))
(define-fun spec () (_ BitVec 256)
  (ite (bvuge b (_ bv31 256)) x (bvashr (bvshl x s) s)))
(check-sat)
(assert (or (distinct impl spec)
  ; the u8 truncation must be lossless on the taken branch
  (and (bvult b (_ bv31 256)) (distinct bit_index (bvadd (bvmul b (_ bv8 256)) (_ bv7 256))))))
(check-sat)

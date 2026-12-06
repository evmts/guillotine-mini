; src/u256_math.zig splits into little-endian u64 limbs. fromLimbs
; widens before shifting, so no upper bits may be discarded.
(set-logic QF_BV)
(declare-const x (_ BitVec 256))
(define-fun limb ((shift (_ BitVec 256))) (_ BitVec 256)
  ((_ zero_extend 192) ((_ extract 63 0) (bvlshr x shift))))
(define-fun restored () (_ BitVec 256)
  (bvor (limb (_ bv0 256))
        (bvshl (limb (_ bv64 256)) (_ bv64 256))
        (bvshl (limb (_ bv128 256)) (_ bv128 256))
        (bvshl (limb (_ bv192 256)) (_ bv192 256))))
(check-sat)
(assert (distinct x restored))
(check-sat)

; BYTE handler (src/instructions/handlers_bitwise.zig).
; impl: (x >> 8*(31-i)) & 0xff for i < 32, else 0. Reference: move byte i
; (big-endian) to the top and shift it down. The shift amount passed to
; @intCast must fit the u8 shift type.
(set-logic QF_BV)
(declare-const i (_ BitVec 256))
(declare-const x (_ BitVec 256))
(define-fun amount () (_ BitVec 256) (bvmul (_ bv8 256) (bvsub (_ bv31 256) i)))
(define-fun impl () (_ BitVec 256)
  (ite (bvuge i (_ bv32 256)) (_ bv0 256) (bvand (bvlshr x amount) (_ bv255 256))))
(define-fun spec () (_ BitVec 256)
  (ite (bvuge i (_ bv32 256)) (_ bv0 256)
    (bvlshr (bvshl x (bvmul (_ bv8 256) i)) (_ bv248 256))))
(check-sat)
(assert (or (distinct impl spec)
  (and (bvult i (_ bv32 256)) (bvugt amount (_ bv248 256)))
  (bvuge impl (_ bv256 256))))
(check-sat)

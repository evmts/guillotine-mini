; Frame.wordCount, wordAlignedSize and max_memory_end (src/frame.zig).
; wordCount(bytes) = bytes / 32 + (bytes % 32 != 0). The aligned size
; wordCount * 32 fits u32 exactly when bytes <= maxInt(u32) - 31, it is the
; least multiple of 32 covering bytes, and the checked u64 multiplication
; never loses bits for an accepted input.
(set-logic QF_BV)
(declare-const bytes (_ BitVec 64))
(define-fun words () (_ BitVec 64)
  (bvadd (bvudiv bytes (_ bv32 64))
         (ite (distinct (bvurem bytes (_ bv32 64)) (_ bv0 64)) (_ bv1 64) (_ bv0 64))))
(define-fun wide () (_ BitVec 128) (bvmul ((_ zero_extend 64) words) (_ bv32 128)))
(define-fun fits_u32 () Bool (bvule wide (_ bv4294967295 128)))
(define-fun max_memory_end () (_ BitVec 64) (_ bv4294967264 64))
(define-fun aligned () (_ BitVec 64) ((_ extract 63 0) wide))
(check-sat)
(assert (or (distinct fits_u32 (bvule bytes max_memory_end))
            (and fits_u32
                 (or (bvult aligned bytes)
                     (bvuge (bvsub aligned bytes) (_ bv32 64))
                     (distinct ((_ extract 4 0) aligned) #b00000)))))
(check-sat)

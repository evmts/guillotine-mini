; Frame.memoryRange (src/frame.zig). offset and len are u256 stack words.
; limit = min(max_memory_end, max_memory_size) <= maxInt(u32) - 31. After
; the two guards, the u64 casts are exact, off + length cannot wrap u64,
; and an accepted range has offset, len and end inside u32, so the three
; @intCast narrowings in the returned MemoryRange cannot trap.
(set-logic QF_BV)
(declare-const offset (_ BitVec 256))
(declare-const len (_ BitVec 256))
(declare-const limit (_ BitVec 64))
(define-fun z ((t (_ BitVec 64))) (_ BitVec 256) ((_ zero_extend 192) t))
(assert (bvule limit (_ bv4294967264 64)))
(assert (distinct len (_ bv0 256)))
(define-fun guard1 () Bool (or (bvugt offset (z limit)) (bvugt len (z limit))))
(define-fun off () (_ BitVec 64) ((_ extract 63 0) offset))
(define-fun length () (_ BitVec 64) ((_ extract 63 0) len))
(define-fun end () (_ BitVec 64) (bvadd off length))
(define-fun accepted () Bool (and (not guard1) (bvule end limit)))
(check-sat)
(assert (or
  (and (not guard1) (or (distinct (z off) offset) (distinct (z length) len)
                        (distinct (z end) (bvadd offset len))))
  (and accepted (or (bvugt off (_ bv4294967295 64)) (bvugt length (_ bv4294967295 64))
                    (bvugt end (_ bv4294967295 64)) (bvule end off)))
  ; completeness: a mathematically in-range region is accepted
  (and (bvule (bvadd ((_ zero_extend 1) offset) ((_ zero_extend 1) len))
              ((_ zero_extend 193) limit))
       (not accepted))))
(check-sat)

; The checked u256-to-usize cast and subsequent bounds check must select
; exactly the mathematically in-range indices, on native and WASM.
(set-logic QF_BV)
(declare-const index (_ BitVec 256))
(declare-const n64 (_ BitVec 64))
(declare-const n32 (_ BitVec 32))
(check-sat)
(assert (or
 (distinct (and (= ((_ extract 255 64) index) (_ bv0 192)) (bvult ((_ extract 63 0) index) n64))
           (bvult index ((_ zero_extend 192) n64)))
 (distinct (and (= ((_ extract 255 32) index) (_ bv0 224)) (bvult ((_ extract 31 0) index) n32))
           (bvult index ((_ zero_extend 224) n32)))))
(check-sat)

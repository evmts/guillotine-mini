; OpcodeMask (src/inspector.zig). An opcode selects word op / 64 and bit
; @truncate(op) as u6. Model the four u64 words as one 256-bit vector
; (word k occupies bits 64k..64k+63). Inserting op sets exactly bit op, so
; contains(q) after the insert holds iff q == op or q was already present.
(set-logic QF_BV)
(declare-const op (_ BitVec 8))
(declare-const q (_ BitVec 8))
(declare-const before (_ BitVec 256))
(define-fun word ((o (_ BitVec 8))) (_ BitVec 256) ((_ zero_extend 248) (bvudiv o (_ bv64 8))))
(define-fun bit ((o (_ BitVec 8))) (_ BitVec 256) ((_ zero_extend 250) ((_ extract 5 0) o)))
(define-fun position ((o (_ BitVec 8))) (_ BitVec 256)
  (bvadd (bvmul (_ bv64 256) (word o)) (bit o)))
(define-fun probe ((o (_ BitVec 8))) (_ BitVec 256) (bvshl (_ bv1 256) (position o)))
(define-fun after () (_ BitVec 256) (bvor before (probe op)))
(define-fun contains ((m (_ BitVec 256)) (o (_ BitVec 8))) Bool
  (distinct (bvand m (probe o)) (_ bv0 256)))
(check-sat)
(assert (or (bvugt (word op) (_ bv3 256))
            (distinct (position op) ((_ zero_extend 248) op))
            (distinct (contains after q) (or (= q op) (contains before q)))))
(check-sat)

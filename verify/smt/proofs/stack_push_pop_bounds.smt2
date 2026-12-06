; Frame.pushStack and popStack (src/frame.zig). The stack length is a
; usize bounded by config.stack_size. Inductive invariant len <= capacity:
; a successful push keeps it and cannot wrap, a successful pop reads index
; len - 1 inside the live prefix and cannot wrap below zero.
(set-logic QF_BV)
(declare-const len (_ BitVec 64))
(declare-const capacity (_ BitVec 64))
(declare-const do_push Bool)
(assert (bvule len capacity))
(define-fun push_ok () Bool (not (bvuge len capacity)))
(define-fun pop_ok () Bool (distinct len (_ bv0 64)))
(define-fun ok () Bool (ite do_push push_ok pop_ok))
(define-fun next () (_ BitVec 64)
  (ite do_push (bvadd len (_ bv1 64)) (bvsub len (_ bv1 64))))
(assert ok)
(check-sat)
(assert (or (bvugt next capacity)
            (and do_push (bvule next len))
            (and (not do_push) (or (bvuge next len) (bvuge (bvsub len (_ bv1 64)) len)))))
(check-sat)

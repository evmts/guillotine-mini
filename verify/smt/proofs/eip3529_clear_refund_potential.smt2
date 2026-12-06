; EIP-3529 SSTORE clear refund (src/instructions/handlers_storage.zig,
; London+ branch). Cases 1 and 2 add or remove GAS_STORAGE_CLEAR_REFUND.
; The branch tests only zero-ness of the three words and current != value,
; so they are modeled as Booleans (equal words share zero-ness, and two
; zero words are equal).
; Define the potential phi(slot) = 4800 when the slot was nonzero at
; transaction start and is zero now, else 0. Every write changes the
; counter by exactly phi(after) - phi(before), so the sum over any write
; sequence telescopes and the clear component never goes below zero.
(set-logic QF_LIA)
(declare-const original_zero Bool)
(declare-const current_zero Bool)
(declare-const value_zero Bool)
(declare-const changed Bool)
(assert (=> (not changed) (= current_zero value_zero)))
(assert (=> changed (not (and current_zero value_zero))))
(define-fun case1 () Int
  (ite (and (not original_zero) (not current_zero) value_zero) 4800 0))
(define-fun case2 () Int
  (ite (and (not original_zero) current_zero) 4800 0))
(define-fun delta () Int (ite changed (- case1 case2) 0))
(define-fun phi ((slot_zero Bool)) Int
  (ite (and (not original_zero) slot_zero) 4800 0))
(check-sat)
(assert (or (distinct delta (- (phi value_zero) (phi current_zero)))
            (< (phi value_zero) 0)))
(check-sat)

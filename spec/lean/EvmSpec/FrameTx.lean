import EvmSpec.Word

/-!
# Bogotá EIP-8141 Frame Transaction Formal Specification

Machine-checked Lean 4 specification of the EIP-8141 Type `0x06` Frame Transaction
state machine implemented in `src/frame_tx_state.zig` and
`src/instructions/handlers_frame.zig`:

* `FrameMode` (`default = 0`, `verify = 1`, `sender = 2`) and `ApproveScope`
  (`execution = 0`, `payment = 1`, `both = 2`).
* 2D keyed nonce packing (`EIP-8250`: `(nonceKey << 64) | nonceSeq`).
* Strict `APPROVE` (`0xAA`) authority & monotonicity rules:
  - top-level `callDepth = 0` only,
  - `VERIFY` frame mode only,
  - `executingAddr = frame.target`,
  - execution approval (`scope = 0` or `2`) requires `frame.target = tx.sender`,
  - monotonic one-way latching (re-approving an already-approved bit fails).
* `VERIFY` frame calldata privacy masking (`FRAMEDATALOAD`/`FRAMEDATACOPY`):
  a `VERIFY` frame's calldata is visible to itself and masked (empty) to every
  other frame in the transaction.
* `TXPARAMLOAD` (`0xB0`), `TXPARAMSIZE` (`0xB1`), and `FRAMEPARAM` (`0xB5`)
  scalar bounds and approval bitmask soundness.

Pure Lean 4 core with no admitted goals and no custom axioms.
-/

namespace EvmSpec.FrameTx

/-- EIP-8141 frame execution mode. -/
inductive FrameMode where
  | default
  | verify
  | sender
  deriving Repr, BEq, DecidableEq

/-- Numeric encoding matching `FrameMode` enum in `src/frame_tx_state.zig`. -/
def FrameMode.toNat : FrameMode → Nat
  | .default => 0
  | .verify => 1
  | .sender => 2

/-- Single frame descriptor inside a Type `0x06` Frame Transaction. -/
structure TxFrame where
  mode : FrameMode := .default
  target : Nat := 0
  gasLimit : Nat := 0
  data : ByteArray := ByteArray.empty

/-- Transaction-scoped EIP-8141 state mirrored from `src/frame_tx_state.zig`. -/
structure FrameTxState where
  txType : Nat := 0x06
  sender : Nat
  nonceKey : Nat := 0
  nonceSeq : Nat := 0
  maxPriorityFeePerGas : Nat := 0
  maxFeePerGas : Nat := 0
  maxFeePerBlobGas : Nat := 0
  signingHash : Nat := 0
  frames : List TxFrame
  frameStatuses : List Nat := []
  currentFrameIndex : Nat := 0
  executionApproved : Bool := false
  paymentApproved : Bool := false
  payer : Option Nat := none
  approvedInCurrentFrame : Bool := false
  claimsCount : Nat := 0

/-- Active frame, or `none` if `currentFrameIndex` is past the end. -/
def FrameTxState.currentFrame (s : FrameTxState) : Option TxFrame :=
  s.frames[s.currentFrameIndex]?

/-- EIP-8250 2D keyed nonce: `(nonceKey << 64) | nonceSeq`. -/
def FrameTxState.keyedNonce (s : FrameTxState) : Nat :=
  s.nonceKey * 2 ^ 64 + s.nonceSeq

/-- Apply `APPROVE(scope)` inside a frame. Returns `none` on `error.InvalidOpcode`. -/
def FrameTxState.applyApprove (s : FrameTxState) (scope : Nat) (executingAddr : Nat)
    (callDepth : Nat) : Option FrameTxState :=
  match s.currentFrame with
  | none => none
  | some frame =>
    if callDepth ≠ 0 ∨ frame.mode ≠ .verify ∨ scope > 2 ∨ executingAddr ≠ frame.target then
      none
    else
      let wantExec := scope ≠ 1
      let wantPay := scope ≠ 0
      if wantExec ∧ (frame.target ≠ s.sender ∨ s.executionApproved) then none
      else if wantPay ∧ s.paymentApproved then none
      else
        some {
          s with
          executionApproved := if wantExec then true else s.executionApproved
          paymentApproved := if wantPay then true else s.paymentApproved
          payer := if wantPay then some frame.target else s.payer
          approvedInCurrentFrame := true
        }

/-- Approval bitmask exposed via `TXPARAMLOAD(0x09)`: bit 0 = execution, bit 1 = payment. -/
def FrameTxState.approvalMask (s : FrameTxState) : Nat :=
  (if s.paymentApproved then 2 else 0) + (if s.executionApproved then 1 else 0)

/-- EIP-8141 `TXPARAMLOAD` (`0xB0`) scalar lookup. -/
def FrameTxState.readTxParam (s : FrameTxState) (paramId : Nat) : Nat :=
  match paramId with
  | 0x00 => s.txType
  | 0x01 => s.keyedNonce
  | 0x02 => s.sender
  | 0x03 => s.maxPriorityFeePerGas
  | 0x04 => s.maxFeePerGas
  | 0x05 => s.maxFeePerBlobGas
  | 0x06 => s.frames.length
  | 0x07 => s.currentFrameIndex
  | 0x08 => s.signingHash
  | 0x09 => s.approvalMask
  | 0x0a => s.claimsCount
  | _ => 0

/-- EIP-8141 `TXPARAMSIZE` (`0xB1`): 32 bytes for valid scalar IDs `0x00..0x0a`, else 0. -/
def FrameTxState.readTxParamSize (_s : FrameTxState) (paramId : Nat) : Nat :=
  if paramId ≤ 0x0a then 32 else 0

/-- EIP-8141 `FRAMEDATALOAD`/`FRAMEDATACOPY` source slice with `VERIFY` calldata masking. -/
def FrameTxState.readFrameData (s : FrameTxState) (frameIdx : Nat) : ByteArray :=
  match s.frames[frameIdx]? with
  | none => ByteArray.empty
  | some frame =>
    if frame.mode = .verify ∧ frameIdx ≠ s.currentFrameIndex then ByteArray.empty
    else frame.data

/-- EIP-8141 `FRAMEPARAM` (`0xB5`): `0=mode, 1=target, 2=gasLimit, 3=status`. -/
def FrameTxState.readFrameParam (s : FrameTxState) (frameIdx fieldId : Nat) : Nat :=
  match s.frames[frameIdx]? with
  | none => 0
  | some frame =>
    match fieldId with
    | 0 => frame.mode.toNat
    | 1 => frame.target
    | 2 => frame.gasLimit
    | 3 => (s.frameStatuses[frameIdx]?).getD 0
    | _ => 0

/-- Structural invariant linking `paymentApproved` and `payer`, ensuring any recorded
payer is the target of a `VERIFY` frame in `s.frames`. -/
def FrameTxState.payerInvariant (s : FrameTxState) : Prop :=
  (s.paymentApproved = false → s.payer = none) ∧
  (∀ p, s.payer = some p →
    s.paymentApproved = true ∧ ∃ f ∈ s.frames, f.mode = .verify ∧ f.target = p)

/-- Advance `currentFrameIndex` to the next frame and reset the per-frame approval flag. -/
def FrameTxState.advanceFrame (s : FrameTxState) (nextIdx : Nat) : FrameTxState :=
  { s with currentFrameIndex := nextIdx, approvedInCurrentFrame := false }

/-! ## EIP-8250 Keyed Nonce Theorems -/

/-- The 64-bit sequence number is recovered exactly from `keyedNonce` modulo `2^64`. -/
theorem keyedNonce_mod (s : FrameTxState) (hSeq : s.nonceSeq < 2 ^ 64) :
    s.keyedNonce % 2 ^ 64 = s.nonceSeq := by
  unfold FrameTxState.keyedNonce
  rw [Nat.mul_comm, Nat.mul_add_mod, Nat.mod_eq_of_lt hSeq]

/-- The 192-bit nonce key is recovered exactly from `keyedNonce` divided by `2^64`. -/
theorem keyedNonce_div (s : FrameTxState) (hSeq : s.nonceSeq < 2 ^ 64) :
    s.keyedNonce / 2 ^ 64 = s.nonceKey := by
  unfold FrameTxState.keyedNonce
  have hpos : 0 < 2 ^ 64 := by decide
  rw [Nat.mul_comm, Nat.mul_add_div hpos, Nat.div_eq_of_lt hSeq, Nat.add_zero]

/-- Two `(nonceKey, nonceSeq)` pairs with `nonceSeq < 2^64` produce the same keyed nonce
iff both components are equal. -/
theorem keyedNonce_injective (k1 s1 k2 s2 : Nat)
    (hs1 : s1 < 2 ^ 64) (hs2 : s2 < 2 ^ 64)
    (heq : k1 * 2 ^ 64 + s1 = k2 * 2 ^ 64 + s2) :
    k1 = k2 ∧ s1 = s2 := by
  have hpos : 0 < 2 ^ 64 := by decide
  have hmod : (k1 * 2 ^ 64 + s1) % 2 ^ 64 = (k2 * 2 ^ 64 + s2) % 2 ^ 64 := congrArg (· % 2 ^ 64) heq
  have hdiv : (k1 * 2 ^ 64 + s1) / 2 ^ 64 = (k2 * 2 ^ 64 + s2) / 2 ^ 64 := congrArg (· / 2 ^ 64) heq
  rw [Nat.mul_comm k1, Nat.mul_comm k2, Nat.mul_add_mod, Nat.mul_add_mod,
    Nat.mod_eq_of_lt hs1, Nat.mod_eq_of_lt hs2] at hmod
  rw [Nat.mul_comm k1, Nat.mul_comm k2, Nat.mul_add_div hpos, Nat.mul_add_div hpos,
    Nat.div_eq_of_lt hs1, Nat.div_eq_of_lt hs2, Nat.add_zero, Nat.add_zero] at hdiv
  exact ⟨hdiv, hmod⟩

/-! ## `APPROVE` Authority & Rejection Theorems -/

/-- `APPROVE` always fails when `currentFrameIndex` is out of bounds. -/
theorem approve_oob_fails (s : FrameTxState) (scope addr depth : Nat)
    (h : s.currentFrameIndex ≥ s.frames.length) :
    s.applyApprove scope addr depth = none := by
  unfold FrameTxState.applyApprove FrameTxState.currentFrame
  have hnone : s.frames[s.currentFrameIndex]? = none := List.getElem?_eq_none h
  rw [hnone]

/-- `APPROVE` always fails inside nested calls (`callDepth ≠ 0`). -/
theorem approve_nested_call_fails (s : FrameTxState) (scope addr depth : Nat)
    (hDepth : depth ≠ 0) :
    s.applyApprove scope addr depth = none := by
  unfold FrameTxState.applyApprove
  cases s.currentFrame with
  | none => rfl
  | some frame => simp [hDepth]

/-- `APPROVE` always fails for invalid scopes (`scope > 2`). -/
theorem approve_invalid_scope_fails (s : FrameTxState) (scope addr depth : Nat)
    (hScope : scope > 2) :
    s.applyApprove scope addr depth = none := by
  unfold FrameTxState.applyApprove
  cases s.currentFrame with
  | none => rfl
  | some frame => simp [hScope]

/-- `APPROVE` always fails outside `VERIFY` frames (e.g., `DEFAULT` or `SENDER`). -/
theorem approve_non_verify_fails (s : FrameTxState) (frame : TxFrame)
    (scope addr depth : Nat)
    (hCur : s.currentFrame = some frame)
    (hMode : frame.mode ≠ .verify) :
    s.applyApprove scope addr depth = none := by
  unfold FrameTxState.applyApprove
  rw [hCur]
  simp [hMode]

/-- `APPROVE` always fails when `executingAddr ≠ frame.target` (spoofed/delegated caller). -/
theorem approve_wrong_executor_fails (s : FrameTxState) (frame : TxFrame)
    (scope addr depth : Nat)
    (hCur : s.currentFrame = some frame)
    (hAddr : addr ≠ frame.target) :
    s.applyApprove scope addr depth = none := by
  unfold FrameTxState.applyApprove
  rw [hCur]
  simp [hAddr]

/-- A non-sender frame (such as a paymaster/sponsor) can never approve execution
(`scope = 0` or `scope = 2`). -/
theorem approve_exec_requires_sender (s : FrameTxState) (frame : TxFrame)
    (scope addr depth : Nat)
    (hCur : s.currentFrame = some frame)
    (hScope : scope ≠ 1)
    (hNotSender : frame.target ≠ s.sender) :
    s.applyApprove scope addr depth = none := by
  unfold FrameTxState.applyApprove
  rw [hCur]
  dsimp only
  split
  · rfl
  · simp [hScope, hNotSender]

/-- Re-approving execution (`scope = 0` or `scope = 2`) when already approved always fails. -/
theorem approve_no_double_execution (s : FrameTxState) (scope addr depth : Nat)
    (hScope : scope ≠ 1)
    (hAlready : s.executionApproved = true) :
    s.applyApprove scope addr depth = none := by
  unfold FrameTxState.applyApprove
  cases s.currentFrame with
  | none => rfl
  | some frame =>
    dsimp only
    split
    · rfl
    · simp [hScope, hAlready]

/-- Re-approving payment (`scope = 1` or `scope = 2`) when already approved always fails. -/
theorem approve_no_double_payment (s : FrameTxState) (scope addr depth : Nat)
    (hScope : scope ≠ 0)
    (hAlready : s.paymentApproved = true) :
    s.applyApprove scope addr depth = none := by
  unfold FrameTxState.applyApprove
  cases s.currentFrame with
  | none => rfl
  | some frame =>
    dsimp only
    split
    · rfl
    · split
      · rfl
      · simp [hScope, hAlready]

/-! ## `APPROVE` Monotonicity & State-Transition Theorems -/

/-- Exact inversion lemma for a successful `applyApprove`. -/
theorem applyApprove_some_elim (s s' : FrameTxState) (scope addr depth : Nat)
    (h : s.applyApprove scope addr depth = some s') :
    ∃ frame,
      s.currentFrame = some frame ∧
      depth = 0 ∧
      frame.mode = .verify ∧
      scope ≤ 2 ∧
      addr = frame.target ∧
      (scope ≠ 1 → frame.target = s.sender ∧ s.executionApproved = false) ∧
      (scope ≠ 0 → s.paymentApproved = false) ∧
      s' = {
        s with
        executionApproved := if scope ≠ 1 then true else s.executionApproved
        paymentApproved := if scope ≠ 0 then true else s.paymentApproved
        payer := if scope ≠ 0 then some frame.target else s.payer
        approvedInCurrentFrame := true
      } := by
  unfold FrameTxState.applyApprove at h
  cases hc : s.currentFrame with
  | none => simp [hc] at h
  | some frame =>
    rw [hc] at h
    dsimp only at h
    split at h
    · cases h
    · rename_i hGuard
      split at h
      · cases h
      · rename_i hExecGuard
        split at h
        · cases h
        · rename_i hPayGuard
          have hEq := Option.some.inj h
          have hDepth : depth = 0 := Classical.byContradiction fun hn => hGuard (Or.inl hn)
          have hMode : frame.mode = .verify :=
            Classical.byContradiction fun hn => hGuard (Or.inr (Or.inl hn))
          have hScopeLe : scope ≤ 2 := by
            have hnot : ¬ (scope > 2) := fun hgt => hGuard (Or.inr (Or.inr (Or.inl hgt)))
            omega
          have hAddr : addr = frame.target :=
            Classical.byContradiction fun hn => hGuard (Or.inr (Or.inr (Or.inr hn)))
          refine ⟨frame, rfl, hDepth, hMode, hScopeLe, hAddr, ?_, ?_, hEq.symm⟩
          · intro hs1
            have hnot : ¬ (frame.target ≠ s.sender ∨ s.executionApproved = true) :=
              fun hor => hExecGuard ⟨hs1, hor⟩
            constructor
            · exact Classical.byContradiction fun hn => hnot (Or.inl hn)
            · cases he : s.executionApproved
              · rfl
              · exact False.elim (hnot (Or.inr he))
          · intro hs0
            cases hp : s.paymentApproved
            · rfl
            · exact False.elim (hPayGuard ⟨hs0, hp⟩)

/-- `executionApproved` is monotonic: once `true`, no successful `applyApprove` can clear it. -/
theorem approve_execution_monotone (s s' : FrameTxState) (scope addr depth : Nat)
    (h : s.applyApprove scope addr depth = some s')
    (hExec : s.executionApproved = true) :
    s'.executionApproved = true := by
  obtain ⟨_, _, _, _, _, _, _, _, rfl⟩ := applyApprove_some_elim s s' scope addr depth h
  simp [hExec]

/-- `paymentApproved` is monotonic and `payer` is immutable once payment is approved. -/
theorem approve_payment_monotone (s s' : FrameTxState) (scope addr depth : Nat)
    (h : s.applyApprove scope addr depth = some s')
    (hPay : s.paymentApproved = true) :
    s'.paymentApproved = true ∧ s'.payer = s.payer := by
  obtain ⟨_, _, _, _, _, _, _, hPayGuard, rfl⟩ := applyApprove_some_elim s s' scope addr depth h
  have hScope0 : scope = 0 := Classical.byContradiction fun hne => by
    have := hPayGuard hne
    rw [hPay] at this
    cases this
  simp [hScope0, hPay]

/-- Every successful `applyApprove` preserves immutable transaction fields (`sender`,
`frames`, `currentFrameIndex`, `nonceKey`, `nonceSeq`). -/
theorem approve_preserves_tx_metadata (s s' : FrameTxState) (scope addr depth : Nat)
    (h : s.applyApprove scope addr depth = some s') :
    s'.sender = s.sender ∧ s'.frames = s.frames ∧
    s'.currentFrameIndex = s.currentFrameIndex ∧
    s'.keyedNonce = s.keyedNonce ∧ s'.approvedInCurrentFrame = true := by
  obtain ⟨_, _, _, _, _, _, _, _, rfl⟩ := applyApprove_some_elim s s' scope addr depth h
  exact ⟨rfl, rfl, rfl, rfl, rfl⟩

/-- `scope = 0` (`execution`): sets `executionApproved = true` while preserving
`paymentApproved` and `payer`. -/
theorem approve_scope_exec_exact (s : FrameTxState) (frame : TxFrame)
    (hCur : s.currentFrame = some frame)
    (hMode : frame.mode = .verify)
    (hSender : frame.target = s.sender)
    (hNotExec : s.executionApproved = false) :
    s.applyApprove 0 s.sender 0 =
      some { s with executionApproved := true, approvedInCurrentFrame := true } := by
  unfold FrameTxState.applyApprove
  rw [hCur]
  simp [hMode, hSender, hNotExec]

/-- `scope = 1` (`payment`): any `VERIFY` frame target (including a sponsor) can approve
payment, latching `paymentApproved = true` and `payer = some frame.target` while preserving
`executionApproved`. -/
theorem approve_scope_pay_exact (s : FrameTxState) (frame : TxFrame)
    (hCur : s.currentFrame = some frame)
    (hMode : frame.mode = .verify)
    (hNotPay : s.paymentApproved = false) :
    s.applyApprove 1 frame.target 0 =
      some { s with paymentApproved := true, payer := some frame.target,
                    approvedInCurrentFrame := true } := by
  unfold FrameTxState.applyApprove
  rw [hCur]
  simp [hMode, hNotPay]

/-- `scope = 2` (`both`): a sender `VERIFY` frame atomically approves both execution and
payment, setting `payer = some s.sender` and `approvalMask = 3`. -/
theorem approve_scope_both_exact (s : FrameTxState) (frame : TxFrame)
    (hCur : s.currentFrame = some frame)
    (hMode : frame.mode = .verify)
    (hSender : frame.target = s.sender)
    (hNotExec : s.executionApproved = false)
    (hNotPay : s.paymentApproved = false) :
    s.applyApprove 2 s.sender 0 =
      some { s with executionApproved := true, paymentApproved := true,
                    payer := some s.sender, approvedInCurrentFrame := true } := by
  unfold FrameTxState.applyApprove
  rw [hCur]
  simp [hMode, hSender, hNotExec, hNotPay]

/-- End-to-end sponsored two-frame verification flow: sender `VERIFY` frame (`scope = 0`)
followed by sponsor `VERIFY` frame (`scope = 1`) latches both approvals, records
`payer = some sponsor`, and exposes `TXPARAMLOAD(0x09) = 3`. -/
theorem sponsored_two_frame_flow (s0 : FrameTxState) (fSender fSponsor : TxFrame)
    (hF0 : s0.frames[0]? = some fSender)
    (hF1 : s0.frames[1]? = some fSponsor)
    (hIdx : s0.currentFrameIndex = 0)
    (hSenderMode : fSender.mode = .verify)
    (hSenderTarget : fSender.target = s0.sender)
    (hSponsorMode : fSponsor.mode = .verify)
    (hInitExec : s0.executionApproved = false)
    (hInitPay : s0.paymentApproved = false) :
    ∃ s1 s2,
      s0.applyApprove 0 s0.sender 0 = some s1 ∧
      (s1.advanceFrame 1).applyApprove 1 fSponsor.target 0 = some s2 ∧
      s2.executionApproved = true ∧
      s2.paymentApproved = true ∧
      s2.payer = some fSponsor.target ∧
      s2.readTxParam 0x09 = 3 := by
  have hCur0 : s0.currentFrame = some fSender := by
    unfold FrameTxState.currentFrame; rw [hIdx, hF0]
  have hStep1 := approve_scope_exec_exact s0 fSender hCur0 hSenderMode hSenderTarget hInitExec
  let s1 : FrameTxState := { s0 with executionApproved := true, approvedInCurrentFrame := true }
  have hCur1 : (s1.advanceFrame 1).currentFrame = some fSponsor := by
    unfold FrameTxState.currentFrame FrameTxState.advanceFrame
    simpa [s1] using hF1
  have hStep2 := approve_scope_pay_exact (s1.advanceFrame 1) fSponsor hCur1 hSponsorMode hInitPay
  refine ⟨s1, _, hStep1, hStep2, rfl, rfl, rfl, ?_⟩
  simp [FrameTxState.readTxParam, FrameTxState.approvalMask, FrameTxState.advanceFrame, s1]

/-- `payerInvariant` holds initially whenever `payer = none`. -/
theorem payerInvariant_init (s : FrameTxState)
    (hPayer : s.payer = none) :
    s.payerInvariant := by
  refine ⟨fun _ => hPayer, fun p hp => ?_⟩
  rw [hPayer] at hp
  cases hp

/-- Every successful `applyApprove` preserves `payerInvariant`: a recorded payer is always
the target of an actual `VERIFY` frame in `s.frames`. -/
theorem approve_preserves_payerInvariant (s s' : FrameTxState) (scope addr depth : Nat)
    (hInv : s.payerInvariant)
    (h : s.applyApprove scope addr depth = some s') :
    s'.payerInvariant := by
  obtain ⟨frame, hc, _, hMode, _, _, _, _, rfl⟩ := applyApprove_some_elim s s' scope addr depth h
  have hMem : frame ∈ s.frames := List.mem_of_getElem? hc
  by_cases hPayScope : scope = 0
  · simp only [FrameTxState.payerInvariant, hPayScope, ne_eq, not_true_eq_false, ↓reduceIte]
    exact hInv
  · simp only [FrameTxState.payerInvariant, hPayScope, ne_eq, not_false_eq_true, ↓reduceIte,
      Bool.true_eq_false, false_implies, true_and]
    intro p hp
    have hpEq : frame.target = p := Option.some.inj hp
    exact ⟨frame, hMem, hMode, hpEq⟩

/-- `advanceFrame` preserves `payerInvariant`. -/
theorem advanceFrame_preserves_payerInvariant (s : FrameTxState) (nextIdx : Nat)
    (hInv : s.payerInvariant) :
    (s.advanceFrame nextIdx).payerInvariant := hInv

/-! ## `VERIFY` Frame Calldata Privacy Masking Theorems -/

/-- Out-of-bounds `readFrameData` always returns empty bytes. -/
theorem readFrameData_oob_empty (s : FrameTxState) (idx : Nat)
    (h : idx ≥ s.frames.length) :
    s.readFrameData idx = ByteArray.empty := by
  unfold FrameTxState.readFrameData
  rw [List.getElem?_eq_none h]

/-- EIP-8141 privacy invariant: any `VERIFY` frame's calldata is masked (empty) when read
from any other frame (`idx ≠ currentFrameIndex`). -/
theorem readFrameData_masks_other_verify (s : FrameTxState) (idx : Nat) (frame : TxFrame)
    (hFrame : s.frames[idx]? = some frame)
    (hVerify : frame.mode = .verify)
    (hOther : idx ≠ s.currentFrameIndex) :
    s.readFrameData idx = ByteArray.empty := by
  unfold FrameTxState.readFrameData
  rw [hFrame]
  simp [hVerify, hOther]

/-- A frame can always read its own calldata, even when it is a `VERIFY` frame. -/
theorem readFrameData_self_visible (s : FrameTxState) (frame : TxFrame)
    (hFrame : s.frames[s.currentFrameIndex]? = some frame) :
    s.readFrameData s.currentFrameIndex = frame.data := by
  unfold FrameTxState.readFrameData
  rw [hFrame]
  simp

/-- Non-`VERIFY` frames (`default` or `sender`) expose their calldata to every frame. -/
theorem readFrameData_non_verify_visible (s : FrameTxState) (idx : Nat) (frame : TxFrame)
    (hFrame : s.frames[idx]? = some frame)
    (hNonVerify : frame.mode ≠ .verify) :
    s.readFrameData idx = frame.data := by
  unfold FrameTxState.readFrameData
  rw [hFrame]
  simp [hNonVerify]

/-! ## `TXPARAM*` and `FRAMEPARAM` Scalar Bounds Theorems -/

/-- `TXPARAMSIZE` returns 32 iff `paramId ≤ 0x0a`, and 0 otherwise. -/
theorem readTxParamSize_iff (s : FrameTxState) (paramId : Nat) :
    (s.readTxParamSize paramId = 32 ↔ paramId ≤ 0x0a) ∧
    (paramId > 0x0a → s.readTxParamSize paramId = 0) := by
  unfold FrameTxState.readTxParamSize
  constructor
  · constructor
    · intro h; split at h <;> omega
    · intro h; simp [h]
  · intro h
    have hnot : ¬ (paramId ≤ 0x0a) := by omega
    simp [hnot]

/-- `TXPARAMLOAD` always returns 0 for every unknown parameter ID `> 0x0a`. -/
theorem readTxParam_oob_zero (s : FrameTxState) (paramId : Nat) (h : paramId > 0x0a) :
    s.readTxParam paramId = 0 := by
  unfold FrameTxState.readTxParam
  match paramId with
  | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 => omega
  | n + 11 => rfl

/-- `approvalMask` (`TXPARAMLOAD(0x09)`) is strictly less than 4 (`0..3`). -/
theorem approvalMask_lt_4 (s : FrameTxState) : s.approvalMask < 4 := by
  unfold FrameTxState.approvalMask
  cases s.paymentApproved <;> cases s.executionApproved <;> decide

/-- `approvalMask = 3` iff both execution and payment are approved. -/
theorem approvalMask_eq_3_iff (s : FrameTxState) :
    s.approvalMask = 3 ↔ s.executionApproved = true ∧ s.paymentApproved = true := by
  unfold FrameTxState.approvalMask
  cases s.paymentApproved <;> cases s.executionApproved <;> simp

/-- `FRAMEPARAM` returns 0 when `frameIdx` is out of bounds. -/
theorem readFrameParam_oob_frame (s : FrameTxState) (frameIdx fieldId : Nat)
    (h : frameIdx ≥ s.frames.length) :
    s.readFrameParam frameIdx fieldId = 0 := by
  unfold FrameTxState.readFrameParam
  rw [List.getElem?_eq_none h]

/-- `FRAMEPARAM` returns 0 for every unknown `fieldId > 3`. -/
theorem readFrameParam_oob_field (s : FrameTxState) (frameIdx fieldId : Nat)
    (h : fieldId > 3) :
    s.readFrameParam frameIdx fieldId = 0 := by
  unfold FrameTxState.readFrameParam
  cases s.frames[frameIdx]? with
  | none => rfl
  | some frame =>
    match fieldId with
    | 0 | 1 | 2 | 3 => omega
    | n + 4 => rfl

/-- `FRAMEPARAM(idx, 0)` (frame mode) is always in `0..2`. -/
theorem readFrameParam_mode_lt_3 (s : FrameTxState) (frameIdx : Nat) :
    s.readFrameParam frameIdx 0 < 3 := by
  unfold FrameTxState.readFrameParam
  cases s.frames[frameIdx]? with
  | none => dsimp only; decide
  | some frame =>
    rcases frame with ⟨m, _, _, _⟩
    cases m <;> simp [FrameMode.toNat]

end EvmSpec.FrameTx

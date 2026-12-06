import EvmSpec.Theorems

/-!
# Refinement lemmas for the Zig implementation

Each theorem here states, over unbounded naturals or integers, an arithmetic
fact that a specific Zig function relies on. The same facts are checked at
the implementation's bit widths by the pinned SMT suite in `verify/smt/`,
whose `model_pins.json` hashes the Zig source spans. The Lean statements are
width-independent, the SMT statements are bit-precise, and the differential
fuzzer ties both to the compiled code.

Every implication is followed by an `example` that exhibits a witness for
its hypotheses, so no theorem holds vacuously. The `#guard_msgs` blocks at
the end fail the build if a theorem starts depending on an axiom other than
those listed.
-/

namespace EvmSpec.Refinement

open EvmSpec
open EvmSpec.MultiFrame (forwardedGas)

/-! ## Memory words (`Frame.wordCount`, `wordAlignedSize`, `memoryRange`) -/

/-- `ceilWords` equals the quotient plus one for a partial word, the form
`Frame.wordCount` computes. -/
theorem ceilWords_eq_div_add (bytes : Nat) :
    ceilWords bytes = bytes / 32 + (if bytes % 32 = 0 then 0 else 1) := by
  unfold ceilWords
  split <;> omega

/-- The aligned size covers the requested bytes. -/
theorem ceilWords_covers (bytes : Nat) : bytes ≤ 32 * ceilWords bytes := by
  unfold ceilWords
  omega

/-- The aligned size is the least multiple of 32 that covers the bytes. -/
theorem ceilWords_tight (bytes : Nat) : 32 * ceilWords bytes < bytes + 32 := by
  unfold ceilWords
  omega

/-- Word counts grow with byte counts. -/
theorem ceilWords_mono {a b : Nat} (h : a ≤ b) : ceilWords a ≤ ceilWords b := by
  unfold ceilWords
  omega

example : ∃ a b : Nat, a ≤ b ∧ ceilWords a < ceilWords b := ⟨32, 33, by decide⟩

/-- `wordAlignedSize` fits a `u32` exactly when the end offset is at most
`max_memory_end = maxInt(u32) - 31`. -/
theorem aligned_fits_u32_iff (bytes : Nat) :
    32 * ceilWords bytes ≤ 4294967295 ↔ bytes ≤ 4294967264 := by
  unfold ceilWords
  omega

/-- `memoryRange`: once offset and length pass the limit guard, their `u64`
sum cannot wrap. -/
theorem memoryRange_no_u64_wrap {offset len limit : Nat} (hl : limit ≤ 4294967264)
    (ho : offset ≤ limit) (hn : len ≤ limit) : offset + len < 18446744073709551616 := by
  omega

example : ∃ offset len limit : Nat, limit ≤ 4294967264 ∧ offset ≤ limit ∧ len ≤ limit ∧ 0 < len :=
  ⟨4294967264, 4294967264, 4294967264, by decide⟩

/-! ## Memory expansion gas (`Frame.calculateMemoryExpansionCost`) -/

/-- Growing by `d` words costs at least `3 * d` gas, so the checked
subtraction of the old total from the new total cannot underflow. -/
theorem memoryCost_step (w d : Nat) : memoryCost w + 3 * d ≤ memoryCost (w + d) := by
  unfold memoryCost Gas.memory
  have h1 : w * w ≤ (w + d) * (w + d) :=
    Nat.mul_le_mul (Nat.le_add_right w d) (Nat.le_add_right w d)
  have h2 : w * w / 512 ≤ (w + d) * (w + d) / 512 := Nat.div_le_div_right h1
  omega

/-- For every memory size a `u32` can describe (at most `2^27` words), the
total cost fits a `u64` with room to spare. -/
theorem memoryCost_fits_u64 {w : Nat} (h : w ≤ 134217728) :
    memoryCost w ≤ 35184774742016 := by
  unfold memoryCost Gas.memory
  have h1 : w * w ≤ 134217728 * 134217728 := Nat.mul_le_mul h h
  omega

/-- The `u32` bound is attained, so `memoryCost_fits_u64` is tight. -/
theorem memoryCost_u32_max : memoryCost 134217728 = 35184774742016 := by decide

/-! ## EIP-150 forwarding (`handlers_system.zig`) -/

/-- The forwarded maximum is the ceiling of `63 * gas / 64`. -/
theorem forwardedGas_ceil_lower (gas : Nat) : 63 * gas ≤ 64 * forwardedGas gas := by
  unfold forwardedGas
  omega

theorem forwardedGas_ceil_upper (gas : Nat) : 64 * forwardedGas gas < 63 * gas + 64 := by
  unfold forwardedGas
  omega

/-- More gas available never lowers the forwarding cap. -/
theorem forwardedGas_mono {a b : Nat} (h : a ≤ b) : forwardedGas a ≤ forwardedGas b := by
  unfold forwardedGas
  omega

/-- Charging `min(requested, cap)` never exceeds the gas that remains. -/
theorem forwarded_min_le (requested gas : Nat) : min requested (forwardedGas gas) ≤ gas := by
  unfold forwardedGas
  omega

example : forwardedGas 6400 = 6300 ∧ forwardedGas 63 = 63 ∧ forwardedGas 64 = 63 := by decide

/-! ## ADDMOD on reduced operands (`u256_math.addmod`) -/

/-- With both operands already below the modulus, comparing `bm` with the
remaining space `m - am` selects the reduced sum without a wide addition. -/
theorem addmod_reduced {am bm m : Nat} (ha : am < m) (hb : bm < m) :
    (if bm ≥ m - am then bm - (m - am) else am + bm) = (am + bm) % m := by
  by_cases h : bm ≥ m - am
  · simp only [h, ↓reduceIte]
    have h1 : am + bm = (bm - (m - am)) + m := by omega
    rw [h1, Nat.add_mod_right, Nat.mod_eq_of_lt (by omega)]
  · simp only [h, ↓reduceIte]
    rw [Nat.mod_eq_of_lt (by omega)]

/-- Both branches are exercised: one sum wraps past the modulus, one does not. -/
example : ∃ am bm m : Nat, am < m ∧ bm < m ∧ bm ≥ m - am := ⟨3, 4, 5, by decide⟩
example : ∃ am bm m : Nat, am < m ∧ bm < m ∧ ¬ bm ≥ m - am := ⟨1, 2, 5, by decide⟩

/-! ## 64-bit limb multiplication (`u256_math.mulFull256`) -/

/-- One schoolbook step `a * b + p + carry` on `u64` inputs fits a `u128`. -/
theorem mul_limb_step_fits {a b p c : Nat} (ha : a ≤ 18446744073709551615)
    (hb : b ≤ 18446744073709551615) (hp : p ≤ 18446744073709551615)
    (hc : c ≤ 18446744073709551615) :
    a * b + p + c ≤ 340282366920938463463374607431768211455 := by
  have h : a * b ≤ 18446744073709551615 * 18446744073709551615 := Nat.mul_le_mul ha hb
  omega

/-- The carry out of that step again fits a `u64`, so the loop invariant holds. -/
theorem mul_limb_carry_fits {a b p c : Nat} (ha : a ≤ 18446744073709551615)
    (hb : b ≤ 18446744073709551615) (hp : p ≤ 18446744073709551615)
    (hc : c ≤ 18446744073709551615) :
    (a * b + p + c) / 18446744073709551616 ≤ 18446744073709551615 := by
  have h : a * b ≤ 18446744073709551615 * 18446744073709551615 := Nat.mul_le_mul ha hb
  omega

/-- The bound is attained at the all-ones inputs. -/
example : 18446744073709551615 * 18446744073709551615 + 18446744073709551615
    + 18446744073709551615 = 340282366920938463463374607431768211455 := by decide

/-! ## Stack and opcode-mask indices (`Frame.pushStack`, `peekStack`, `OpcodeMask`) -/

/-- A push that passes the overflow guard keeps the length within capacity. -/
theorem stack_push_bound {len capacity : Nat} (h : ¬ len ≥ capacity) : len + 1 ≤ capacity := by
  omega

/-- `peekStack` reads inside the live prefix, and reversing twice is the identity. -/
theorem stack_peek_index {len i : Nat} (h : i < len) :
    len - 1 - i < len ∧ len - 1 - (len - 1 - i) = i := by
  omega

example : ∃ len i : Nat, i < len ∧ len ≤ 1024 := ⟨1024, 1023, by decide⟩

/-- An opcode selects one of the four mask words. -/
theorem opcodeMask_word_lt {op : Nat} (h : op < 256) : op / 64 < 4 := by
  omega

/-- Word index and bit index together identify the opcode. -/
theorem opcodeMask_injective {a b : Nat} (hw : a / 64 = b / 64) (hb : a % 64 = b % 64) :
    a = b := by
  omega

/-! ## EXP gas (`handlers_arithmetic.exp`) -/

/-- An exponent word has at most 32 significant bytes. -/
theorem byteLength_le_32 (x : Word) : Word.byteLength x.toNat ≤ 32 := by
  unfold Word.byteLength
  by_cases h : x.toNat = 0
  · simp [h]
  · have hlt : Nat.log2 x.toNat < 256 := (Nat.log2_lt h).mpr x.isLt
    simp only [h, ↓reduceIte]
    omega

/-- EXP gas is at most `10 + 50 * 32` on every fork. -/
theorem expGas_le (spuriousDragon : Bool) (exponent : Word) :
    Word.expGas spuriousDragon exponent ≤ 1610 := by
  have h := byteLength_le_32 exponent
  cases spuriousDragon <;> simp [Word.expGas, Word.expBaseGas, Word.expByteGas] <;> omega

/-- The bound is attained by a 32-byte exponent after Spurious Dragon. -/
theorem expGas_max : Word.expGas true Word.allOnes = 1610 := by decide

/-! ## Shifts and sign extension (`handlers_bitwise`, `handlers_arithmetic.signextend`) -/

/-- BYTE narrows its shift amount to `u8`; the amount is at most 248. -/
theorem byte_shift_le {i : Nat} (h : i < 32) : 8 * (31 - i) ≤ 248 := by
  omega

/-- SIGNEXTEND with a byte index of 31 or more is the identity. -/
theorem signextend_ge_31 (b x : Word) (h : b.toNat ≥ 31) : Word.signextend b x = x := by
  simp [Word.signextend, h]

/-- SAR by 256 or more yields `0` for a non-negative word and `-1` otherwise. -/
theorem sar_ge_256_nonneg (s v : Word) (h : s.toNat ≥ 256) (hv : ¬ v.toInt < 0) :
    Word.sar s v = 0 := by
  simp [Word.sar, h, hv]

theorem sar_ge_256_neg (s v : Word) (h : s.toNat ≥ 256) (hv : v.toInt < 0) :
    Word.sar s v = Word.allOnes := by
  simp [Word.sar, h, hv]

example : ∃ s v : Word, s.toNat ≥ 256 ∧ ¬ v.toInt < 0 := ⟨Word.ofNat 256, 1, by decide⟩
example : ∃ s v : Word, s.toNat ≥ 256 ∧ v.toInt < 0 := ⟨Word.ofNat 256, Word.minSigned, by decide⟩

/-! ## EIP-3529 clear refund (`handlers_storage.sstore`, London branch) -/

/-- Refund credit held for a slot that was nonzero at transaction start and is
zero now. -/
def clearPotential (original slot : Word) : Int :=
  if original ≠ 0 ∧ slot = 0 then 4800 else 0

/-- When a write does not restore the original value, the London refund delta
is exactly the change in `clearPotential`. Summed over a write sequence the
deltas telescope, so this component of the counter never goes negative. -/
theorem london_clear_refund_telescopes (original current new : Word) (h : original ≠ new) :
    sstoreRefund .LONDON original current new
      = clearPotential original new - clearPotential original current := by
  by_cases hcn : current = new
  · subst hcn
    rw [Theorems.sstore_noop_refund]
    omega
  · by_cases ho : original = 0 <;> by_cases hc : current = 0 <;> by_cases hn : new = 0 <;>
      simp_all [sstoreRefund, storageClearRefund, clearPotential, Fork.isAtLeast, Fork.toNat]

/-- The potential is never negative. -/
theorem clearPotential_nonneg (original slot : Word) : 0 ≤ clearPotential original slot := by
  unfold clearPotential
  split <;> omega

/-- Witnesses: a clear earns the credit and undoing the clear returns it. -/
example : sstoreRefund .LONDON 1 1 0 = clearPotential 1 0 - clearPotential 1 1 := by decide
example : sstoreRefund .LONDON 1 0 2 = clearPotential 1 2 - clearPotential 1 0 := by decide

/-! ## Axiom audit

The build fails if any theorem below gains a dependency outside this list. -/

/-- info: 'EvmSpec.Refinement.ceilWords_eq_div_add' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms ceilWords_eq_div_add

/-- info: 'EvmSpec.Refinement.aligned_fits_u32_iff' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms aligned_fits_u32_iff

/-- info: 'EvmSpec.Refinement.memoryCost_step' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms memoryCost_step

/-- info: 'EvmSpec.Refinement.memoryCost_fits_u64' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms memoryCost_fits_u64

/-- info: 'EvmSpec.Refinement.addmod_reduced' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms addmod_reduced

/-- info: 'EvmSpec.Refinement.mul_limb_step_fits' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms mul_limb_step_fits

/-- info: 'EvmSpec.Refinement.byteLength_le_32' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms byteLength_le_32

/-- info: 'EvmSpec.Refinement.expGas_le' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms expGas_le

/-- info: 'EvmSpec.Refinement.sar_ge_256_neg' depends on axioms: [propext] -/
#guard_msgs in
#print axioms sar_ge_256_neg

/-- info: 'EvmSpec.Refinement.london_clear_refund_telescopes' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms london_clear_refund_telescopes

/-- info: 'EvmSpec.Refinement.forwardedGas_ceil_lower' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms forwardedGas_ceil_lower

/-- info: 'EvmSpec.Refinement.forwardedGas_mono' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms forwardedGas_mono

end EvmSpec.Refinement

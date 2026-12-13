/-!
  # The committed bit

  The payload this generic single-digest commitment commits to: a single
  bit. This is not the BitVM paper's hash-pair commitment.
-/

namespace BtcVerified.BitVM.BitCommitment

/-- The committed payload is a bit. -/
inductive Bit where
  | zero
  | one
  deriving DecidableEq, Repr

end BtcVerified.BitVM.BitCommitment

import BtcVerified.BitVM.BitCommitment.Bit
import BtcVerified.BitVM.BitCommitment.Opening
import BtcVerified.BitVM.BitCommitment.ValidOpening
import BtcVerified.BitVM.BitCommitment.Collision
import BtcVerified.BitVM.BitCommitment.Equivocation
/-!
  # Generic single-digest bit commitments

  This leaf models a conventional commitment that hashes a bit together
  with a nonce to one digest. An equivocation is two valid openings of
  that same digest to distinct bits, which is a collision in the bundled
  hash. Collision resistance of that hash therefore forbids equivocation
  and makes the commitments binding.

  That is not the bit-value commitment in section 3 of the
  [BitVM paper](https://bitvm.org/bitvm.pdf). The paper commits a pair
  `(H(s0), H(s1))`. Revealing `s0` opens zero against the first slot;
  revealing `s1` opens one against the second. The prover knows both
  preimages. Revealing both is punishment evidence, not a collision.
  Collision resistance of this leaf's `(bit, nonce) → Digest` function
  does not stop a BitVM prover from opening both bits of a hash-pair
  commitment. The pair model, the two slot checks, and the punishment
  mechanism are out of scope here.

  The hash function is intentionally abstract: the point is not to
  verify SHA-256 or any concrete compression function, but to state the
  protocol-level shape that any collision-resistant single-digest
  commitment hash must satisfy.

  The checked proof spine, one type per module:

  * `Bit` / `Opening` — the committed payload and what reveals it;
    distinct opened bits imply distinct openings;
  * `Collision` — two distinct openings with the same digest, and
    `CollisionResistance` ruling them out;
  * `ValidOpening` — an opening with its proof, and the `Binding` goal;
  * `Equivocation` — the binding spine: an equivocation of this
    single-digest scheme gives a collision, so collision resistance
    forbids that equivocation, and non-equivocation makes these
    commitments binding.

  Checked claims:

  * `openings_with_distinct_bits_are_distinct`: different opened bits
    imply different openings.
  * `commitment_verifies_against_original_opening`: the opening used to
    create a commitment verifies for that commitment.
  * `equivocation_refutes_collision_resistance`: an equivocation of this
    scheme is a collision witness.
  * `CollisionResistance.nonEquivocation`: collision resistance implies
    this scheme admits no equivocation.
  * `NonEquivocation.binding`: non-equivocation implies two valid
    openings of one digest reveal the same bit.
  * `CollisionResistance.binding`: collision resistance makes this
    single-digest commitment binding.

  This is deliberately tiny. It lives under `BitVM/` as vocabulary for
  later packets on the verification track; it does not claim to be the
  paper's hash-pair scheme. The track is on ice for now; this module is
  the umbrella over its split parts.
-/

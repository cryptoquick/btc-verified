# BtcVerified/BitVM

The BitVM verification track, independent of the serialization stack.
This leaf is a generic single-digest bit commitment, not the hash-pair
scheme in [section 3 of the BitVM paper](https://bitvm.org/bitvm.pdf)
(accessed: 2026-12-12).

## `BtcVerified.BitVM.BitCommitment`

A generic commitment hashes a bit together with a nonce to one digest.
An opening verifies when recomputing that digest matches the commitment.
Equivocation here is two valid openings of that same digest to distinct
bits, which is a collision in the bundled hash. Collision resistance of
that hash therefore implies binding.

The paper's bit-value commitment is a pair `(H(s0), H(s1))`. Revealing
`s0` opens zero against the first slot; revealing `s1` opens one against
the second. The prover knows both preimages. Revealing both is the
protocol's punishment evidence, not a hash collision. Collision
resistance of this leaf's `(bit, nonce) → Digest` function does not stop
a BitVM prover from opening both bits of a hash-pair commitment. This
leaf does not model that pair, the two slot checks, or the punishment
mechanism.

Checked claims:

- `openings_with_distinct_bits_are_distinct`: different opened bits
  imply different openings.
- `commitment_verifies_against_original_opening`: the opening used to
  create a commitment verifies for that commitment.
- `equivocation_refutes_collision_resistance`: an equivocation of this
  single-digest scheme is a collision witness, so it refutes collision
  resistance of the bundled hash.
- `CollisionResistance.nonEquivocation`: collision resistance of the
  bundled hash implies this scheme admits no equivocation.
- `NonEquivocation.binding`: if this scheme admits no equivocation, two
  valid openings of one digest reveal the same bit.
- `CollisionResistance.binding`: collision resistance of the bundled
  hash makes this single-digest commitment binding.

Why it matters: the leaf still supplies the vocabulary later BitVM
packets can reuse (openings, equivocation, collision resistance,
binding) without identifying those theorems with the paper's
incentive-based hash-pair binding.

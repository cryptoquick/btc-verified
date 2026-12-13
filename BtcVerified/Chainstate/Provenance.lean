/-!
  # Coin provenance

  Where an unspent output came from: the height of the block that created it,
  and whether that creating transaction is a coinbase.

  Both fields exist for guards that run at *spend* time, arbitrarily many
  blocks after creation. The spending transaction carries no trace of its
  inputs' origins, so the UTXO set must remember them: coinbase maturity
  needs the pair together (a coinbase output is spendable only once 100
  blocks deep), and BIP68 relative locktimes measure from the creation
  height. This mirrors the height/`fCoinBase` metadata Bitcoin Core keeps
  per coin in its chainstate.

  Classification is intrinsic. `Tx.Coinbase` holds when the transaction has
  exactly one input and that input's prevout is null — Core's
  [`IsCoinBase`](https://github.com/bitcoin/bitcoin/blob/fc6923cec5b440b611700f6629d8c6a61c6f11bd/src/primitives/transaction.h#L341-L344),
  not a function of block position. A coinbase-shaped transaction remains a
  coinbase even if placed second in a candidate block (invalid); placing an
  ordinary transaction first does not make its input shape coinbase.

  Placement is a separate valid-block check: the first transaction is the
  coinbase, and no later transaction is one. On a validated block those two
  notions agree, so a provenance flag populated from that position agrees
  with `Tx.Coinbase`. Core stamps `fCoinBase` from `tx.IsCoinBase()` in
  [`AddCoins`](https://github.com/bitcoin/bitcoin/blob/fc6923cec5b440b611700f6629d8c6a61c6f11bd/src/coins.cpp#L133-L140).

  The flag on `Provenance` is still supplied by the caller of the
  guard-free action. Passing it is an architectural choice of this layer,
  not a claim that classification cannot be computed from the transaction.
  An arbitrary Boolean passed to `UtxoSet.apply` is unconstrained; only a
  flag from a validated block is guaranteed to agree with `Tx.Coinbase`.

  `Provenance` is bookkeeping of the state layer, not a wire structure:
  nothing here serializes, so there is no `Codec`.
-/

namespace BtcVerified

/-- Where a coin came from: the height of the block that created it and
whether that creating transaction is a coinbase. Recorded at creation,
consumed by spend-time guards (coinbase maturity, BIP68 relative locktimes)
that the spending transaction alone cannot decide. -/
structure Provenance where
  /-- Height of the block the creating transaction is applied in. -/
  height : Nat
  /-- Whether the creating transaction is a coinbase. `Tx.Coinbase`
  classifies that from the input shape (one null-outpoint input). On a
  validated block this agrees with occupying the first position. The
  guard-free action takes the flag from the caller and does not infer it. -/
  coinbase : Bool
deriving DecidableEq

end BtcVerified

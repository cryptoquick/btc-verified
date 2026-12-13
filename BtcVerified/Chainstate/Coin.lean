import BtcVerified.Transaction.TxOut
import BtcVerified.Chainstate.Provenance
/-!
  # Coins: what the UTXO set stores

  A coin is an unspent transaction output together with its `Provenance` —
  the creation height and coinbase flag that spend-time guards need
  and the spending transaction cannot supply. This is Bitcoin Core's
  chainstate entry (`CTxOut` + `nHeight` + `fCoinBase`), with the two
  metadata fields bundled as one named concept.

  The `TxOut` is wire data; the provenance is not. A coin is therefore a
  state-layer object with no serialization — the codomain of the UTXO map,
  never a field on the wire.

  Coinbase classification is intrinsic: `Tx.Coinbase` holds of a
  transaction with exactly one null-outpoint input, matching Core's
  [`IsCoinBase`](https://github.com/bitcoin/bitcoin/blob/fc6923cec5b440b611700f6629d8c6a61c6f11bd/src/primitives/transaction.h#L341-L344).
  Placement is a valid-block check: the first transaction is the
  coinbase, and no later transaction is one. The flag on
  `Coin`/`Provenance` is caller-supplied, not inferred from position.
  On a validated block those two notions agree.
-/

namespace BtcVerified

/-- An unspent transaction output as the UTXO set stores it: the output
itself plus the provenance its spend-time guards will consult. -/
structure Coin where
  /-- The unspent output: amount and locking script. -/
  output : TxOut
  /-- Where the output came from: creation height and whether the
  creating transaction is a coinbase. `Tx.Coinbase` classifies that
  from the input shape (one null-outpoint input). Placement is a
  valid-block check. The flag is caller-supplied, not inferred from
  position. -/
  provenance : Provenance
deriving DecidableEq

end BtcVerified

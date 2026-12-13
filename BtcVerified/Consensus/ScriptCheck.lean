import BtcVerified.Transaction.Tx
import BtcVerified.Chainstate.Coin
/-!
  # The script-validity parameter

  The consensus layer does not execute scripts — tokenization and execution
  are a later layer — so the transaction rules take script validity as a
  parameter: a judgment that decides, for one input of a spending
  transaction, whether its unlocking data satisfies the spent output's
  script.

  The judgment sees all the coins the transaction spends (in input order),
  the index of the input under judgment, and the spending transaction. The
  coin list is that wide because Core's BIP341 path precomputes every spent
  output's amount and script ([`PrecomputedTransactionData::Init` in
  pinned Core `src/script/interpreter.cpp`](https://github.com/bitcoin/bitcoin/blob/fc6923cec5b440b611700f6629d8c6a61c6f11bd/src/script/interpreter.cpp#L1412-L1461)
  (accessed: 2026-12-12)), so a taproot-capable judgment needs them all.

  Ordinary script verification also needs spent-output data. Core's script
  verifier always evaluates the spent output's `scriptPubKey`
  ([`VerifyScript` in pinned Core `src/script/interpreter.cpp`](https://github.com/bitcoin/bitcoin/blob/fc6923cec5b440b611700f6629d8c6a61c6f11bd/src/script/interpreter.cpp#L2012-L2040)
  (accessed: 2026-12-12)). Core's signature-hash serializer stores
  `scriptCode` and writes it for the signed input
  ([`CTransactionSignatureSerializer` in pinned Core
  `src/script/interpreter.cpp`](https://github.com/bitcoin/bitcoin/blob/fc6923cec5b440b611700f6629d8c6a61c6f11bd/src/script/interpreter.cpp#L1263-L1322)
  (accessed: 2026-12-12)). For a bare legacy spend such as P2PKH, that
  script is the spent output's scriptPubKey after the applicable
  scriptCode transformations. P2SH uses the redeem script from the
  spending input for signature hashing, but verification still executes
  the spent locking script. Legacy hashing omits the spent amount; it
  does not omit the spent script.

  BIP143 still serializes `scriptCode` and additionally serializes the
  current input's amount ([`SignatureHash` witness-v0 branch in pinned
  Core `src/script/interpreter.cpp`](https://github.com/bitcoin/bitcoin/blob/fc6923cec5b440b611700f6629d8c6a61c6f11bd/src/script/interpreter.cpp#L1633-L1670)
  (accessed: 2026-12-12)). Ordinary legacy and BIP143 script judgments
  therefore inspect the spent coin: the script, and for BIP143 also the
  amount. `ofPerInput` widens those per-input coin reads. `ofCoinFree`
  widens only coin-independent predicates — test oracles and similar
  judgments that never inspect a spent coin. It is not a model of
  ordinary script verification: `ofCoinFree f coins i tx` is `f i tx`,
  so it cannot distinguish two coin lists that differ only in the spent
  script. A future concrete verifier must not go through `ofCoinFree`
  unless the predicate is independently coin-independent or the script
  context is supplied some other way.

  Narrower judgments are stated at their natural scope and embedded here
  by the widening combinators, with the `Tx` argument last so widening is
  argument-prepending, never reshuffling.

  This module ships the type and the combinators only; no formal script
  judgment exists yet. A zipper or other focus-by-construction interface is
  therefore deliberately deferred until the script model can determine the
  interface it actually needs. For the present indexed parameter,
  `Tx.spentCoins_aligned` proves that the coin at each checked index is the
  lookup of the corresponding input's outpoint.
-/

namespace BtcVerified

/-- Judge one input's unlocking data: given all coins the transaction spends
(in input order), the index of the input under judgment, and the spending
transaction, decide whether that input satisfies the script of the output it
spends. -/
abbrev ScriptCheck := List Coin → Nat → Tx → Bool

/-- Widen a coin-independent judgment (a test oracle, or any predicate
that never inspects spent coins) by prepending the dropped coin-list
argument. Ordinary legacy and BIP143 script checks are not
coin-independent: they need the spent script, and BIP143 also needs the
spent amount. -/
def ScriptCheck.ofCoinFree (f : Nat → Tx → Bool) : ScriptCheck :=
  fun _ => f

/-- Widen a judgment that reads only its own input's coin by selecting coin
`i` from the list; an input whose coin is missing fails the judgment.
Ordinary legacy script checks need that coin's script; BIP143 needs the
script and the amount ([`SignatureHash` in pinned Core
`src/script/interpreter.cpp`](https://github.com/bitcoin/bitcoin/blob/fc6923cec5b440b611700f6629d8c6a61c6f11bd/src/script/interpreter.cpp#L1633-L1670)
(accessed: 2026-12-12)). -/
def ScriptCheck.ofPerInput (f : Coin → Nat → Tx → Bool) : ScriptCheck :=
  fun coins i tx => ((coins[i]?).map fun coin => f coin i tx).getD false

end BtcVerified

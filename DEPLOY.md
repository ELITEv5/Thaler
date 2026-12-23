# Deploying Thaler

This is the runbook. It exists because the deployment has steps that cannot be
undone and a founding price that is taken from the block the deploy lands in.
Read the whole thing before the first command.

Nothing here is a recommendation to deploy. It is what to do *if* that decision
has been made, and the decision itself is addressed in the README under
*"What you are trusting"*.

---

## 0. What cannot be undone

Know these before anything else, because no step below recovers them.

- **There is no pause.** No function in `src/` pauses minting, borrowing,
  liquidation or redemption. A defect found after launch is lived with, not
  switched off. The only lever is `lowerDebtCeiling()`, and only while the
  ceiling window is open.
- **The token's vault pointer is permanent from the first mint.** Not
  timelocked — forbidden. Repointing would revoke the old vault's permission to
  burn, and burning is how a borrower repays, so every open position would be
  trapped. Judge the vault *before anyone borrows*.
- **`MAX_DEBT_CEILING` and `SAFE_CAPACITY_MULTIPLIER` are immutable.** Fixed in
  the constructor, unreachable afterwards by anyone, including a stolen key.
- **The oracle's founding price is the spot median of the deploy block.** The
  constructor calls `_spotMedian()` and, if it is non-zero, sets `lastPrice`
  and marks the oracle bootstrapped. Deploying into a manipulated spot bakes
  that number in as the starting point of the staircase. See step 3.
- **`setSortedVaults` is accepted once.** A wrong address there is a redeploy.

## 1. Pre-flight

Run all of it. Every line must pass; a failure here is a stop, not a note.

```sh
cd ~/Thaler

# Shanghai, never cancun — PulseChain does not support MCOPY.
grep evm_version foundry.toml

# Full suite.
forge test

# Against live PulseChain, not a fixture.
forge test --match-contract ForkPulseChain \
  --fork-url https://pulsechain-rpc.publicnode.com

# Under the 24,576-byte limit, with the headroom printed.
forge build --sizes
```

> **Do not run `forge fmt` over this repository.** On forge 1.7.1 it is unsafe
> here, demonstrably: given
> `for (uint256 j; j < 5; j++) pairs[j].sync(); // pools keep trading`
> it emits
> `for (uint256 j; // pools keep trading j < 5; j++) {`
> — the loop condition swallowed into the comment. That instance broke
> compilation loudly, but the failure mode is a formatter relocating a comment
> across code, which will not always be loud. It is also not idempotent: its
> own `--check` rejects the `try/catch` indentation it produces.
>
> `forge fmt --check` therefore reports a backlog on files that are correct,
> and is **not** a pre-flight gate. Format a file you have edited, by name, and
> read the resulting diff.


Then the dry run — **no `--broadcast`**, but otherwise the SAME signer
arguments you will broadcast with. A simulation run without them proves the
script works; it does not prove it works *for your key at your nonce*, which is
what the predicted addresses in section 4 depend on:

```sh
forge script script/DeployThaler.s.sol:DeployThaler \
  --rpc-url https://pulsechain-rpc.publicnode.com \
  --ledger \
  --sender 0x<your deployer address>
```

It must end in `SIMULATION COMPLETE`. Read its console output and check every
printed number against section 2 before continuing.

## 2. The parameters, and which of them are forever

Set in `script/DeployThaler.s.sol`. Confirm each one deliberately — not by
noticing it is unchanged.

| Parameter | Value | Changeable after deploy? |
|---|---|---|
| `INITIAL_DEBT_CEILING` | 50,000e18 | Yes, within the 365-day ceiling window |
| `MAX_DEBT_CEILING` | 100,000,000e18 | **No. Immutable.** Bounds only how high `debtCeiling` can be raised, not `effectiveDebtCeiling`. A key-containment bound, not a risk bound — see the long note in the script. |
| `SAFE_CAPACITY_MULTIPLIER` | 5 | **No. Immutable.** |
| The five PulseX pair addresses | see source | **No. Immutable.** |
| `WPLS` | `0xA1077a…` | **No. Immutable.** |

Everything else — ratios, cooldowns, interest, the reserve cut, the oracle's
step period — is a `constant` in `src/` and is fixed by the bytecode.

**The debt ceiling is not a risk bound.** It caps how much THLR can be
*created*. `depositPLS` and `depositWPLS` check only `MIN_ACTION_AMOUNT`, and
Stability Pool deposits are uncapped, so collateral and pool deposits are
unbounded at any ceiling. Anyone sizing launch risk from the 50,000 figure is
sizing the wrong number.

### The two windows are different lengths

- **Ceiling window — `CEILING_WINDOW`, 365 days from deploy.** The deployer may
  adjust `debtCeiling` up to `MAX_DEBT_CEILING`. A raise is proposed, waits
  `CEILING_RAISE_DELAY` (7 days), and must execute inside
  `CEILING_EXECUTION_WINDOW` (7 days) or be re-proposed. Lowering is immediate.
  **Both directions end together** at `ceilingFrozen()`; whatever the ceiling
  holds then is frozen for ever, and it can no longer be lowered either.
- **Relink window — `BOOTSTRAP_WINDOW`, 90 days from the first link.** The
  deployer may repoint the token's and oracle's vault pointer. Starts at the
  `linkVault` calls, not at the constructors. The oracle's pointer moves freely
  until it has served a price and under a 7-day timelock after; the token's is
  permanent from the first mint.

Both expire on their own. `sealDebtCeiling()` and `seal()` end them early and
cannot be reversed.

## 3. Immediately before broadcast: check the founding price

The constructor takes the spot median of its own block as `lastPrice`. The
check is a fork run, which computes the median independently and requires the
oracle to return exactly it:

```sh
forge test --match-contract ForkPulseChain \
  --fork-url https://pulsechain-rpc.publicnode.com -vv
```

`test_BootstrapPriceMatchesAnIndependentReadOfTheSameReserves` must pass and
its two logged numbers must be identical.
`test_ReportDivergenceFromTheQuantisedReferenceOracle` prints the gap against
the live oracle this one was ported from, which truncates 6-decimal pools to
whole multiples of `$0.000001`. Expect a gap of roughly 19% of Thaler's price
(equivalently ~24% of the reference's) while PLS sits off a `$0.000001`
boundary, and expect it to vanish legitimately when PLS lands on one. The
figure is diagnostic — the check that matters is the equality assertion in the
test above, which compares against a median computed from the reserves rather
than against another implementation.

Then confirm the spot median is not diverging from the TWAP, and that enough
pools qualify:

```sh
# Against the EXISTING deployed oracle if there is one, or by reading the
# pairs directly. What matters is the comparison, not the tool.
cast call <pair> "getReserves()(uint112,uint112,uint32)" \
  --rpc-url https://pulsechain-rpc.publicnode.com
```

Last measured on PulseChain: **4 pools qualifying** against
`MIN_VALID_POOLS = 3` — a one-pool margin — and a depth-derived cap of
**≈ 4,299,324**. Re-measure; do not reuse that number.

**Abort if** fewer than 4 pools qualify, or the spot median sits materially
off the TWAP. There is no urgency that justifies founding the staircase on a
bad price.

## 4. The key, which the runbook used to skip

The deploying key is not a bystander. For 90 days from the first link it can
repoint the token's and the oracle's vault pointer, and for 365 days it can
adjust `debtCeiling` up to `MAX_DEBT_CEILING`. That is a year of live authority
over a contract holding other people's collateral.

**Sign from hardware.** A keystore file protected by a passphrase is adequate
for a throwaway testnet key and is not adequate for this one:

```sh
forge script script/DeployThaler.s.sol:DeployThaler \
  --rpc-url https://pulsechain-rpc.publicnode.com \
  --ledger \
  --sender 0x<your deployer address>
```

(`--trezor` in place of `--ledger` if that is the device.)

**`--sender` is not optional, and `--ledger` is not a sender.** A hardware
wallet exposes many derived addresses and forge will pick one for you if you
do not name it. A different derived address is a different `CREATE` input, so
it deploys to different contracts than the ones you pre-computed. Only pass
`--ledger` if the address in `--sender` genuinely lives on that Ledger.

A keystore account, if hardware is genuinely unavailable — `--account <name>`
prompts for the passphrase interactively, so the secret never reaches a shell
history, an environment variable or a file in this repository:

```sh
cast wallet address --account <name>          # confirm which address it is
forge script ... --account <name> --sender <that address> --broadcast
```

**Never `--private-key`, and never a key in `.env`.** A raw key on the command
line lands in shell history and in the process table. `.gitignore` covers
`.env` and the abort conditions below check it, but the sound position is that
the file should not exist.

### A browser wallet (MetaMask, Rabby), and how to rehearse it

forge 1.7.1 can sign through a browser extension. It starts a local server,
opens a page, and you connect the wallet to it:

```sh
forge script script/DeployThaler.s.sol:DeployThaler \
  --rpc-url https://pulsechain-rpc.publicnode.com \
  --browser \
  --sender 0x<your deployer address>
```

This keeps the key in the wallet, which is its whole advantage over a
keystore. **forge warns about it on every run** — "Browser wallet is still in
early development. Use with caution!" — and that warning lands harder here
than it would elsewhere, because this deployment is eight sequential
transactions whose addresses depend on an uninterrupted nonce sequence. A
signer that drops out on transaction five does not fail cleanly. It leaves
contracts deployed and unlinked, and the remedy is starting over at new
addresses.

> **Measured, 2026-12-22, forge 1.7.1 with Rabby on PulseChain mainnet: it
> stalled.** `RehearseSigner` asks for three signatures. Rabby prompted once,
> the first transaction landed, and the remaining two were never delivered to
> forge — they sat unsigned in the extension while forge slept on
> `127.0.0.1:9545` for six minutes with the sender's pending nonce equal to
> its latest. Approving them in Rabby did not release it. The run had to be
> killed.
>
> **So do not deploy through `--browser`.** The failure is not theoretical and
> it occurred at three transactions, not eight. Rehearse again before trusting
> any change to this conclusion; the cost of learning it was about a tenth of
> a cent, against the address-shifting restart it prevented.

If the browser wallet merely *holds* a hardware account — Rabby and MetaMask
both can — use `--ledger`/`--trezor` against that address instead and skip all
of this. Check the account's source in the wallet's own address list first.

Otherwise, rehearse the signer before trusting it with the deployment:

```sh
forge script script/RehearseSigner.s.sol:RehearseSigner \
  --rpc-url https://pulsechain-rpc.publicnode.com \
  --browser \
  --sender 0x<a DIFFERENT wallet> \
  --broadcast
```

Three sequential 1-wei self-sends through the same `vm.startBroadcast()` path
the deployment uses, so it tests forge's broadcast sequencing and the wallet's
repeated-confirm behaviour rather than a single handshake. It costs the gas for
three transfers.

**Rehearse from a different wallet.** Every address you compute under *Know
your addresses before you broadcast* below holds only while the deploy key is
at nonce 0, and the rehearsal spends three nonces. `RehearseSigner` refuses any sender with no transaction history
for exactly this reason — a wallet at nonce 0 might be the deploy wallet — so
if it reverts with that message from the address you meant to rehearse with,
send one ordinary transaction from it first.

There is no testnet rehearsal of `DeployThaler` itself: the oracle constructor
requires three PulseX pools clearing `MIN_RESERVE_USD` of real depth, and those
exist only on mainnet. The signer is the only part that can be rehearsed.

### Use two wallets, and fund them differently

**The deploying key should deploy and then seal. Nothing else.** It needs no
special position in the protocol, because it has none: there are exactly seven
deployer-gated functions —

| contract | deployer-only |
|---|---|
| `Thaler` and `ThalerOracle` (via `VaultLinked`) | `linkVault`, `proposeVault`, `cancelVaultChange`, `seal` |
| `ThalerVault` | `lowerDebtCeiling`, `proposeDebtCeilingRaise`, `sealDebtCeiling` |

— and **every user path is permissionless.** Seventeen vault entry points take
no caller check at all: deposit, mint, repay, withdraw, close, Stability Pool
in and out, redeem, both liquidation paths, `clearAuctionClock`,
`releaseExcessReserve`, `sweepSurplusToPool`. So is `poke()`. So is
`executeDebtCeilingRaise`, deliberately — the timelock is the protection and
whoever pays the gas changes nothing the deployer did not already commit to in
public.

**Which means step 8 does not need the deploying key, and should not use it.**
Exercise the protocol from an ordinary wallet, exactly as a user will. Fund
accordingly:

| wallet | needs | why |
|---|---|---|
| **deployer** | ~20,000,000 gas | 19,968,126 for the deployment plus three sealing transactions. Quote it in GAS, not PLS: PulseChain's gas price swings, and the same deployment cost 52,700 PLS and 21,800 PLS on the same day. Check `cast gas-price` and multiply. That is all this key ever has to pay for. |
| **a test wallet** | ~1,600,000 PLS | the collateral for step 8. At $0.000005/PLS that is ~$8, of which $7.50 comes back when the vault closes. |

The collateral is a LOCK-UP, not a cost, and an earlier version of this table
said otherwise. `MIN_DEBT` is 5 THLR, so the smallest vault the contract will
open needs $7.50 of collateral at 150% — but `closeVault` returns it, and the
only money actually spent is gas (~1.2M gas for a full open-to-close lifecycle)
plus 1% annualised interest on 5 THLR for however long it is open, which over
half an hour is three ten-thousandths of a cent.

A position at exactly 150% is **not** immediately liquidatable, as this file
previously claimed: `LIQUIDATION_RATIO` is 110, so it takes a 26.7% fall to put
a 150% vault within reach — at constant debt, and measured in the ORACLE's
conservative price, not spot. Both qualifiers matter. Debt grows with interest,
so the distance shrinks on its own over a long hold; and the staircase means
the oracle reaches a new low later than the market does, which cuts both ways. That error is what justified the old
"a real test wants 300%" figure. 150% with a little margin is enough for a
short test; go higher only if you intend to leave the vault open unattended.

**A deployer key funded with twenty times the deploy gas can still be unable to
open a single vault** — 1,000,000 PLS is 46x the deploy gas and still $2.50
short of `MIN_DEBT` at 150%. Keeping the collateral in a separate wallet removes that confusion
entirely, and keeps the key that holds a year of authority doing the minimum.

Fund before the deploy, not after — a deployment that runs out of gas partway
leaves contracts deployed and unlinked, which means starting over at new
addresses.

### Making "deploy only" true in the code

Holding the key back is a policy. `seal()` makes it a property. Three
transactions end every deployer power permanently:

```sh
cast send $THALER "seal()"            # token pointer, frozen for ever
cast send $ORACLE "seal()"            # oracle pointer, frozen for ever
cast send $VAULT  "sealDebtCeiling()" # ceiling frozen at its current value
```

**Order matters and the mistake is irreversible.** Sealing removes the ability
to repoint a wrong vault, so it comes AFTER step 8, not before. Seal early and
a deployment error is permanent; never seal and users are trusting restraint
rather than code until the windows expire on their own.

### Know your addresses before you broadcast

Contract addresses are `CREATE(deployer, nonce)`, so they are determined by the
key's nonce and computable in advance:

```sh
for n in 0 1 2 3 7; do cast compute-address <deployer> --nonce $n; done
```

Nonces 0–3 are Thaler, ThalerOracle, ThalerVault and ThalerSortedVaults;
4, 5 and 6 are the `setSortedVaults` and two `linkVault` calls; 7 is
ThalerLens. **The prediction holds only while the nonce is what you assumed, so
fund the key inbound and send nothing out of it before the broadcast.** Keep
the list — step 5 checks the console output against it.

## 5. Broadcast

```sh
forge script script/DeployThaler.s.sol:DeployThaler \
  --rpc-url https://pulsechain-rpc.publicnode.com \
  --ledger \
  --sender 0x<your deployer address> \
  --broadcast
```

Identical to the section 1 dry run but for `--broadcast`. If you changed a
signer argument between the two, the simulation you read no longer describes
the transaction you are sending.

**Do not pass `--verify`.** It fails inside forge, not here: forge 1.7.1
re-encodes the constructor arguments and drops a leading zero byte, handing the
verifier 223 bytes where `cast abi-encode` produces 224. The deployment is
unaffected. Verify separately in step 7.

Record all five addresses from the console output, and check them against the
addresses you computed in step 4. A mismatch means the nonce was not what you
expected when the script ran — something else sent from that key first — and
the deployment is at addresses nobody pre-verified.

## 6. Verify the wiring before telling anyone

```sh
R=https://pulsechain-rpc.publicnode.com
cast call $THALER "vault()(address)"        --rpc-url $R   # == vault
cast call $ORACLE "vault()(address)"        --rpc-url $R   # == vault
cast call $VAULT  "sortedVaults()(address)" --rpc-url $R   # == sorted
cast call $THALER "totalSupply()(uint256)"  --rpc-url $R   # == 0, nothing minted
cast call $ORACLE "lastPrice()(uint256)"    --rpc-url $R   # sane
cast call $VAULT  "effectiveDebtCeiling()(uint256)" --rpc-url $R
```

`lastPokeTime` is set at construction, so the first `poke()` is not accepted
until `MIN_POKE_INTERVAL` (30 minutes) has passed.

## 7. Verify source on Blockscout

Each contract separately, with explicit constructor arguments:

```sh
forge verify-contract <address> src/ThalerOracle.sol:ThalerOracle \
  --verifier blockscout \
  --verifier-url https://api.scan.pulsechain.com/api \
  --constructor-args $(cast abi-encode "constructor(address,address,address,address,address,address,uint256)" \
    0xE56043671df55dE5CDf8459710433C10324DE0aE \
    0x146E1f1e060e5b5016Db0D118D2C5a11A240ae32 \
    0x6753560538ECa67617A9Ce605178F788bE7E524E \
    0x8eBe62D5e9D26b637673d91f56900233d6A4910d \
    0x322Df7921F28F1146Cdf62aFdaC0D6bC0Ab80711 \
    0xA1077a294dDE1B09bB078844df40758a5D0f9a27 \
    5)
```

Unverified source is not acceptable for a contract asking strangers for
collateral.

## 8. Judge the vault, then seal

The window exists to be used, not waited out.

1. Exercise every borrower path with your own money, on the live deployment,
   before inviting anyone: deposit, mint, repay, withdraw, close. **From the
   test wallet, not the deploying key** — every one of these is permissionless,
   so using the deployer proves less than using an ordinary address, and risks
   reading a result as working when it only worked for you.

   **Closing needs a SECOND THLR holder, and this is not optional.** A
   borrower owes interest, and the THLR to pay it is minted to Stability Pool
   depositors and the reserve — never to the borrower's own wallet.
   `closeVault` realises interest first and then burns the debt from your
   balance, so the final call is always short by exactly what it just
   realised. Measured on a mainnet fork: sweeping the buffer, repeated pool
   withdrawals, re-depositing to catch the buffer, and withdrawing plus
   closing in a single block all failed, by 1.07e-06 THLR.

   That is ordinary CDP economics — borrow 100, owe 101, buy the extra 1 —
   and not a fault. It only bites because the first borrower is the only THLR
   holder alive. **So open a second vault from another wallet, send a
   fraction across, and close the first.** Confirmed on mainnet 2026-12-23:
   vault one closed cleanly after receiving 0.1 THLR from vault two, with all
   2,000,000 PLS of collateral returned.

   **The last borrower can never close, and this is now measured rather than
   predicted.** Closing the first vault made the second one last, and its
   owner then held *every THLR in existence* — 6,000,000,171,232,394,013
   wei, exactly `totalSupply()` — against a debt 285,387,323,341 wei larger.
   Holding the entire money supply is not enough, because `closeVault` mints
   the final slice of interest to the pool or the buffer on its way past, and
   never to the wallet it then debits.

   So a deployment's last open vault stays open. Its owner can repay toward
   `MIN_DEBT` and withdraw collateral down to 150%, recovering most of it —
   on these numbers, 899,085 of 2,405,184 PLS — and the remainder stays
   locked against a debt that cannot be cleared until somebody else holds
   THLR to sell them.

   None of this harms anyone: the position stays healthy, liquidation is
   permissionless, and the collateral above 150% is always withdrawable. But
   it means **"I can get my money out" is only true while another borrower
   exists**, and anyone told otherwise has been misled.
2. Exercise the Stability Pool: deposit, accrue, claim, withdraw. Same wallet.
3. Poke the oracle across several step periods and watch the staircase move.
4. Only then publish the addresses.

`seal()` on the token and oracle, and `sealDebtCeiling()` on the vault, each
end a power permanently and early. Sealing is the only way a long window
becomes a short and *enforceable* commitment — nobody can compel it, so until
it happens users are trusting the key's restraint rather than the code's.

### Stage the seals. They are not one decision.

Do the two pointer seals early and leave the ceiling seal for later. The two
powers are not comparable in what their loss costs you or what their abuse
costs users:

| unsealed power | timelock | worst case |
|---|---|---|
| vault pointer (`proposeVault`) | 7 days, then a 7-day execution window | the token and oracle point at an attacker's vault. **Catastrophic** |
| ceiling raise (`proposeDebtCeilingRaise`) | 7 days | more THLR creatable, bounded by `MAX_DEBT_CEILING` and still by the oracle's depth cap |

So `seal()` on the token and oracle removes the only outcome that ends the
protocol, and costs you nothing you would ever legitimately use once the vault
is judged correct. Do it as soon as step 8 passes.

`sealDebtCeiling()` is the opposite trade, because **`lowerDebtCeiling` is
immediate, deployer-only, and the only brake that exists** — there is no pause
function anywhere in `src/`. Sealing the ceiling surrenders that brake to buy
a credibility gain over a power that is already timelocked and capped. Keep it
until you have a reason, and let the 365-day window end it if nothing happens.

This matters most if the deploying key is a browser-extension or keystore key
rather than hardware. You cannot make such a key stronger after the fact, but
staging the seals this way collapses the window in which stealing it would be
catastrophic from ninety days to however long step 8 takes, while keeping the
one lever that lets you respond to anything else.

## 9. Day one is not done

These are operational, and none of them is solved by the contract:

- **Poking.** Permissionless, 30-minute cooldown, and no keeper ships with
  this — deliberately. A sparse caller defers movement, it does not destroy
  it: a call applies up to `MAX_CATCHUP_STEPS` matured periods and advances
  `lastStepTime` only by what it used. Minting and collateral withdrawal
  advance the oracle too, and a liquidator is paid to walk the staircase down
  to their position. But `getLiquidationPrice()` is `view`, so spot-mode
  liquidation reads whatever the last poke left. Put `poke()` in the UI with
  the price age beside it. If that proves insufficient, pay for pokes from a
  **separate** contract — `poke()` needs no rights, so an incentive wrapper
  can never endanger the price.
- **Liquidator turnout.** Untested with real money. Nothing compels anyone.
- **Stability Pool depth.** May stay at zero. Liquidation then falls to the
  other paths, which are slower.
- **Oracle margin.** Four qualifying pools against a minimum of three.
- **Uncovered loss.** The policy races rather than allocates; see the README.

## Abort conditions

Stop and do not broadcast if any of these is true:

- Any pre-flight command fails (`forge fmt --check` excepted — see step 1).
- The dry run does not reach `SIMULATION COMPLETE`.
- Fewer than 4 pools qualify, or the spot median diverges from the TWAP.
- Any printed parameter differs from section 2.
- `REVIEW.md`, `REVIEW_TASKS.md` or `.env` would reach a public remote.

After broadcast there is no abort. There is only step 8.

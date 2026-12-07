# AevumGuard — AI Agentic `tUSD8` Payment Guard & Programmable Milestone Escrow

Built for **Aevum Builder Challenge #1** on **QDay Aevum Testnet** (`Chain ID: 44005`) using the live **`tUSD8`** stablecoin (`0x456569838f1d43009A91ebA4263147Afd7233483`, `6` decimals).

- **Live Web App (GitHub Pages):** https://wwwaang3.github.io/aevum-guard-qday/
- **Repository:** https://github.com/wwwaang3/aevum-guard-qday
- **Protocol Fee:** `$0` (zero protocol fees, zero idle custody on direct agent payments)

---

## Why AevumGuard?

Autonomous AI agents executing stablecoin payments face four acute risks if handed raw private keys or unlimited ERC-20 allowances:

1. **Unbounded Drain Risk:** One prompt-injection or bug can drain an entire `tUSD8` wallet in a single transaction.
2. **Fixed-Window Boundary Burst Attacks:** Naive 24-hour resetting daily limits let an agent spend `dailyLimit` at `23:59` and another `dailyLimit` at `00:01` (`2x` spend in 2 minutes).
3. **Invoice Replay & Stale Mempool Execution:** Retried agent HTTP/402 jobs can double-pay an invoice or settle weeks after an offer expired.
4. **No Conditional Vendor Settlement:** Agent-to-merchant or human-vendor jobs need milestone payouts, dispute pauses, arbiter splits, and guaranteed timeout refunds.

**AevumGuard** enforces deterministic on-chain guardrails directly between user treasuries (`owner`), authorized AI `agent` wallets, `merchant` allowlists, and `arbiter` resolvers on QDay Aevum.

---

## Architecture

```
+-------------------------------------------------------------------------+
|                    User / Treasury Wallet (owner)                       |
|  Holds tUSD8 non-custodially · approves AevumGuard · sets AgentPolicy   |
+-----------------------------------+-------------------------------------+
                                    |
        +---------------------------+---------------------------+
        | Direct Guarded Payments                               | Programmable Escrow
        v                                                       v
+----------------------------------------+      +----------------------------------------+
|         AevumGuard Policy Gate         |      |      Programmable Milestone Escrow     |
|  • maxPerTx & dailyLimit               |      |  • createEscrow (owner or agent-gated) |
|  • RollingWindowLib (24 hourly buckets)|      |  • releaseMilestone (per-index safe)   |
|  • Explicit merchantAllowlist + nonce  |      |  • disputeEscrow (locks Active state)  |
|  • freezeAgent / revokeAgent / pause   |      |  • resolveDispute (0..10000 bps split) |
|  • invoiceId replay + validAfter/Before|      |  • refundAfterTimeout (+7d grace)      |
+-------------------+--------------------+      +-------------------+--------------------+
                    |                                               |
       safeTransferFrom(owner -> merchant)             Escrow balance locked ONLY per
       (Zero idle custody in AevumGuard)               active/disputed escrowId
                    |                                               |
                    v                                               v
+-------------------------------------------------------------------------+
|   QDay Aevum Testnet Live tUSD8 (0x456569838f1d43009A91ebA4263147Afd7233483) |
+-------------------------------------------------------------------------+
```

---

## Repository Layout

```text
aevum-guard-qday/
├── contracts/
│   ├── foundry.toml
│   ├── src/
│   │   ├── AevumGuard.sol                  # Core payment guard & milestone escrow
│   │   ├── interfaces/IAevumGuard.sol      # Structs, enums, events, custom errors
│   │   └── libraries/RollingWindowLib.sol  # 24-bucket O(1)-gas sliding spend tracker
│   ├── script/
│   │   └── DeployAevumGuard.s.sol          # Foundry deployment script targeting tUSD8
│   └── test/
│       ├── mocks/MocktUSD8.sol             # 6-decimal & reentrancy-callback mocks
│       ├── AevumGuard.t.sol                # 18 unit + fuzz + reentrancy tests
│       ├── AevumGuardInvariant.t.sol       # Stateful invariant suite (64 runs / 2048 calls)
│       └── AevumGuardFork.t.sol            # Read-only QDay Testnet live tUSD8 fork tests
├── docs/                                   # Zero-mock static web app (GitHub Pages)
│   ├── index.html
│   ├── styles.css
│   ├── evm.js                              # Zero-dep Keccak-256 + Solidity ABI codec + RPC
│   ├── app.js                              # Live QDay telemetry, MetaMask, simulators
│   └── aevum-guard-abi.json                # Compiled AevumGuard ABI (76 entries)
├── README.md
└── SUBMISSION_PACK.md
```

---

## Smart Contract Highlights (`contracts/src/`)

- **Non-Custodial Direct & Batch Settlement (`executePayment`, `executeBatchPayments`):**
  Pulls `tUSD8` directly from `owner` to `merchant` via `SafeERC20.safeTransferFrom` only when every policy constraint passes; zero idle funds rest inside `AevumGuard`.
- **24-Bucket Sliding Window (`RollingWindowLib.sol`):**
  Tracks 24 hourly buckets `(uint64 hourIndex, uint192 amount)` in constant O(1) bounded gas (1 SSTORE per payment, zero dynamic loops). Eliminates fixed-window boundary burst attacks (`H0 + H23 -> H24` retains `H23`).
- **O(1) Policy Nonce Invalidation on Revocation (`revokeAgent`):**
  Incrementing `_policyNonces[owner][agent]` upon `revokeAgent` instantly invalidates all previously allowlisted merchants while preserving rolling 24h spend history if the same agent address is later re-onboarded.
- **Deterministic Invoice Replay & Bounded Validity (`computeInvoiceId`, `usedInvoices`):**
  Domain-separated `keccak256(abi.encode(block.chainid, address(this), owner, agent, merchant, amount, validAfter, validBefore, salt))` plus mandatory `validBefore` deadlines.
- **Programmable Milestone Escrow (`createEscrow`, `releaseMilestone`, `disputeEscrow`, `resolveDispute`, `refundAfterTimeout`):**
  Supports multi-milestone payouts, agent-initiated escrows (subject to the agent's policy & rolling 24h limit), arbiter BPS splits (`0..10_000`), and timeout refunds (with a `7 days` dispute grace period when an arbiter is set).
- **Security Controls:** OpenZeppelin `ReentrancyGuard`, `SafeERC20`, custom errors, `evm_version = "paris"` for broad EVM compatibility (`15,523` B runtime size).

---

## Verification & Test Results

Run all local unit, fuzz, invariant, and live QDay fork tests from `contracts/`:

```bash
cd contracts
~/.foundry/bin/forge test -vv
```

Observed results (`0` failed, `0` skipped):
- **`AevumGuardTest`**: `18/18` passed (unit tests, boundary-burst test, reentrancy callback block, `256`-run fuzz tests for rolling 24h limits and dispute split conservation).
- **`AevumGuardInvariantTest`**: `1/1` passed (`64` runs, `2,048` calls, `0` reverts) proving:
  - `invariant_ConservationOfEscrowedFunds`: `tUSD8.balanceOf(guard) == guard.totalEscrowedBalance()`
  - `invariant_TotalTokenSupplyConserved`: exact conservation across owners, merchants, and guard
  - `invariant_Rolling24hNeverExceedsActiveDailyLimit`: active spend enforcement
- **`AevumGuardForkTest`** (`--fork-url https://rpc-test.qday.info`): `3/3` passed verifying live `tUSD8` (`0x456569838f1d43009A91ebA4263147Afd7233483`, `symbol() == "tUSD8"`, `decimals() == 6`, `totalSupply() > 0`), guarded batch settlement, and milestone escrow + dispute resolution on forked Chain ID `44005`.

---

## Deploy to QDay Aevum Testnet (Single Command)

1. Fund your deployer wallet with `tQDAY` gas tokens from the official faucet: https://faucet.qday.info
2. Run Foundry deployment (never commit private keys; pass via interactive keystore or `--private-key` in your shell):

```bash
cd contracts
~/.foundry/bin/forge script script/DeployAevumGuard.s.sol:DeployAevumGuard \
  --rpc-url https://rpc-test.qday.info \
  --broadcast \
  --private-key "$DEPLOYER_PRIVATE_KEY"
```

3. Paste the resulting `AevumGuard` contract address into the **Deployed AevumGuard Target** box on the [live web dashboard](https://wwwaang3.github.io/aevum-guard-qday/) to inspect live contract state and submit MetaMask transactions on QDay Testnet.

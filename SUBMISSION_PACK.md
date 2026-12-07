# AevumGuard — DoraHacks Submission Pack (Aevum Builder Challenge #1)

Use this pack to submit **AevumGuard** on DoraHacks (`https://dorahacks.io/hackathon/aevum-builder-challenge-1`) before **2026-12-11 08:00 UTC (`12/11 16:00 CST`)**.

---

## 1. DoraHacks Submission Fields (Copy-Paste Ready)

- **Project Name:** `AevumGuard`
- **Tagline (Short Description):**
  `Non-custodial AI agent tUSD8 payment guard (24h sliding window, allowlists, replay protection, kill switches) & programmable milestone escrow on QDay Aevum.`
- **Category / Track:** `Aevum Builder Challenge #1 — Stablecoin Payments & Agentic Infrastructure (tUSD8)`
- **Target Network:** `QDay Aevum Testnet (Chain ID: 44005)`
- **Guarded Token:** `tUSD8` (`0x456569838f1d43009A91ebA4263147Afd7233483`, `6` decimals)
- **GitHub Repository URL:** `https://github.com/wwwaang3/aevum-guard-qday`
- **Live Demo URL (GitHub Pages):** `https://wwwaang3.github.io/aevum-guard-qday/`
- **Protocol Fee:** `$0`

### Detailed Description (Copy-Paste)
> **Problem:** As autonomous AI agents execute on-chain commerce with `tUSD8` on QDay Aevum, giving an agent unrestricted wallet access or a standard unlimited ERC-20 approval creates severe risk: a single hallucination, prompt injection, or retried API task can drain user funds, exploit fixed-window daily limit resets at midnight boundaries, or replay old payment invoices. Meanwhile, agent-to-vendor services lack enforceable milestone escrows with dispute resolution and timeout recovery.
>
> **Solution:** **AevumGuard** is a `$0`-fee, non-custodial smart contract guard and programmable milestone escrow built natively for `tUSD8` (`0x456569838f1d43009A91ebA4263147Afd7233483`, `6` decimals) on QDay Aevum Testnet (`Chain ID: 44005`).
>
> Key capabilities:
> 1. **Per-Agent Spend Policies:** Owners retain full custody of `tUSD8` in their wallet and configure `maxPerTx`, `dailyLimit`, `expiry`, and an explicit `merchantAllowlist` per AI agent.
> 2. **24-Bucket Sliding Window (`RollingWindowLib.sol`):** O(1)-gas hourly bucket tracker prevents fixed-window boundary burst attacks (`1` at `H0` + `999` at `H23` still leaves `0` extra allowance at `H24` until `H23` ages out).
> 3. **Instant Circuit Breakers:** `freezeAgent`, `unfreezeAgent`, `revokeAgent` (O(1) `policyNonce` increment that wipes prior merchant allowlists while preserving 24h rolling history), and `setOwnerGlobalPause`.
> 4. **Deterministic Invoice Replay Protection & Bounded Validity:** Domain-separated `invoiceId` deduplication (`usedInvoices`) and mandatory `validAfter`/`validBefore` execution deadlines.
> 5. **Batch Agent Settlement:** Atomic `executeBatchPayments(...)` across up to 50 intents with cumulative rolling-window checks.
> 6. **Programmable Milestone Escrow:** `createEscrow` (owner or policy-gated agent), `releaseMilestone`, `disputeEscrow`, `resolveDispute` (basis-point split), and `refundAfterTimeout` (with a 7-day arbiter grace period).
> 7. **Zero-Mock Web Console:** Live QDay RPC telemetry (`eth_blockNumber`, `eth_gasPrice`, live `tUSD8` metadata/supply/balance queries), MetaMask one-click `wallet_addEthereumChain` (`44005`), interactive 24-bucket simulator, escrow state machine, batch calldata encoder, and compiled ABI inspector.

---

## 2. Architecture Overview

```text
Owner Wallet (tUSD8 Custody)
   ├── configureAgentPolicy(agent, maxPerTx, dailyLimit, expiry, allowlist)
   ├── freezeAgent / revokeAgent / setOwnerGlobalPause
   └── approve(AevumGuard, allowance)
          │
          ▼
     AevumGuard.sol (QDay Chain ID 44005 · Zero Protocol Fee)
       ├── executePayment / executeBatchPayments
       │     ├── Checks policy active, !frozen, !ownerPaused, !expired
       │     ├── Checks merchantAllowlist[policyNonce]
       │     ├── Checks invoiceId unused & validAfter <= now <= validBefore
       │     ├── RollingWindowLib.recordSpend() -> 24 hourly buckets
       │     └── SafeERC20.safeTransferFrom(owner -> merchant)  [non-custodial]
       │
       └── Programmable Milestone Escrow
             ├── createEscrow (owner or policy-gated agent) -> locks tUSD8 in escrowId
             ├── releaseMilestone -> releases individual milestone to merchant
             ├── disputeEscrow -> locks Active escrow into Disputed
             ├── resolveDispute -> arbiter splits remaining balance (0..10000 bps)
             └── refundAfterTimeout -> recovers unspent balance after timeoutAt (+7d if arbiter)
```

---

## 3. Verified Foundry Test & QDay Fork Outputs

All tests were executed cleanly with Foundry `1.10.1` (`Solc 0.8.36`, `evm_version = "paris"`):

```bash
cd contracts
~/.foundry/bin/forge test -vv
```

Summary (`22 passed; 0 failed; 0 skipped`):
- `test/AevumGuard.t.sol` (`18/18` PASS):
  - Constructor, policy configuration & validation errors, batch allowlist management
  - Non-custodial direct payment & `maxPerTx` / `merchantAllowlist` enforcement
  - Sliding 24h boundary burst prevention (`test_Rolling24hSlidingWindowPreventsBoundaryBurstAttack`)
  - `freezeAgent`, `unfreezeAgent`, `setOwnerGlobalPause`, `revokeAgent` (nonce allowlist wipe + rolling spend preservation), `expiry`
  - Invoice replay rejection & `validAfter` / `validBefore` bounds
  - Batch settlement (`executeBatchPayments`) & atomic rollback on mid-batch limit exceedance
  - Full milestone escrow lifecycle, agent-initiated escrow, dispute resolution (`7500 bps`), timeout & 7-day dispute grace refunds
  - Callback reentrancy protection (`test_ReentrancyGuardBlocksReentrantExecution`)
  - 256-run fuzz tests (`testFuzz_Rolling24hLimitNeverExceeded`, `testFuzz_EscrowDisputeSplitConservesExactBalance`)
- `test/AevumGuardInvariant.t.sol` (`1/1` PASS · `64 runs`, `2,048 calls`, `0 reverts`):
  - `invariant_ConservationOfEscrowedFunds`
  - `invariant_TotalTokenSupplyConserved`
  - `invariant_Rolling24hNeverExceedsActiveDailyLimit`
- `test/AevumGuardFork.t.sol` (`--fork-url https://rpc-test.qday.info` · `3/3` PASS):
  - `testFork_LiveTUSD8MetadataAndChainId` (`chainId == 44005`, `symbol == "tUSD8"`, `decimals == 6`, `totalSupply > 0`)
  - `testFork_LiveTUSD8GuardedPaymentAndBatchSettlement`
  - `testFork_LiveTUSD8MilestoneEscrowAndDispute`

Dry-run deployment simulation against live QDay RPC (Chain `44005`, no broadcast):
- `DeployAevumGuard.s.sol` simulated cleanly (`Estimated total gas used for script: 4487983`).

---

## 4. 1-Command QDay Testnet Deploy & Verification Guide (30 Seconds)

### Step A — Get Testnet Gas (`tQDAY`) & `tUSD8`
1. Open the official QDay Testnet Faucet: **https://faucet.qday.info** (faucet contract: `0xE5074CBbd046AFb491EB8692abD6cF7ECCC6dEE5`).
2. Request `tQDAY` (18 decimals, gas) and `tUSD8` (6 decimals, `0x456569838f1d43009A91ebA4263147Afd7233483`) for your wallet.

### Step B — Deploy `AevumGuard` with Your Wallet
*(Safety reminder: use a dedicated testnet deployer key or Foundry keystore; never commit keys to git.)*

```bash
cd contracts
~/.foundry/bin/forge script script/DeployAevumGuard.s.sol:DeployAevumGuard \
  --rpc-url https://rpc-test.qday.info \
  --broadcast \
  --private-key "$DEPLOYER_PRIVATE_KEY"
```

### Step C — Verify Deployment On-Chain & Connect to Web UI
```bash
# Replace <GUARD_ADDR> with the deployed address printed by Forge
~/.foundry/bin/cast call <GUARD_ADDR> "token()(address)" --rpc-url https://rpc-test.qday.info
# Expected: 0x456569838f1d43009A91ebA4263147Afd7233483

# Check on QDay Explorer:
# https://explorer-test.qday.info/address/<GUARD_ADDR>
```

Then open **https://wwwaang3.github.io/aevum-guard-qday/**, click **Add / Switch QDay (44005)**, paste `<GUARD_ADDR>` into **Deployed AevumGuard Target**, and click **Inspect** to verify live on-chain bytecode and enable live MetaMask submissions.

---

## 5. Two-Minute Demo Walkthrough Script (For Video / Demo Day)

1. **[0:00–0:20] Problem & Live Network Proof:**
   Open `https://wwwaang3.github.io/aevum-guard-qday/`. Point out the live QDay Testnet telemetry card fetching real blocks (`Chain ID 44005`), gas price, and live `tUSD8` (`0x4565...3483`, `6` decimals, `3,227,400.00 tUSD8` supply) directly from `https://rpc-test.qday.info`, plus one-click MetaMask network add/switch.
2. **[0:20–0:55] Agent Policy & 24h Sliding Window Defense:**
   On **Tab 1**, explain how owners keep `tUSD8` non-custodially and configure `maxPerTx`, `dailyLimit`, `expiry`, and explicit `merchantAllowlist`. Click **Run Boundary-Attack Demo**: show `1 tUSD8` at `H+0` and `999 tUSD8` at `H+23`, then warp to `H+24` where a `2 tUSD8` burst is **BLOCKED** (`DailyLimitExceeded`) while exact `1 tUSD8` succeeds — highlighting the 24-bucket bar chart and real encoded `configureAgentPolicy` calldata.
3. **[0:55–1:25] Invoice Replay & Milestone Escrow:**
   Switch to **Tab 2**. Show deterministic domain-separated `invoiceId` generation (`44005 + guard + params + salt`). Step through the **Milestone Escrow State Machine**: release Milestone #0 (`300 tUSD8`), trigger **Dispute**, slide the arbiter BPS split (e.g. `50%` / `5000 bps`), and click **Resolve Split** — showing exact balance conservation (`Locked = 0`, `Released + Refunded == Total`).
4. **[1:25–1:45] Batch Settlement & ABI Inspector:**
   Open **Tab 3** to show multi-merchant batch calldata encoding (`executeBatchPayments`), copy the calldata, switch to **Tab 4 (ABI Inspector)**, paste it, and click **Identify Selector & Words** (`0xcf453bfc`) to inspect the decoded payload.
5. **[1:45–2:00] Foundry Verification & Closing:**
   Show `forge test -vv` (`22/22` passed across unit, 256-run fuzz, 2,048-call invariants, and live QDay fork tests) and close with the `$0`-fee non-custodial security model built for QDay mainnet.

import {
  QDAY_TESTNET,
  jsonRpc,
  ethCall,
  keccak256,
  fnSelector,
  encodeFunctionCall,
  encodeTupleValues,
  decodeUint256,
  decodeAbiString,
  formatTokenAmount,
  parseTokenAmount,
  isAddress,
} from './evm.js';

const ZERO_ADDR = '0x0000000000000000000000000000000000000000';

// -----------------------------------------------------------------------------
// App State
// -----------------------------------------------------------------------------

const state = {
  walletAddress: null,
  walletChainId: null,
  guardAddress: null,
  abiItems: [],
  selectorIndex: new Map(),

  // Simulated 24h Rolling Policy State (explicitly labeled SIMULATED DRY-RUN)
  sim: {
    hourOffset: 0,
    frozen: false,
    ownerPaused: false,
    buckets: new Array(24).fill(0n), // each item: { hourIdx, amount } or 0n when empty
    bucketHours: new Array(24).fill(-1),
    usedInvoices: new Set(),
    logs: [],
  },

  // Simulated Escrow State (explicitly labeled SIMULATED DRY-RUN)
  escrow: {
    status: 'None', // None | Active | Disputed | Completed | Refunded | Resolved
    payer: ZERO_ADDR,
    merchant: ZERO_ADDR,
    arbiter: ZERO_ADDR,
    milestones: [], // { amount: bigint, released: boolean }
    totalAmount: 0n,
    releasedAmount: 0n,
    refundedAmount: 0n,
    timeoutHours: 72,
  },

  // Batch Settlement Rows
  batchRows: [
    {
      merchant: '0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC',
      amount: '150',
      salt: 'batch-compute-01',
    },
    {
      merchant: '0x90F79bf6EB2c4f870365E785982E1f101E93b906',
      amount: '225.50',
      salt: 'batch-inference-02',
    },
    {
      merchant: '0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC',
      amount: '74.50',
      salt: 'batch-storage-03',
    },
  ],
};

const $ = (id) => document.getElementById(id);

function shortAddr(addr) {
  if (!addr || addr.length < 12) return addr || '—';
  return `${addr.slice(0, 6)}...${addr.slice(-4)}`;
}

function getEffectiveGuardAddress() {
  const raw = $('guardContractAddress').value.trim();
  return isAddress(raw) ? raw : ZERO_ADDR;
}

// -----------------------------------------------------------------------------
// Live QDay Aevum RPC Telemetry
// -----------------------------------------------------------------------------

async function refreshTelemetry() {
  const rpcBadge = $('rpcBadge');
  const start = performance.now();
  try {
    const [chainHex, blockHex, gasHex, nameHex, symHex, decHex, supHex] = await Promise.all([
      jsonRpc('eth_chainId'),
      jsonRpc('eth_blockNumber'),
      jsonRpc('eth_gasPrice'),
      ethCall(QDAY_TESTNET.tUSD8Address, fnSelector('name()')),
      ethCall(QDAY_TESTNET.tUSD8Address, fnSelector('symbol()')),
      ethCall(QDAY_TESTNET.tUSD8Address, fnSelector('decimals()')),
      ethCall(QDAY_TESTNET.tUSD8Address, fnSelector('totalSupply()')),
    ]);

    const latency = Math.round(performance.now() - start);
    const chainId = Number(BigInt(chainHex));
    const blockNum = Number(BigInt(blockHex));
    const gasWei = BigInt(gasHex);
    const gasGwei = Number(gasWei) / 1e9;
    const tokenName = decodeAbiString(nameHex) || 'tUSD8';
    const tokenSym = decodeAbiString(symHex) || 'tUSD8';
    const decimals = Number(decodeUint256(decHex));
    const totalSupply = decodeUint256(supHex);

    rpcBadge.className = 'badge live';
    rpcBadge.innerHTML = `<span class="dot"></span>QDay Live (${chainId})`;

    $('liveChainBlock').textContent = `#${blockNum.toLocaleString()} (ID ${chainId})`;
    $('liveRpcLatency').textContent = `RPC ok · ${latency} ms`;
    $('liveGasPrice').textContent = `${gasGwei < 0.001 ? gasGwei.toFixed(6) : gasGwei.toFixed(4)} gwei`;
    $('liveTokenMeta').textContent = `${tokenSym} (${decimals} dec) · ${tokenName}`;
    $('liveTotalSupply').textContent = `${formatTokenAmount(totalSupply, decimals, 2)} ${tokenSym}`;
    $('liveUpdatedAt').textContent = `Updated ${new Date().toLocaleTimeString()}`;

    if (state.walletAddress) {
      await refreshConnectedWalletBalances();
    }
  } catch (err) {
    rpcBadge.className = 'badge err';
    rpcBadge.innerHTML = `<span class="dot"></span>RPC Unreachable`;
    $('liveChainBlock').textContent = 'RPC Error';
    $('liveRpcLatency').textContent = err.message;
  }
}

async function queryAddressBalances(address) {
  const [nativeHex, tokenHex] = await Promise.all([
    jsonRpc('eth_getBalance', [address, 'latest']),
    ethCall(
      QDAY_TESTNET.tUSD8Address,
      encodeFunctionCall('balanceOf(address)', ['address'], [address]),
    ),
  ]);
  return {
    tQday: BigInt(nativeHex),
    tUsd8: decodeUint256(tokenHex),
  };
}

async function handleLookupBalance() {
  const addr = $('lookupAddress').value.trim();
  const out = $('lookupResult');
  if (!isAddress(addr)) {
    out.textContent = 'Invalid 0x address format.';
    return;
  }
  out.textContent = 'Querying live QDay RPC...';
  try {
    const { tQday, tUsd8 } = await queryAddressBalances(addr);
    out.textContent = `Live On-Chain (${shortAddr(addr)}): ${formatTokenAmount(tUsd8, 6, 6)} tUSD8 · ${formatTokenAmount(tQday, 18, 4)} tQDAY`;
  } catch (err) {
    out.textContent = `RPC Query Failed: ${err.message}`;
  }
}

async function handleInspectGuard() {
  const addr = $('guardContractAddress').value.trim();
  const out = $('guardInspectResult');
  if (!isAddress(addr)) {
    state.guardAddress = null;
    updateWalletButtons();
    out.textContent = 'Enter a valid deployed AevumGuard 0x address.';
    return;
  }

  out.textContent = 'Querying AevumGuard contract on QDay Testnet...';
  try {
    const [code, tokenHex, nextEscrowHex, escrowedHex] = await Promise.all([
      jsonRpc('eth_getCode', [addr, 'latest']),
      ethCall(addr, fnSelector('token()')),
      ethCall(addr, fnSelector('nextEscrowId()')),
      ethCall(addr, fnSelector('totalEscrowedBalance()')),
    ]);

    if (!code || code === '0x') {
      state.guardAddress = null;
      updateWalletButtons();
      out.textContent = `No contract bytecode found at ${shortAddr(addr)} on Chain 44005.`;
      return;
    }

    state.guardAddress = addr;
    updateWalletButtons();
    const tokenAddr = '0x' + tokenHex.slice(-40);
    const nextEscrow = decodeUint256(nextEscrowHex);
    const escrowed = decodeUint256(escrowedHex);
    out.textContent = `Verified bytecode at ${shortAddr(addr)} · token: ${shortAddr(tokenAddr)} · escrows created: ${nextEscrow - 1n} · locked: ${formatTokenAmount(escrowed, 6, 6)} tUSD8`;
    renderPolicyEncoder();
    renderEscrowBuilder();
    renderBatchEncoder();
  } catch (err) {
    state.guardAddress = null;
    updateWalletButtons();
    out.textContent = `Inspection error: ${err.message}`;
  }
}

// -----------------------------------------------------------------------------
// MetaMask Connection & QDay Network Switching
// -----------------------------------------------------------------------------

async function refreshConnectedWalletBalances() {
  if (!state.walletAddress) return;
  try {
    const { tQday, tUsd8 } = await queryAddressBalances(state.walletAddress);
    $('walletTusd8').textContent = `${formatTokenAmount(tUsd8, 6, 6)} tUSD8`;
    $('walletTqday').textContent = `${formatTokenAmount(tQday, 18, 4)} tQDAY (live on-chain)`;
  } catch (err) {
    $('walletTusd8').textContent = 'RPC Error';
    $('walletTqday').textContent = err.message;
  }
}

async function connectWallet() {
  if (!window.ethereum) {
    alert('MetaMask (or an EIP-1193 wallet) was not detected in this browser.');
    return;
  }
  try {
    const accounts = await window.ethereum.request({ method: 'eth_requestAccounts' });
    const chainHex = await window.ethereum.request({ method: 'eth_chainId' });
    state.walletAddress = accounts[0] || null;
    state.walletChainId = chainHex ? Number(BigInt(chainHex)) : null;

    if (state.walletAddress) {
      $('walletAddress').textContent = state.walletAddress;
      $('walletNetwork').textContent =
        state.walletChainId === QDAY_TESTNET.chainId
          ? 'Connected to QDay Aevum Testnet (44005)'
          : `Connected on Chain ID ${state.walletChainId} — switch to 44005 to transact`;
      $('btnConnectWallet').textContent = shortAddr(state.walletAddress);

      // Populate address inputs gently if user wants to encode for their own wallet
      $('polOwner').value = state.walletAddress;
      $('escPayer').value = state.walletAddress;
      $('batchOwner').value = state.walletAddress;

      await refreshConnectedWalletBalances();
      renderPolicyEncoder();
      renderEscrowBuilder();
      renderBatchEncoder();
    }
    updateWalletButtons();
  } catch (err) {
    alert(`Wallet connection rejected: ${err.message}`);
  }
}

async function switchOrAddQdayNetwork() {
  if (!window.ethereum) {
    alert('MetaMask was not detected. Add QDay manually: RPC https://rpc-test.qday.info, Chain ID 44005.');
    return;
  }
  try {
    await window.ethereum.request({
      method: 'wallet_switchEthereumChain',
      params: [{ chainId: QDAY_TESTNET.chainIdHex }],
    });
  } catch (switchErr) {
    if (switchErr.code === 4902) {
      await window.ethereum.request({
        method: 'wallet_addEthereumChain',
        params: [
          {
            chainId: QDAY_TESTNET.chainIdHex,
            chainName: QDAY_TESTNET.chainName,
            nativeCurrency: QDAY_TESTNET.nativeCurrency,
            rpcUrls: [QDAY_TESTNET.rpcUrl],
            blockExplorerUrls: [QDAY_TESTNET.explorerUrl],
          },
        ],
      });
    } else {
      alert(`Network switch error: ${switchErr.message}`);
      return;
    }
  }
  if (state.walletAddress) {
    const chainHex = await window.ethereum.request({ method: 'eth_chainId' });
    state.walletChainId = Number(BigInt(chainHex));
    $('walletNetwork').textContent = `Connected to QDay Aevum Testnet (${state.walletChainId})`;
    updateWalletButtons();
  }
}

function updateWalletButtons() {
  const readyToSend =
    Boolean(window.ethereum && state.walletAddress && state.guardAddress && state.walletChainId === QDAY_TESTNET.chainId);
  $('btnSendPolicy').disabled = !readyToSend;
  $('btnSendEscrow').disabled = !readyToSend;
  $('btnSendBatch').disabled = !readyToSend;
}

async function sendToGuard(data) {
  if (!window.ethereum || !state.walletAddress || !state.guardAddress) return;
  const txHash = await window.ethereum.request({
    method: 'eth_sendTransaction',
    params: [{ from: state.walletAddress, to: state.guardAddress, data }],
  });
  alert(`Transaction submitted to QDay Testnet: ${txHash}`);
}

// -----------------------------------------------------------------------------
// Tab 1: Policy Builder & 24-Bucket Rolling Simulator
// -----------------------------------------------------------------------------

function parseAllowlist() {
  return $('polMerchants')
    .value.split(/[\n,]+/)
    .map((s) => s.trim())
    .filter(Boolean);
}

function renderPolicyEncoder() {
  try {
    const agent = $('polAgent').value.trim();
    const maxPerTx = parseTokenAmount($('polMaxPerTx').value || '0', 6);
    const dailyLimit = parseTokenAmount($('polDailyLimit').value || '0', 6);
    const expiryDays = Number($('polExpiryDays').value || 0);
    const expiryTs =
      expiryDays === 0 ? 0n : BigInt(Math.floor(Date.now() / 1000) + expiryDays * 86400);
    const merchants = parseAllowlist();

    if (!isAddress(agent)) throw new Error('Invalid agent address');
    if (maxPerTx === 0n || dailyLimit === 0n || maxPerTx > dailyLimit) {
      throw new Error('Require 0 < maxPerTx <= dailyLimit');
    }
    for (const m of merchants) {
      if (!isAddress(m)) throw new Error(`Invalid merchant address: ${m}`);
    }

    const calldata = encodeFunctionCall(
      'configureAgentPolicy(address,uint256,uint256,uint64,address[])',
      ['address', 'uint256', 'uint256', 'uint64', 'address[]'],
      [agent, maxPerTx, dailyLimit, expiryTs, merchants],
    );

    $('polCalldataOut').textContent = calldata;
    const targetGuard = state.guardAddress || '<AEVUM_GUARD_ADDRESS>';
    $('polCastOut').textContent =
      `cast send ${targetGuard} "configureAgentPolicy(address,uint256,uint256,uint64,address[])" ${agent} ${maxPerTx.toString()} ${dailyLimit.toString()} ${expiryTs.toString()} "[${merchants.join(',')}]" --rpc-url ${QDAY_TESTNET.rpcUrl}`;
    renderRollingWindowUI();
    return calldata;
  } catch (err) {
    $('polCalldataOut').textContent = `Encoder validation: ${err.message}`;
    $('polCastOut').textContent = '';
    return null;
  }
}

function getSimRollingSpent(hourOffset) {
  let total = 0n;
  for (let i = 0; i < 24; i++) {
    const h = state.sim.bucketHours[i];
    if (h >= 0 && h <= hourOffset && hourOffset - h < 24) {
      total += state.sim.buckets[i];
    }
  }
  return total;
}

function renderRollingWindowUI() {
  let dailyLimit = 0n;
  try {
    dailyLimit = parseTokenAmount($('polDailyLimit').value || '0', 6);
  } catch {
    dailyLimit = 0n;
  }

  const hNow = state.sim.hourOffset;
  const spent = getSimRollingSpent(hNow);
  const remaining = dailyLimit > spent ? dailyLimit - spent : 0n;

  $('simRollingSpent').textContent = `${formatTokenAmount(spent, 6, 2)} tUSD8`;
  $('simRollingRemaining').textContent = `${formatTokenAmount(remaining, 6, 2)} tUSD8`;
  $('simHourLabel').textContent = `H+${hNow} (Slot ${hNow % 24})`;

  const chart = $('windowChart');
  chart.innerHTML = '';
  const maxRef = dailyLimit > 0n ? dailyLimit : 1n;

  for (let offset = 23; offset >= 0; offset--) {
    const h = hNow - offset;
    let amt = 0n;
    if (h >= 0) {
      const slot = h % 24;
      if (state.sim.bucketHours[slot] === h) {
        amt = state.sim.buckets[slot];
      }
    }
    const pct = amt === 0n ? 3 : Math.min(100, Math.max(8, Number((amt * 100n) / maxRef)));
    const col = document.createElement('div');
    col.className = 'bucket-col';
    col.title = h >= 0 ? `Hour +${h}: ${formatTokenAmount(amt, 6, 2)} tUSD8` : 'Before simulation start';

    const bar = document.createElement('div');
    bar.className = `bucket-bar ${offset === 0 ? 'current' : amt > 0n ? 'active' : ''}`;
    bar.style.height = `${pct}%`;

    const lbl = document.createElement('div');
    lbl.className = 'bucket-label';
    lbl.textContent = offset === 0 ? 'Now' : offset % 6 === 0 ? `-${offset}` : '';

    col.appendChild(bar);
    col.appendChild(lbl);
    chart.appendChild(col);
  }

  const logList = $('simLogList');
  logList.innerHTML = '';
  if (state.sim.logs.length === 0) {
    const empty = document.createElement('div');
    empty.className = 'stat-sub';
    empty.textContent = 'No simulated payments yet. Click "Simulate Agent Payment" or run the Boundary-Attack Demo.';
    logList.appendChild(empty);
  } else {
    for (const entry of state.sim.logs.slice(0, 12)) {
      const div = document.createElement('div');
      div.className = `log-item ${entry.ok ? 'pass' : 'fail'}`;
      div.textContent = entry.msg;
      logList.appendChild(div);
    }
  }
}

function simulatePaymentAttempt(merchant, amountStr, customSalt) {
  let maxPerTx;
  let dailyLimit;
  let amount;
  try {
    maxPerTx = parseTokenAmount($('polMaxPerTx').value || '0', 6);
    dailyLimit = parseTokenAmount($('polDailyLimit').value || '0', 6);
    amount = parseTokenAmount(amountStr || '0', 6);
  } catch (err) {
    state.sim.logs.unshift({ ok: false, msg: `[H+${state.sim.hourOffset}] Input error: ${err.message}` });
    renderRollingWindowUI();
    return;
  }

  const allowlist = parseAllowlist().map((a) => a.toLowerCase());
  const h = state.sim.hourOffset;
  const rolling = getSimRollingSpent(h);
  const salt = customSalt || `sim-${h}-${Date.now()}`;

  const fail = (reason) => {
    state.sim.logs.unshift({
      ok: false,
      msg: `[H+${h}] BLOCKED (${reason}) · ${formatTokenAmount(amount, 6, 2)} tUSD8 -> ${shortAddr(merchant)}`,
    });
    renderRollingWindowUI();
  };

  if (state.sim.ownerPaused) return fail('OwnerGloballyPaused');
  if (state.sim.frozen) return fail('AgentIsFrozen');
  if (!isAddress(merchant) || !allowlist.includes(merchant.toLowerCase())) {
    return fail('MerchantNotAllowed');
  }
  if (amount <= 0n) return fail('InvalidAmount');
  if (amount > maxPerTx) return fail(`MaxPerTxExceeded (>${formatTokenAmount(maxPerTx, 6, 2)})`);
  if (state.sim.usedInvoices.has(salt)) return fail('InvoiceAlreadyPaid');
  if (rolling + amount > dailyLimit) {
    return fail(
      `DailyLimitExceeded (${formatTokenAmount(rolling + amount, 6, 2)} > ${formatTokenAmount(dailyLimit, 6, 2)})`,
    );
  }

  const slot = h % 24;
  const prev = state.sim.bucketHours[slot] === h ? state.sim.buckets[slot] : 0n;
  state.sim.bucketHours[slot] = h;
  state.sim.buckets[slot] = prev + amount;
  state.sim.usedInvoices.add(salt);

  state.sim.logs.unshift({
    ok: true,
    msg: `[H+${h}] PAID ${formatTokenAmount(amount, 6, 2)} tUSD8 -> ${shortAddr(merchant)} · Rolling 24h: ${formatTokenAmount(rolling + amount, 6, 2)}`,
  });
  renderRollingWindowUI();
}

function resetPolicySim() {
  state.sim.hourOffset = 0;
  state.sim.buckets.fill(0n);
  state.sim.bucketHours.fill(-1);
  state.sim.usedInvoices.clear();
  state.sim.logs = [];
  renderRollingWindowUI();
}

function runBoundaryBurstDemo() {
  $('polMaxPerTx').value = '1000';
  $('polDailyLimit').value = '1000';
  const m = parseAllowlist()[0] || '0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC';
  $('simMerchant').value = m;
  state.sim.frozen = false;
  state.sim.ownerPaused = false;
  $('btnToggleFreeze').textContent = 'Sim Freeze: OFF';
  $('btnToggleGlobalPause').textContent = 'Sim Global Pause: OFF';
  resetPolicySim();
  renderPolicyEncoder();

  // H0: 1 tUSD8
  simulatePaymentAttempt(m, '1', 'demo-h0');
  // H23: 999 tUSD8
  state.sim.hourOffset = 23;
  simulatePaymentAttempt(m, '999', 'demo-h23');
  // H24: H0 expires (1), H23 stays (999). Trying 2 tUSD8 MUST fail!
  state.sim.hourOffset = 24;
  simulatePaymentAttempt(m, '2', 'demo-h24-burst');
  // Exact 1 tUSD8 succeeds
  simulatePaymentAttempt(m, '1', 'demo-h24-exact');
}

// -----------------------------------------------------------------------------
// Tab 2: Deterministic Invoice & Programmable Milestone Escrow
// -----------------------------------------------------------------------------

function computeDeterministicInvoiceId(owner, agent, merchant, amountWei, validAfter, validBefore, saltLabel) {
  const saltBytes32 = keccak256(String(saltLabel));
  const encoded = encodeTupleValues(
    ['uint256', 'address', 'address', 'address', 'address', 'uint256', 'uint64', 'uint64', 'bytes32'],
    [
      BigInt(QDAY_TESTNET.chainId),
      getEffectiveGuardAddress(),
      owner,
      agent,
      merchant,
      amountWei,
      BigInt(validAfter),
      BigInt(validBefore),
      saltBytes32,
    ],
  );
  return keccak256('0x' + encoded);
}

function parseMilestones() {
  return $('escMilestones')
    .value.split(',')
    .map((s) => s.trim())
    .filter(Boolean)
    .map((s) => parseTokenAmount(s, 6));
}

function renderEscrowBuilder() {
  try {
    const payer = $('escPayer').value.trim();
    const merchant = $('escMerchant').value.trim();
    const arbiterRaw = $('escArbiter').value.trim() || ZERO_ADDR;
    const timeoutHours = Number($('escTimeoutHours').value || 72);
    const salt = $('escSalt').value.trim() || 'escrow-1';
    const ms = parseMilestones();

    if (!isAddress(payer) || !isAddress(merchant) || !isAddress(arbiterRaw)) {
      throw new Error('Invalid payer, merchant, or arbiter address');
    }
    if (ms.length === 0 || ms.some((x) => x <= 0n)) {
      throw new Error('Provide at least one positive milestone amount');
    }

    const totalAmount = ms.reduce((acc, v) => acc + v, 0n);
    const nowSec = Math.floor(Date.now() / 1000);
    const timeoutAt = BigInt(nowSec + timeoutHours * 3600);
    const invoiceId = computeDeterministicInvoiceId(payer, ZERO_ADDR, merchant, totalAmount, 0, 0, salt);
    $('escInvoiceOut').textContent = invoiceId;

    const calldata = encodeFunctionCall(
      'createEscrow((address,address,address,uint256[],uint64,bytes32,uint64,uint64,bool))',
      [
        {
          type: 'tuple',
          components: [
            'address',
            'address',
            'address',
            'uint256[]',
            'uint64',
            'bytes32',
            'uint64',
            'uint64',
            'bool',
          ],
        },
      ],
      [[payer, merchant, arbiterRaw, ms, timeoutAt, invoiceId, 0n, 0n, false]],
    );

    $('escCalldataOut').textContent = calldata;
    return { payer, merchant, arbiter: arbiterRaw, ms, totalAmount, timeoutHours, calldata };
  } catch (err) {
    $('escInvoiceOut').textContent = `Validation: ${err.message}`;
    $('escCalldataOut').textContent = '';
    return null;
  }
}

function renderSimEscrowState() {
  const esc = state.escrow;
  const locked = esc.totalAmount - esc.releasedAmount - esc.refundedAmount;

  $('escStatusVal').textContent = esc.status === 'None' ? 'Not Created' : esc.status;
  $('escLockedVal').textContent = `${formatTokenAmount(locked, 6, 2)} tUSD8`;
  $('escSettledVal').textContent =
    `${formatTokenAmount(esc.releasedAmount, 6, 2)} / ${formatTokenAmount(esc.refundedAmount, 6, 2)}`;

  const total = esc.totalAmount > 0n ? esc.totalAmount : 1n;
  $('segReleased').style.width = `${Number((esc.releasedAmount * 100n) / total)}%`;
  $('segLocked').style.width = `${Number((locked * 100n) / total)}%`;
  $('segRefunded').style.width = `${Number((esc.refundedAmount * 100n) / total)}%`;

  const list = $('escMilestoneList');
  list.innerHTML = '';

  esc.milestones.forEach((m, idx) => {
    const row = document.createElement('div');
    row.className = 'milestone-row';

    const label = document.createElement('div');
    label.innerHTML = `<strong>Milestone #${idx}</strong> · <span style="font-family:var(--mono)">${formatTokenAmount(m.amount, 6, 2)} tUSD8</span>`;

    const right = document.createElement('div');
    if (m.released) {
      right.innerHTML = `<span class="badge live">Released</span>`;
    } else if (esc.status === 'Active') {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = 'sm success';
      btn.textContent = `Release #${idx}`;
      btn.onclick = () => {
        m.released = true;
        esc.releasedAmount += m.amount;
        const allReleased = esc.milestones.every((x) => x.released);
        if (allReleased) esc.status = 'Completed';
        $('escLog').textContent =
          `Milestone #${idx} released (${formatTokenAmount(m.amount, 6, 2)} tUSD8 to ${shortAddr(esc.merchant)}).${allReleased ? ' Escrow Completed!' : ''}`;
        renderSimEscrowState();
      };
      right.appendChild(btn);
    } else {
      right.innerHTML = `<span class="badge sim">${esc.status}</span>`;
    }

    row.appendChild(label);
    row.appendChild(right);
    list.appendChild(row);
  });
}

function createSimEscrow() {
  const built = renderEscrowBuilder();
  if (!built) return;
  state.escrow = {
    status: 'Active',
    payer: built.payer,
    merchant: built.merchant,
    arbiter: built.arbiter,
    milestones: built.ms.map((amount) => ({ amount, released: false })),
    totalAmount: built.totalAmount,
    releasedAmount: 0n,
    refundedAmount: 0n,
    timeoutHours: built.timeoutHours,
  };
  $('escLog').textContent =
    `Simulated Escrow created: ${formatTokenAmount(built.totalAmount, 6, 2)} tUSD8 locked across ${built.ms.length} milestones.`;
  renderSimEscrowState();
}

// -----------------------------------------------------------------------------
// Tab 3: Batch Settlement Encoder
// -----------------------------------------------------------------------------

function renderBatchTable() {
  const tbody = $('batchRowsBody');
  tbody.innerHTML = '';

  state.batchRows.forEach((row, idx) => {
    const tr = document.createElement('tr');
    const owner = $('batchOwner').value.trim();
    const agent = $('batchAgent').value.trim();
    const windowMin = Number($('batchWindowMin').value || 60);
    const nowSec = Math.floor(Date.now() / 1000);
    const validAfter = nowSec;
    const validBefore = nowSec + windowMin * 60;

    let invId = '—';
    try {
      if (isAddress(owner) && isAddress(agent) && isAddress(row.merchant)) {
        const amt = parseTokenAmount(row.amount || '0', 6);
        invId = shortAddr(
          computeDeterministicInvoiceId(owner, agent, row.merchant, amt, validAfter, validBefore, row.salt),
        );
      }
    } catch {
      invId = 'Invalid amt';
    }

    tr.innerHTML = `
      <td class="mono">${idx + 1}</td>
      <td><input data-idx="${idx}" data-field="merchant" type="text" value="${row.merchant}" /></td>
      <td><input data-idx="${idx}" data-field="amount" type="text" value="${row.amount}" /></td>
      <td><input data-idx="${idx}" data-field="salt" type="text" value="${row.salt}" /></td>
      <td class="mono">${invId}</td>
      <td><button data-remove="${idx}" class="danger sm" type="button">Remove</button></td>
    `;
    tbody.appendChild(tr);
  });

  tbody.querySelectorAll('input').forEach((inp) => {
    inp.addEventListener('input', (e) => {
      const i = Number(e.target.dataset.idx);
      const f = e.target.dataset.field;
      state.batchRows[i][f] = e.target.value;
      renderBatchEncoder();
    });
  });

  tbody.querySelectorAll('button[data-remove]').forEach((btn) => {
    btn.addEventListener('click', (e) => {
      const i = Number(e.target.dataset.remove);
      if (state.batchRows.length > 1) {
        state.batchRows.splice(i, 1);
        renderBatchTable();
        renderBatchEncoder();
      }
    });
  });
}

function renderBatchEncoder() {
  try {
    const owner = $('batchOwner').value.trim();
    const agent = $('batchAgent').value.trim();
    const windowMin = Number($('batchWindowMin').value || 60);
    if (!isAddress(owner) || !isAddress(agent)) throw new Error('Invalid owner or agent address');
    if (state.batchRows.length === 0) throw new Error('At least 1 batch item required');

    const nowSec = Math.floor(Date.now() / 1000);
    const validAfter = BigInt(nowSec);
    const validBefore = BigInt(nowSec + windowMin * 60);

    let total = 0n;
    const tuples = state.batchRows.map((row) => {
      const merchant = row.merchant.trim();
      if (!isAddress(merchant)) throw new Error(`Invalid merchant: ${merchant}`);
      const amt = parseTokenAmount(row.amount || '0', 6);
      if (amt <= 0n) throw new Error('Payment amount must be > 0');
      total += amt;
      const inv = computeDeterministicInvoiceId(
        owner,
        agent,
        merchant,
        amt,
        validAfter,
        validBefore,
        row.salt,
      );
      return [owner, merchant, amt, inv, validAfter, validBefore];
    });

    const calldata = encodeFunctionCall(
      'executeBatchPayments((address,address,uint256,bytes32,uint64,uint64)[])',
      [
        {
          type: 'tuple[]',
          components: ['address', 'address', 'uint256', 'bytes32', 'uint64', 'uint64'],
        },
      ],
      [tuples],
    );

    $('batchSummaryBadge').textContent =
      `${tuples.length} intents · ${formatTokenAmount(total, 6, 2)} tUSD8 · ${(calldata.length - 2) / 2} bytes`;
    $('batchCalldataOut').textContent = calldata;
    return calldata;
  } catch (err) {
    $('batchSummaryBadge').textContent = 'Validation error';
    $('batchCalldataOut').textContent = `Encoder validation: ${err.message}`;
    return null;
  }
}

// -----------------------------------------------------------------------------
// Tab 4: ABI Inspector & Calldata Decoder
// -----------------------------------------------------------------------------

function formatAbiParamType(param) {
  if (param.type === 'tuple' || param.type === 'tuple[]') {
    const inner = (param.components || []).map(formatAbiParamType).join(',');
    return `(${inner})${param.type.endsWith('[]') ? '[]' : ''}`;
  }
  return param.type;
}

function formatAbiSignature(item) {
  const params = (item.inputs || []).map(formatAbiParamType).join(',');
  return `${item.name || item.type}(${params})`;
}

async function loadAbiInspector() {
  try {
    const res = await fetch('./aevum-guard-abi.json');
    const json = await res.json();
    state.abiItems = (json.abi || []).filter((item) => item.name);

    state.selectorIndex.clear();
    for (const item of state.abiItems) {
      const sig = formatAbiSignature(item);
      const hash = keccak256(sig);
      const selector = item.type === 'event' ? hash : hash.slice(0, 10);
      item._sig = sig;
      item._selector = selector;
      if (item.type === 'function' || item.type === 'error') {
        state.selectorIndex.set(selector.toLowerCase(), item);
      }
    }

    $('abiCountBadge').textContent = `${state.abiItems.length} ABI items · ${json.bytecodeSize || '15,523'} B runtime`;
    renderAbiTable();
  } catch (err) {
    $('abiCountBadge').textContent = `ABI load error: ${err.message}`;
  }
}

function renderAbiTable() {
  const filterType = $('abiFilterType').value;
  const q = $('abiSearch').value.trim().toLowerCase();
  const tbody = $('abiTableBody');
  tbody.innerHTML = '';

  const filtered = state.abiItems.filter((item) => {
    if (filterType !== 'all' && item.type !== filterType) return false;
    if (q && !item._sig.toLowerCase().includes(q) && !item._selector.toLowerCase().includes(q)) {
      return false;
    }
    return true;
  });

  for (const item of filtered) {
    const tr = document.createElement('tr');
    const badgeCls = item.type === 'function' ? 'codec' : item.type === 'event' ? 'live' : 'sim';
    tr.innerHTML = `
      <td><span class="badge ${badgeCls}">${item.type}</span></td>
      <td class="mono">${item.type === 'event' ? item._selector.slice(0, 14) + '…' : item._selector}</td>
      <td class="mono">${item._sig}</td>
    `;
    tbody.appendChild(tr);
  }
}

function matchCalldataSelector() {
  const raw = $('decodeInput').value.trim();
  if (!/^0x[0-9a-fA-F]{8,}$/.test(raw)) {
    $('decodeOutput').textContent = 'Enter valid 0x calldata (at least 4 bytes / 10 hex chars).';
    return;
  }
  const sel = raw.slice(0, 10).toLowerCase();
  const matched = state.selectorIndex.get(sel);
  const bodyHex = raw.slice(10);
  const words = [];
  for (let i = 0; i < bodyHex.length; i += 64) {
    words.push(`[${String(words.length).padStart(2, '0')}] 0x${bodyHex.slice(i, i + 64)}`);
  }

  $('decodeOutput').textContent = [
    `4-Byte Selector : ${sel}`,
    `Matched ABI Item: ${matched ? `${matched.type.toUpperCase()} ${matched._sig}` : 'Unknown selector (not in AevumGuard ABI)'}`,
    `Payload Bytes   : ${bodyHex.length / 2} bytes (${words.length} ABI words)`,
    '',
    ...words,
  ].join('\n');
}

// -----------------------------------------------------------------------------
// Bootstrap & Event Wiring
// -----------------------------------------------------------------------------

function initTabs() {
  document.querySelectorAll('.tab-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      document.querySelectorAll('.tab-btn').forEach((b) => b.classList.remove('active'));
      document.querySelectorAll('.tab-panel').forEach((p) => p.classList.remove('active'));
      btn.classList.add('active');
      $(`tab-${btn.dataset.tab}`).classList.add('active');
    });
  });
}

function initEvents() {
  $('btnRefreshTelemetry').addEventListener('click', refreshTelemetry);
  $('btnConnectWallet').addEventListener('click', connectWallet);
  $('btnAddChain').addEventListener('click', switchOrAddQdayNetwork);
  $('btnLookupBalance').addEventListener('click', handleLookupBalance);
  $('btnInspectGuard').addEventListener('click', handleInspectGuard);

  // Policy Builder & Simulator
  ['polOwner', 'polAgent', 'polMaxPerTx', 'polDailyLimit', 'polExpiryDays', 'polMerchants'].forEach((id) => {
    $(id).addEventListener('input', renderPolicyEncoder);
  });
  $('btnEncodePolicy').addEventListener('click', renderPolicyEncoder);
  $('btnSendPolicy').addEventListener('click', async () => {
    const data = renderPolicyEncoder();
    if (data) await sendToGuard(data);
  });
  $('btnToggleFreeze').addEventListener('click', () => {
    state.sim.frozen = !state.sim.frozen;
    $('btnToggleFreeze').textContent = `Sim Freeze: ${state.sim.frozen ? 'ON' : 'OFF'}`;
  });
  $('btnToggleGlobalPause').addEventListener('click', () => {
    state.sim.ownerPaused = !state.sim.ownerPaused;
    $('btnToggleGlobalPause').textContent = `Sim Global Pause: ${state.sim.ownerPaused ? 'ON' : 'OFF'}`;
  });
  $('btnResetPolicySim').addEventListener('click', resetPolicySim);
  $('btnAdvanceClock').addEventListener('click', () => {
    const delta = Math.max(0, Number($('simAdvanceHours').value || 0));
    state.sim.hourOffset += delta;
    renderRollingWindowUI();
  });
  $('btnSimPay').addEventListener('click', () => {
    simulatePaymentAttempt($('simMerchant').value.trim(), $('simAmount').value.trim());
  });
  $('btnBurstDemo').addEventListener('click', runBoundaryBurstDemo);

  // Escrow Simulator
  ['escPayer', 'escMerchant', 'escArbiter', 'escTimeoutHours', 'escSalt', 'escMilestones'].forEach((id) => {
    $(id).addEventListener('input', renderEscrowBuilder);
  });
  $('btnCreateSimEscrow').addEventListener('click', createSimEscrow);
  $('btnSendEscrow').addEventListener('click', async () => {
    const built = renderEscrowBuilder();
    if (built) await sendToGuard(built.calldata);
  });
  $('escDisputeBps').addEventListener('input', (e) => {
    const bps = Number(e.target.value);
    $('escBpsLabel').textContent = `${Math.round(bps / 100)}% / ${bps} bps`;
  });
  $('btnDisputeEscrow').addEventListener('click', () => {
    if (state.escrow.status !== 'Active') {
      $('escLog').textContent = 'Dispute requires an Active escrow.';
      return;
    }
    state.escrow.status = 'Disputed';
    $('escLog').textContent = 'Escrow frozen in Disputed state. Milestone releases blocked until Arbiter resolves.';
    renderSimEscrowState();
  });
  $('btnResolveEscrow').addEventListener('click', () => {
    const esc = state.escrow;
    if (esc.status !== 'Disputed') {
      $('escLog').textContent = 'Resolve Split requires a Disputed escrow.';
      return;
    }
    const bps = BigInt($('escDisputeBps').value);
    const remaining = esc.totalAmount - esc.releasedAmount - esc.refundedAmount;
    const toMerchant = (remaining * bps) / 10000n;
    const toPayer = remaining - toMerchant;
    esc.releasedAmount += toMerchant;
    esc.refundedAmount += toPayer;
    esc.status = 'Resolved';
    $('escLog').textContent =
      `Arbiter resolved dispute (${bps} bps): ${formatTokenAmount(toMerchant, 6, 2)} tUSD8 to Merchant, ${formatTokenAmount(toPayer, 6, 2)} tUSD8 refunded to Payer.`;
    renderSimEscrowState();
  });
  $('btnTimeoutRefund').addEventListener('click', () => {
    const esc = state.escrow;
    if (esc.status !== 'Active' && esc.status !== 'Disputed') {
      $('escLog').textContent = 'No refundable Active or Disputed balance.';
      return;
    }
    const remaining = esc.totalAmount - esc.releasedAmount - esc.refundedAmount;
    esc.refundedAmount += remaining;
    esc.status = 'Refunded';
    $('escLog').textContent =
      `Timeout elapsed (+${esc.timeoutHours}h): ${formatTokenAmount(remaining, 6, 2)} tUSD8 refunded to Payer.`;
    renderSimEscrowState();
  });

  // Batch Encoder
  ['batchOwner', 'batchAgent', 'batchWindowMin'].forEach((id) => {
    $(id).addEventListener('input', () => {
      renderBatchTable();
      renderBatchEncoder();
    });
  });
  $('btnAddBatchRow').addEventListener('click', () => {
    state.batchRows.push({
      merchant: '0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC',
      amount: '50',
      salt: `batch-item-${state.batchRows.length + 1}`,
    });
    renderBatchTable();
    renderBatchEncoder();
  });
  $('btnEncodeBatch').addEventListener('click', renderBatchEncoder);
  $('btnSendBatch').addEventListener('click', async () => {
    const data = renderBatchEncoder();
    if (data) await sendToGuard(data);
  });

  // ABI Inspector
  $('abiFilterType').addEventListener('change', renderAbiTable);
  $('abiSearch').addEventListener('input', renderAbiTable);
  $('btnMatchSelector').addEventListener('click', matchCalldataSelector);

  // Copy buttons
  document.querySelectorAll('.copy-btn').forEach((btn) => {
    btn.addEventListener('click', async () => {
      const target = $(btn.dataset.copy);
      if (!target) return;
      try {
        await navigator.clipboard.writeText(target.textContent || '');
        const orig = btn.textContent;
        btn.textContent = 'Copied!';
        setTimeout(() => {
          btn.textContent = orig;
        }, 1200);
      } catch {
        btn.textContent = 'Select manually';
      }
    });
  });
}

initTabs();
initEvents();
renderPolicyEncoder();
createSimEscrow();
renderBatchTable();
renderBatchEncoder();
loadAbiInspector();
refreshTelemetry();

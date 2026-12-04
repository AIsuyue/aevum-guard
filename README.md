# AevumGuard — Policy-Enforced Agentic `tUSD8` Payment Vault & Escrow

> Built for **Aevum Builder Challenge #1** on **QDay Aevum Testnet (Chain ID: `44005`)**

## The Problem
Autonomous AI agents increasingly need to pay for APIs (`x402` per-request billing), compute, data feeds, and contractor tasks using stablecoins (`tUSD8`). However, handing an AI agent a raw EOA private key exposes the treasury to three fatal failure modes:
1. **Prompt Injection Attacks** — malicious web/API content tricks an agent into sending funds to an attacker's address.
2. **Runaway Spend Loops** — a buggy agent drains an entire wallet in seconds.
3. **Zero Auditability & Slow Incident Response** — no structured invoice trail and no instant kill-switch.

## The Solution: `AevumGuardVault`
`AevumGuardVault.sol` is a non-custodial, policy-enforced `tUSD8` treasury & escrow smart contract built specifically for **human-supervised autonomous AI agents** on QDay Aevum Testnet:

- **Scoped Agent Session Keys**: Per-transaction cap (`maxPerTx`), rolling 24-hour budget (`dailyLimit`), and hard session expiration (`expiresAt`).
- **On-Chain Merchant Allowlist**: Neutralizes prompt-injection address-hijacking attacks directly at the EVM layer (`MerchantNotAllowlisted`).
- **Human-in-the-Loop Approval Queue**: Payments above `humanApprovalThreshold` are automatically reserved in an on-chain queue (`PendingApproval`) until the human owner calls `approvePayment()` or `rejectPayment()`.
- **Delivery-Gated Task Escrow**: Agents can lock `tUSD8` into time-locked escrows (`createEscrow` / `releaseEscrow` / `refundExpiredEscrow`) for agent-to-agent or bounty settlements.
- **Instant Kill-Switch**: One-click `revokeAgent(agent)` or global `setPaused(true)` immediately halts compromised keys.
- **Immutable Audit Trail**: Every settlement writes a queryable `PaymentReceipt` and indexed `AgentPaymentExecuted` event with `invoiceRef` and human-readable `memo`.

## Architecture

```mermaid
flowchart LR
    H["Human Owner"] -->|"deposit tUSD8 & set policy"| V["AevumGuardVault (Chain 44005)"]
    A["AI Agent Session Key"] -->|"agentPay(merchant, amount, invoiceRef)"| V
    V -->|"Checks: active, expiry, allowlist, maxPerTx, 24h cap"| G{"<= Human Threshold?"}
    G -->|"Yes (Low Risk)"| M["Merchant receives tUSD8 + On-Chain Receipt"]
    G -->|"No (High Value)"| Q["PendingApproval Escrow Queue"]
    H -->|"approvePayment / rejectPayment"| Q
    Q -->|"Approved"| M
    V -->|"Attack / Unapproved Payee"| X["REVERT: MerchantNotAllowlisted"]
```

## QDay Aevum Testnet Parameters

| Parameter | Value |
| :--- | :--- |
| **Network** | QDay Aevum Testnet |
| **Chain ID** | `44005` (`0xABE5`) |
| **RPC URL** | `https://rpc-test.qday.info` |
| **Explorer** | `https://explorer-test.qday.info` |
| **Testnet Stablecoin (`tUSD8`, 6 decimals)** | `0x456569838f1d43009A91ebA4263147Afd7233483` |
| **Deployed `AevumGuardVault`** | [`0x5ab27db76be3582db7f81569427c386bfa0bbf6e`](https://explorer-test.qday.info/address/0x5ab27db76be3582db7f81569427c386bfa0bbf6e) |
| **Live Interactive Demo** | [https://aisuyue.github.io/aevum-guard/](https://aisuyue.github.io/aevum-guard/) |

## Verified On-Chain Testnet Activity (QDay Aevum Chain `44005`)

- **Vault Deployment Tx:** [`0x26de4ca4...8e104eb`](https://explorer-test.qday.info/tx/0x26de4ca4dcfab003f0d3d63033076a3263c9491e09fa08f2af87f32dd8e104eb)
- **Scoped Agent Session Policy Tx** (`maxPerTx=5 tUSD8`, `dailyLimit=25 tUSD8`, `humanApprovalThreshold=2 tUSD8`, `allowlist=true`): [`0xf3d39372...7e5bea7a`](https://explorer-test.qday.info/tx/0xf3d39372fb4d5757a486a5d4e666b3951b6fe0714723e6ea5169be017e5bea7a)
- **Merchant Allowlist (Prompt-Injection Firewall) Tx:** [`0x9d5f7910...80efe7e`](https://explorer-test.qday.info/tx/0x9d5f79102f8b91c7ed2fe14eb30e4af1783c9cc5b448d7724ead0af8980efe7e)

## Quickstart & Local Verification

```bash
# 1. Install dependencies
npm install

# 2. Run the full 8-test unit & adversarial security suite
npx hardhat test

# 3. Deploy to QDay Aevum Testnet
cp .env.example .env   # set DEPLOYER_PRIVATE_KEY (testnet-only wallet with tQDAY)
npx hardhat run scripts/deploy.js --network aevum

# 4. Run end-to-end live testnet flow (deposit -> instant pay -> blocked attack -> human approval)
npx hardhat run scripts/demo-flow.js --network aevum
```

## Threat Model & Security Controls

| Threat Vector | On-Chain Defense in `AevumGuardVault` |
| :--- | :--- |
| Prompt-injection payee swap | `enforceAllowlist` reverts with `MerchantNotAllowlisted` |
| Runaway agent loop | `maxPerTx` + rolling 24h `dailyLimit` (`ExceedsPerTxLimit` / `ExceedsDailyLimit`) |
| Stolen long-lived agent key | Automatic `expiresAt` cutoff + 1-tx `revokeAgent()` kill-switch |
| High-value unauthorized drain | `humanApprovalThreshold` routes tx to `PendingApproval` queue |
| Reentrancy / non-standard ERC-20 | Custom `nonReentrant` lock + low-level `_safeTransfer` / `_safeTransferFrom` |

## License
MIT

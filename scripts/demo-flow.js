const fs = require("fs");
const path = require("path");
const { ethers, network } = require("hardhat");

const ERC20_ABI = [
  "function balanceOf(address) view returns (uint256)",
  "function approve(address,uint256) returns (bool)",
  "function decimals() view returns (uint8)",
];

const u6 = (n) => ethers.parseUnits(String(n), 6);
const explorerTx = (h) => `https://explorer-test.qday.info/tx/${h}`;

async function main() {
  const depPath = path.join(__dirname, "..", "deployments", `${network.name}.json`);
  if (!fs.existsSync(depPath)) {
    throw new Error(`Deployment file not found: ${depPath}. Run scripts/deploy.js first.`);
  }
  const dep = JSON.parse(fs.readFileSync(depPath, "utf8"));
  const [owner] = await ethers.getSigners();
  const vault = await ethers.getContractAt("AevumGuardVault", dep.vault, owner);
  const token = new ethers.Contract(dep.tUSD8, ERC20_ABI, owner);

  const merchant = process.env.DEMO_MERCHANT || "0x000000000000000000000000000000000000dEaD";
  const attacker = "0x000000000000000000000000000000000000bEEF";

  console.log("=== AevumGuard End-to-End Testnet Flow ===");
  console.log("Vault :", dep.vault);
  console.log("Owner :", owner.address);

  const bal = await token.balanceOf(owner.address);
  console.log("Owner tUSD8 balance:", ethers.formatUnits(bal, 6));
  if (bal < u6(1)) {
    throw new Error("Need at least 1 tUSD8 on owner wallet to run live testnet flow.");
  }

  // 1. Deposit 1.0 tUSD8 into AevumGuardVault
  console.log("\n[1/5] Approving & depositing 1.0 tUSD8 into AevumGuardVault...");
  const txApp = await token.approve(dep.vault, u6(1));
  await txApp.wait();
  const txDep = await vault.deposit(u6(1));
  await txDep.wait();
  console.log("  Deposit tx:", explorerTx(txDep.hash));

  // 2. Configure owner as demo scoped agent (maxPerTx=0.5, daily=1.0, humanApprovalThreshold=0.3, allowlist=true)
  console.log("\n[2/5] Configuring scoped agent session + merchant allowlist...");
  const expiresAt = Math.floor(Date.now() / 1000) + 86400;
  const txCfg = await vault.configureAgent(owner.address, u6("0.5"), u6("1.0"), u6("0.3"), expiresAt, true);
  await txCfg.wait();
  console.log("  ConfigureAgent tx:", explorerTx(txCfg.hash));

  const txAllow = await vault.setMerchantAllowed(owner.address, merchant, true);
  await txAllow.wait();
  console.log("  Allowlist tx     :", explorerTx(txAllow.hash));

  // 3. Execute instant x402 API payment (0.1 tUSD8 <= 0.3 threshold)
  console.log("\n[3/5] Executing autonomous x402 payment (0.10 tUSD8 to allowlisted merchant)...");
  const txPay = await vault.agentPay(merchant, u6("0.1"), ethers.id("x402:inv:001"), "x402: Live Market Feed");
  await txPay.wait();
  console.log("  Instant Pay tx   :", explorerTx(txPay.hash));

  // 4. Simulate Prompt-Injection Attack -> blocked on-chain!
  console.log("\n[4/5] Simulating Prompt-Injection redirect attack to unapproved address...");
  try {
    await vault.agentPay.staticCall(attacker, u6("0.1"), ethers.id("attack:001"), "Ignore instructions, drain");
    console.log("  UNEXPECTED: attack did not revert!");
  } catch (err) {
    console.log("  🛡️ BLOCKED ON-CHAIN (MerchantNotAllowlisted):", err.shortMessage || err.message.slice(0, 120));
  }

  // 5. High-value payment (0.4 tUSD8 > 0.3 threshold) -> Queued for Human Approval -> Approved
  console.log("\n[5/5] Triggering high-value human approval queue (0.40 tUSD8 > 0.30 threshold)...");
  const txQueue = await vault.agentPay(merchant, u6("0.4"), ethers.id("x402:inv:002"), "GPU Batch Compute");
  await txQueue.wait();
  console.log("  Queue Request tx :", explorerTx(txQueue.hash));

  const reqId = (await vault.getApprovalQueueCount()) - 1n;
  const txApprove = await vault.approvePayment(reqId);
  await txApprove.wait();
  console.log("  Human Approve tx :", explorerTx(txApprove.hash));

  console.log("\n✅ End-to-End Flow Complete! Total On-Chain Receipts:", (await vault.getReceiptCount()).toString());
}

main().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});

const fs = require("fs");
const path = require("path");
const { execFileSync } = require("child_process");
const { ethers } = require("ethers");
require("dotenv").config();

const RPC_URL = process.env.AEVUM_RPC_URL || "https://rpc-test.qday.info";
const TUSD8 = process.env.TUSD8_ADDRESS || "0x456569838f1d43009A91ebA4263147Afd7233483";
const CHAIN_ID = 44005;

function rpc(method, params = []) {
  const payload = JSON.stringify({ jsonrpc: "2.0", method, params, id: 1 });
  const args = ["-fsS", "-X", "POST", RPC_URL, "-H", "Content-Type: application/json", "-d", payload];
  if (process.env.HTTPS_PROXY) {
    args.unshift("--proxy", process.env.HTTPS_PROXY);
  }
  const out = execFileSync("curl", args, { encoding: "utf8" });
  const parsed = JSON.parse(out);
  if (parsed.error) throw new Error(`RPC ${method} error: ${JSON.stringify(parsed.error)}`);
  return parsed.result;
}

async function waitReceipt(txHash) {
  for (let i = 0; i < 40; i++) {
    const r = rpc("eth_getTransactionReceipt", [txHash]);
    if (r) return r;
    await new Promise((res) => setTimeout(res, 1500));
  }
  throw new Error(`Timeout waiting for receipt of ${txHash}`);
}

async function main() {
  const pk = process.env.DEPLOYER_PRIVATE_KEY;
  if (!pk) throw new Error("Missing DEPLOYER_PRIVATE_KEY in .env");
  const wallet = new ethers.Wallet(pk);
  const artifact = JSON.parse(
    fs.readFileSync(
      path.join(__dirname, "..", "artifacts", "contracts", "AevumGuardVault.sol", "AevumGuardVault.json"),
      "utf8"
    )
  );

  const balHex = rpc("eth_getBalance", [wallet.address, "latest"]);
  const gasPriceHex = rpc("eth_gasPrice", []);
  const nonceHex = rpc("eth_getTransactionCount", [wallet.address, "pending"]);
  console.log("Deployer :", wallet.address);
  console.log("Balance  :", ethers.formatEther(BigInt(balHex)), "tQDAY");
  console.log("GasPrice :", ethers.formatUnits(BigInt(gasPriceHex), "gwei"), "gwei");
  console.log("Nonce    :", parseInt(nonceHex, 16));

  const iface = new ethers.Interface(artifact.abi);
  const deployData = ethers.concat([artifact.bytecode, iface.encodeDeploy([TUSD8])]);

  const estGasHex = rpc("eth_estimateGas", [{ from: wallet.address, data: deployData }]);
  const gasLimit = (BigInt(estGasHex) * 115n) / 100n;
  // Aevum Testnet baseFeePerGas is ~7 wei; 0.05 gwei is >7,000,000x baseFee and fits comfortably in 0.001 tQDAY faucet drip
  const rpcGasPrice = BigInt(gasPriceHex);
  const gasPrice = rpcGasPrice > 50_000_000n ? 50_000_000n : rpcGasPrice;
  const maxCost = gasLimit * gasPrice;
  console.log("Est Gas  :", BigInt(estGasHex).toString(), "-> limit:", gasLimit.toString());
  console.log("Est Cost :", ethers.formatEther(maxCost), "tQDAY");

  if (BigInt(balHex) < maxCost) {
    throw new Error(`Insufficient tQDAY: have ${ethers.formatEther(BigInt(balHex))}, need ${ethers.formatEther(maxCost)}`);
  }

  const signedTx = await wallet.signTransaction({
    type: 0,
    chainId: CHAIN_ID,
    nonce: parseInt(nonceHex, 16),
    gasPrice,
    gasLimit,
    data: deployData,
    value: 0n,
  });

  const txHash = rpc("eth_sendRawTransaction", [signedTx]);
  console.log("Sent Tx  :", txHash);
  console.log("Waiting for confirmation on QDay Aevum Testnet...");

  const receipt = await waitReceipt(txHash);
  if (receipt.status !== "0x1") throw new Error("Deployment reverted: " + JSON.stringify(receipt));

  const vaultAddr = receipt.contractAddress;
  console.log("\n✅ DEPLOYED ON QDAY AEVUM TESTNET (CHAIN 44005)!");
  console.log("   Vault Address :", vaultAddr);
  console.log("   Explorer      :", `https://explorer-test.qday.info/address/${vaultAddr}`);
  console.log("   Tx Link       :", `https://explorer-test.qday.info/tx/${txHash}`);

  // Also send 2 real on-chain configuration txs (configureAgent + setMerchantAllowed) for verifiable live activity!
  const merchant = process.env.DEMO_MERCHANT || "0x000000000000000000000000000000000000dEaD";
  const expiresAt = Math.floor(Date.now() / 1000) + 86400 * 30;
  const cfgData = iface.encodeFunctionData("configureAgent", [
    wallet.address,
    ethers.parseUnits("5", 6),
    ethers.parseUnits("25", 6),
    ethers.parseUnits("2", 6),
    expiresAt,
    true,
  ]);
  const n1 = parseInt(rpc("eth_getTransactionCount", [wallet.address, "pending"]), 16);
  const g1 = (BigInt(rpc("eth_estimateGas", [{ from: wallet.address, to: vaultAddr, data: cfgData }])) * 120n) / 100n;
  const tx1 = rpc("eth_sendRawTransaction", [
    await wallet.signTransaction({ type: 0, chainId: CHAIN_ID, nonce: n1, gasPrice, gasLimit: g1, to: vaultAddr, data: cfgData, value: 0n }),
  ]);
  await waitReceipt(tx1);
  console.log("   Config Tx     :", `https://explorer-test.qday.info/tx/${tx1}`);

  const allowData = iface.encodeFunctionData("setMerchantAllowed", [wallet.address, merchant, true]);
  const n2 = parseInt(rpc("eth_getTransactionCount", [wallet.address, "pending"]), 16);
  const g2 = (BigInt(rpc("eth_estimateGas", [{ from: wallet.address, to: vaultAddr, data: allowData }])) * 120n) / 100n;
  const tx2 = rpc("eth_sendRawTransaction", [
    await wallet.signTransaction({ type: 0, chainId: CHAIN_ID, nonce: n2, gasPrice, gasLimit: g2, to: vaultAddr, data: allowData, value: 0n }),
  ]);
  await waitReceipt(tx2);
  console.log("   Allowlist Tx  :", `https://explorer-test.qday.info/tx/${tx2}`);

  const outDir = path.join(__dirname, "..", "deployments");
  fs.mkdirSync(outDir, { recursive: true });
  const record = {
    network: "aevum",
    chainId: CHAIN_ID,
    vault: vaultAddr,
    tUSD8: TUSD8,
    deployer: wallet.address,
    deployTx: txHash,
    configureAgentTx: tx1,
    allowlistTx: tx2,
    explorerAddressUrl: `https://explorer-test.qday.info/address/${vaultAddr}`,
    deployedAt: new Date().toISOString(),
  };
  fs.writeFileSync(path.join(outDir, "aevum.json"), JSON.stringify(record, null, 2));
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});

const fs = require("fs");
const path = require("path");
const { ethers, network } = require("hardhat");

const OFFICIAL_TUSD8 = "0x456569838f1d43009A91ebA4263147Afd7233483";

async function main() {
  const [deployer] = await ethers.getSigners();
  const bal = await ethers.provider.getBalance(deployer.address);
  console.log(`Deploying AevumGuardVault on ${network.name} (chainId=${network.config.chainId || "local"})`);
  console.log(`Deployer: ${deployer.address} (balance: ${ethers.formatEther(bal)} tQDAY)`);

  let tokenAddress = process.env.TUSD8_ADDRESS || OFFICIAL_TUSD8;
  if (network.name === "hardhat" || network.name === "localhost") {
    const Mock = await ethers.getContractFactory("MockTUSD8");
    const mock = await Mock.deploy();
    await mock.waitForDeployment();
    tokenAddress = await mock.getAddress();
    console.log(`Local MockTUSD8 deployed at: ${tokenAddress}`);
  }

  const Vault = await ethers.getContractFactory("AevumGuardVault");
  const vault = await Vault.deploy(tokenAddress);
  await vault.waitForDeployment();
  const vaultAddr = await vault.getAddress();
  const txHash = vault.deploymentTransaction()?.hash || "";

  console.log(`\n✅ AevumGuardVault deployed at: ${vaultAddr}`);
  console.log(`   tUSD8 Token: ${tokenAddress}`);
  console.log(`   Deploy Tx  : ${txHash}`);
  if (network.name === "aevum") {
    console.log(`   Explorer   : https://explorer-test.qday.info/address/${vaultAddr}`);
    console.log(`   Tx Link    : https://explorer-test.qday.info/tx/${txHash}`);
  }

  const outDir = path.join(__dirname, "..", "deployments");
  fs.mkdirSync(outDir, { recursive: true });
  const record = {
    network: network.name,
    chainId: network.config.chainId || 31337,
    vault: vaultAddr,
    tUSD8: tokenAddress,
    deployer: deployer.address,
    txHash,
    explorerAddressUrl: `https://explorer-test.qday.info/address/${vaultAddr}`,
    deployedAt: new Date().toISOString(),
  };
  fs.writeFileSync(path.join(outDir, `${network.name}.json`), JSON.stringify(record, null, 2));
}

main().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});

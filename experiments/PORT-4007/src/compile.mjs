import { readFileSync } from "node:fs";
import solc from "solc";

/** Compile the original fixture contracts; returns { ContractName: runtimeHex }. */
export function compileFixtures() {
  const input = {
    language: "Solidity",
    sources: { "W.sol": { content: readFileSync(new URL("../fixtures/Workloads.sol", import.meta.url), "utf8") } },
    settings: { optimizer: { enabled: true, runs: 200 }, evmVersion: "cancun", outputSelection: { "*": { "*": ["evm.deployedBytecode.object"] } } },
  };
  const out = JSON.parse(solc.compile(JSON.stringify(input)));
  const fatal = (out.errors ?? []).filter((e) => e.severity === "error");
  if (fatal.length) throw new Error(fatal.map((e) => e.formattedMessage).join("\n"));
  return Object.fromEntries(Object.entries(out.contracts["W.sol"]).map(([n, c]) => [n, `0x${c.evm.deployedBytecode.object}`]));
}

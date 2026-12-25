// Regenerates contracts.json. Needs `solc@0.8.30` resolvable from SOLC_DIR (a folder with node_modules).
import fs from "node:fs";
import { createRequire } from "node:module";
const solc = createRequire(`${process.env.SOLC_DIR ?? process.cwd()}/`)("solc");
const here = new URL("./", import.meta.url);
const input = {
  language: "Solidity",
  sources: { "Payroll.sol": { content: fs.readFileSync(new URL("Payroll.sol", here), "utf8") } },
  settings: {
    optimizer: { enabled: true, runs: 200 }, metadata: { appendCBOR: false, bytecodeHash: "none" },
    outputSelection: { "*": { "*": ["evm.deployedBytecode.object", "evm.methodIdentifiers", "storageLayout"] } },
  },
};
const out = JSON.parse(solc.compile(JSON.stringify(input)));
for (const e of out.errors ?? []) if (e.severity === "error") throw new Error(e.formattedMessage);
/** Keys: "slot", "slot@byte" for packed variables, "slot[]@byte" for struct members behind a mapping. */
function slotNames({ storage, types }) {
  const names = {};
  const key = (slot, offset) => (offset === 0 ? slot : `${slot}@${offset}`);
  for (const v of storage) {
    names[key(v.slot, v.offset)] = v.label;
    const members = types?.[types?.[v.type]?.value]?.members ?? [];
    for (const m of members) names[key(`${v.slot}[]`, m.offset)] = m.label;
  }
  return names;
}
const result = {};
for (const [name, c] of Object.entries(out.contracts["Payroll.sol"])) {
  result[name] = {
    code: `0x${c.evm.deployedBytecode.object}`, methods: c.evm.methodIdentifiers,
    slots: slotNames(c.storageLayout),
  };
}
fs.writeFileSync(new URL("contracts.json", here), `${JSON.stringify(result, null, 2)}\n`);

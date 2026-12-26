// Pages uses the same 32-byte public key and 64-byte signature as the release Mac.
import { subtle } from "node:crypto";
import { readFileSync } from "node:fs";

const input = readFileSync(0);
if (process.argv.length !== 3 || input.length !== 96) process.exit(1);
const key = await subtle.importKey("raw", input.subarray(0, 32), "Ed25519", false, ["verify"]);
if (!await subtle.verify("Ed25519", key, input.subarray(32), readFileSync(process.argv[2]))) {
  process.exitCode = 1;
}

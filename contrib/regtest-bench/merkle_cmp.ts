// merkle_cmp.ts <reqs-dir> <rpc-url> <cookie-file> <name=httpPort,electrumPort>...
// Fetches every merkle proof of the benchmark's request sets from each server,
// compares them field by field, and folds each to the block's merkle root as
// Bitcoin Core reports it.
import { connect } from "node:net";
import { createHash } from "node:crypto";
const [K, rpcUrl, cookieFile, ...specs] = process.argv.slice(2);
const cookie = (await Bun.file(cookieFile).text()).trim();
const servers = specs.map((s) => { const [name, ports] = s.split("="); const [h, e] = ports.split(","); return { name, http: Number(h), el: Number(e) }; });
async function rpc(method: string, params: unknown[]) {
  const r = await fetch(rpcUrl, { method: "POST", headers: { Authorization: "Basic " + btoa(cookie) }, body: JSON.stringify({ id: 1, method, params }) });
  const j: any = await r.json();
  if (j.error) throw new Error(JSON.stringify(j.error));
  return j.result;
}
const sha256d = (b: Buffer) => createHash("sha256").update(createHash("sha256").update(b).digest()).digest();
const rev = (hex: string) => Buffer.from(hex, "hex").reverse();
function fold(txid: string, branch: string[], pos: number): string {
  let acc = rev(txid);
  for (const sib of branch) {
    const s = rev(sib);
    acc = pos & 1 ? sha256d(Buffer.concat([s, acc])) : sha256d(Buffer.concat([acc, s]));
    pos >>= 1;
  }
  return Buffer.from(acc).reverse().toString("hex");
}
const roots = new Map<number, string>();
async function rootAt(height: number) {
  if (!roots.has(height)) {
    const hash = await rpc("getblockhash", [height]);
    roots.set(height, (await rpc("getblockheader", [hash])).merkleroot);
  }
  return roots.get(height)!;
}
function electrum(port: number, lines: string[]): Promise<any[]> {
  return new Promise((resolve, reject) => {
    const sock = connect({ host: "127.0.0.1", port });
    let buf = ""; const out: any[] = [];
    sock.on("connect", () => sock.write(lines[0] + "\n"));
    sock.on("data", (d) => {
      buf += d.toString(); let nl: number;
      while ((nl = buf.indexOf("\n")) >= 0) {
        out.push(JSON.parse(buf.slice(0, nl))); buf = buf.slice(nl + 1);
        if (out.length === lines.length) { sock.end(); resolve(out); } else sock.write(lines[out.length] + "\n");
      }
    });
    sock.on("error", reject);
  });
}
let bad = 0, checked = 0;
const fail = (m: string) => { if (bad++ < 10) console.log("MISMATCH", m); };

// REST: /tx/<txid>/merkle-proof -> {block_height, merkle, pos}
const paths = (await Bun.file(`${K}/rest_merkle.txt`).text()).split("\n").filter(Boolean);
for (const p of paths) {
  const txid = p.split("/")[2];
  const got = await Promise.all(servers.map(async (s) => (await fetch(`http://127.0.0.1:${s.http}${p}`)).json() as any));
  const ref = got[0];
  for (let i = 0; i < servers.length; i++) {
    const g = got[i];
    if (g.block_height !== ref.block_height || g.pos !== ref.pos || JSON.stringify(g.merkle) !== JSON.stringify(ref.merkle)) fail(`REST ${txid}: ${servers[i].name} differs from ${servers[0].name}`);
    if (fold(txid, g.merkle, g.pos) !== (await rootAt(g.block_height))) fail(`REST ${txid}: ${servers[i].name}'s proof does not fold to the block's merkle root`);
  }
  checked++;
}
console.log(`REST: ${checked} proofs from ${servers.length} servers`);

// Electrum: blockchain.transaction.get_merkle [txid, height] -> {block_height, merkle, pos}
const lines = (await Bun.file(`${K}/el_merkle.txt`).text()).split("\n").filter(Boolean);
const answers = await Promise.all(servers.map((s) => electrum(s.el, lines)));
let el = 0;
for (let k = 0; k < lines.length; k++) {
  const txid = JSON.parse(lines[k]).params[0];
  const ref = answers[0][k].result;
  for (let i = 0; i < servers.length; i++) {
    const g = answers[i][k].result;
    if (!g) { fail(`Electrum ${txid}: ${servers[i].name} returned ${JSON.stringify(answers[i][k]).slice(0, 120)}`); continue; }
    if (g.block_height !== ref.block_height || g.pos !== ref.pos || JSON.stringify(g.merkle) !== JSON.stringify(ref.merkle)) fail(`Electrum ${txid}: ${servers[i].name} differs from ${servers[0].name}`);
    if (fold(txid, g.merkle, g.pos) !== (await rootAt(g.block_height))) fail(`Electrum ${txid}: ${servers[i].name}'s proof does not fold to the block's merkle root`);
  }
  el++;
}
console.log(`Electrum: ${el} proofs from ${servers.length} servers`);
const positions = answers[0].map((a) => a.result.pos), sizes = answers[0].map((a) => a.result.merkle.length);
console.log(`positions ${Math.min(...positions)}..${Math.max(...positions)}, branch lengths ${Math.min(...sizes)}..${Math.max(...sizes)}, ${roots.size} distinct blocks`);
console.log(bad ? `${bad} MISMATCHES` : "all proofs identical across servers and valid against Bitcoin Core's merkle roots");
process.exit(bad ? 1 : 0);

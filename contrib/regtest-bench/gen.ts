// Regtest chain generator for the index benchmark.
//
// Target (hematite's README): 1,500 blocks, ~2.9 million transactions,
// ~670 MB of block data. Every output is a P2WSH whose witness script needs
// no signature (<id> DROP <pad> DROP TRUE), so blocks can be built without a
// wallet and handed to the node with `generateblock`, which validates them.
//
//   bun gen.ts <rpc-url> <cookie-file> <out-manifest.json>

const [rpcUrl, cookieFile, manifestPath] = process.argv.slice(2);
const cookie = (await Bun.file(cookieFile).text()).trim();
const auth = "Basic " + Buffer.from(cookie).toString("base64");

async function rpc(method: string, params: unknown[]): Promise<any> {
  const res = await fetch(rpcUrl, {
    method: "POST",
    headers: { authorization: auth, "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "1.0", id: 1, method, params }),
  });
  const j: any = await res.json();
  if (j.error) throw new Error(`${method}: ${JSON.stringify(j.error)}`);
  return j.result;
}

const sha256 = (b: Uint8Array) => new Uint8Array(new Bun.CryptoHasher("sha256").update(b).digest());
const dsha = (b: Uint8Array) => sha256(sha256(b));
const hex = (b: Uint8Array) => Buffer.from(b).toString("hex");
const rev = (b: Uint8Array) => Uint8Array.from(b).reverse();

// --- scripts -----------------------------------------------------------
const PAD = 80;
function witnessScript(id: number): Uint8Array {
  const s = new Uint8Array(1 + 4 + 1 + 2 + PAD + 1 + 1);
  s[0] = 4;
  new DataView(s.buffer).setUint32(1, id, true);
  s[5] = 0x75; // OP_DROP
  s[6] = 0x4c; // OP_PUSHDATA1
  s[7] = PAD;
  s[8 + PAD] = 0x75;
  s[9 + PAD] = 0x51; // OP_TRUE
  return s;
}
function spk(id: number): Uint8Array {
  const out = new Uint8Array(34);
  out[0] = 0x00;
  out[1] = 0x20;
  out.set(sha256(witnessScript(id)), 2);
  return out;
}

// bech32 (BIP-173) for the addresses the REST requests use.
const CH = "qpzry9x8gf2tvdw0s3jn54khce6mua7l";
function polymod(v: number[]): number {
  const G = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];
  let c = 1;
  for (const x of v) {
    const b = c >>> 25;
    c = ((c & 0x1ffffff) << 5) ^ x;
    for (let i = 0; i < 5; i++) if ((b >>> i) & 1) c ^= G[i];
  }
  return c;
}
function address(program: Uint8Array): string {
  const hrp = "bcrt";
  const data = [0];
  let acc = 0, bits = 0;
  for (const b of program) {
    acc = (acc << 8) | b;
    bits += 8;
    while (bits >= 5) {
      bits -= 5;
      data.push((acc >>> bits) & 31);
    }
  }
  if (bits) data.push((acc << (5 - bits)) & 31);
  const exp = [...hrp].map((c) => c.charCodeAt(0) >>> 5).concat([0], [...hrp].map((c) => c.charCodeAt(0) & 31));
  const pm = polymod(exp.concat(data, [0, 0, 0, 0, 0, 0])) ^ 1;
  const chk = [0, 1, 2, 3, 4, 5].map((i) => (pm >>> (5 * (5 - i))) & 31);
  return hrp + "1" + data.concat(chk).map((d) => CH[d]).join("");
}
const scripthashHex = (id: number) => hex(rev(sha256(spk(id)))); // Electrum's form

// --- transactions --------------------------------------------------------
type Out = { value: bigint; id: number };
type In = { txid: Uint8Array; vout: number; id: number }; // txid in internal byte order

function varint(n: number): number[] {
  if (n < 0xfd) return [n];
  if (n <= 0xffff) return [0xfd, n & 255, n >>> 8];
  return [0xfe, n & 255, (n >>> 8) & 255, (n >>> 16) & 255, n >>> 24];
}
function buildTx(ins: In[], outs: Out[]): { raw: Uint8Array; txid: Uint8Array } {
  const body: number[] = [];
  const push = (a: ArrayLike<number>) => { for (let i = 0; i < a.length; i++) body.push(a[i]); };
  const insPart: number[] = [];
  insPart.push(...varint(ins.length));
  for (const i of ins) {
    for (const b of i.txid) insPart.push(b);
    insPart.push(i.vout & 255, (i.vout >>> 8) & 255, (i.vout >>> 16) & 255, i.vout >>> 24);
    insPart.push(0, 0xff, 0xff, 0xff, 0xff);
  }
  const outsPart: number[] = [];
  outsPart.push(...varint(outs.length));
  for (const o of outs) {
    let v = o.value;
    for (let k = 0; k < 8; k++) { outsPart.push(Number(v & 255n)); v >>= 8n; }
    outsPart.push(34);
    for (const b of spk(o.id)) outsPart.push(b);
  }
  const wit: number[] = [];
  for (const i of ins) {
    const ws = witnessScript(i.id);
    wit.push(1, ws.length);
    for (const b of ws) wit.push(b);
  }
  const ver = [2, 0, 0, 0], lock = [0, 0, 0, 0];
  const stripped = Uint8Array.from([...ver, ...insPart, ...outsPart, ...lock]);
  push(ver); push([0, 1]); push(insPart); push(outsPart); push(wit); push(lock);
  return { raw: Uint8Array.from(body), txid: dsha(stripped) };
}

// --- plan ---------------------------------------------------------------
const BLOCKS = 1500;
const TXS_PER_BLOCK = 2075;
const MATURITY_BLOCKS = 101;
const FEE = 200n;
const PAY = 1000n;

// Script id ranges.
const ID_COINBASE = 1;
const ID_BUSY = 2;
const ID_MEDIUM0 = 1000, N_MEDIUM = 1000; // "hundreds of entries" each
const ID_NORMAL0 = 10_000, N_NORMAL = 600_000; // a handful of entries each
let nextHot = 1_000_000; // change scripts: funded once, spent once

let seed = 0x9e3779b9;
function rnd(): number { // xorshift32, deterministic
  seed ^= seed << 13; seed >>>= 0;
  seed ^= seed >>> 17;
  seed ^= seed << 5; seed >>>= 0;
  return seed / 4294967296;
}

const t0 = Date.now();
const cbDesc = `raw(${hex(spk(ID_COINBASE))})`;
let height = (await rpc("getblockcount", [])) as number;
if (height !== 0) throw new Error(`chain is not empty (height ${height})`);

for (let i = 0; i < MATURITY_BLOCKS; i++) await rpc("generateblock", [cbDesc, []]);
height = MATURITY_BLOCKS;

// Fan the first coinbase out into the hot set.
const b1 = await rpc("getblock", [await rpc("getblockhash", [1]), 2]);
const cbTxid = rev(Buffer.from(b1.tx[0].txid, "hex"));
const cbValue = BigInt(Math.round(b1.tx[0].vout[0].value * 1e8));
const each = (cbValue - 100_000n) / BigInt(TXS_PER_BLOCK);
let hot: { txid: Uint8Array; vout: number; id: number; value: bigint }[] = [];
{
  const outs: Out[] = [];
  for (let i = 0; i < TXS_PER_BLOCK; i++) outs.push({ value: each, id: nextHot + i });
  const tx = buildTx([{ txid: cbTxid, vout: 0, id: ID_COINBASE }], outs);
  await rpc("generateblock", [cbDesc, [hex(tx.raw)]]);
  height++;
  for (let i = 0; i < TXS_PER_BLOCK; i++) hot.push({ txid: tx.txid, vout: i, id: nextHot + i, value: each });
  nextHot += TXS_PER_BLOCK;
}

const sampleTxids: { txid: string; height: number }[] = [];
let txCount = 1 + height;
while (height < BLOCKS) {
  const raws: string[] = [];
  const next: typeof hot = [];
  for (const h of hot) {
    const r = rnd();
    let dest: number;
    if (r < 0.01) dest = ID_BUSY;
    else if (r < 0.11) dest = ID_MEDIUM0 + Math.floor(rnd() * N_MEDIUM);
    else dest = ID_NORMAL0 + Math.floor(rnd() * N_NORMAL);
    const change = h.value - PAY - FEE;
    const cid = nextHot++;
    const tx = buildTx([{ txid: h.txid, vout: h.vout, id: h.id }], [{ value: change, id: cid }, { value: PAY, id: dest }]);
    raws.push(hex(tx.raw));
    next.push({ txid: tx.txid, vout: 0, id: cid, value: change });
    if (rnd() < 0.002) sampleTxids.push({ txid: hex(rev(tx.txid)), height: height + 1 });
  }
  await rpc("generateblock", [cbDesc, raws]);
  hot = next;
  height++;
  txCount += raws.length + 1;
  if (height % 100 === 0) console.log(`height ${height}, ${txCount} txs, ${((Date.now() - t0) / 1000).toFixed(0)}s`);
}

const pick = (base: number, n: number, k: number) =>
  Array.from({ length: k }, (_, i) => base + Math.floor((i * n) / k)).map((id) => ({
    id,
    address: address(sha256(witnessScript(id))),
    scripthash: scripthashHex(id),
  }));

await Bun.write(
  manifestPath,
  JSON.stringify({
    blocks: height,
    txs: txCount,
    busy: pick(ID_BUSY, 1, 1)[0],
    medium: pick(ID_MEDIUM0, N_MEDIUM, 200),
    normal: pick(ID_NORMAL0, N_NORMAL, 20000),
    txids: sampleTxids,
  }),
);
console.log(`done: ${height} blocks, ${txCount} txs in ${((Date.now() - t0) / 1000).toFixed(0)}s`);

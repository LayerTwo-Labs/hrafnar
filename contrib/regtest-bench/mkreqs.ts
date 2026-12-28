// Request files for lt, from the chain manifest. bun mkreqs.ts <manifest> <rpc-url> <cookie-file> <outdir>
const [mp, rpcUrl, cookieFile, out] = process.argv.slice(2);
const m: any = await Bun.file(mp).json();
const auth = "Basic " + Buffer.from((await Bun.file(cookieFile).text()).trim()).toString("base64");
async function rpc(method: string, params: unknown[]) {
  const r = await fetch(rpcUrl, { method: "POST", headers: { authorization: auth }, body: JSON.stringify({ id: 1, method, params }) });
  return ((await r.json()) as any).result;
}
const N = 2000;
const txs = m.txids.slice(0, N);
const normal = m.normal.slice(0, N);
const medium = m.medium;
const busy = [m.busy];
const hashes: string[] = [];
for (let h = 200; h <= 1400; h += 12) hashes.push(await rpc("getblockhash", [h]));
const e = (method: string, params: unknown[]) => JSON.stringify({ id: 1, method, params });
const files: Record<string, string[]> = {
  "rest_tx": txs.map((t: any) => `/tx/${t.txid}`),
  "rest_merkle": txs.map((t: any) => `/tx/${t.txid}/merkle-proof`),
  "rest_address": normal.map((a: any) => `/address/${a.address}`),
  "rest_address_txs": normal.map((a: any) => `/address/${a.address}/txs`),
  "rest_address_utxo": normal.map((a: any) => `/address/${a.address}/utxo`),
  "rest_busy": busy.map((a: any) => `/address/${a.address}`),
  "rest_busy_txs": busy.map((a: any) => `/address/${a.address}/txs`),
  "rest_busy_utxo": busy.map((a: any) => `/address/${a.address}/utxo`),
  "rest_block_txs": hashes.map((h) => `/block/${h}/txs`),
  "rest_tip": ["/blocks/tip/height"],
  "el_tx": txs.map((t: any) => e("blockchain.transaction.get", [t.txid])),
  "el_merkle": txs.map((t: any) => e("blockchain.transaction.get_merkle", [t.txid, t.height])),
  "el_balance": normal.map((a: any) => e("blockchain.scripthash.get_balance", [a.scripthash])),
  "el_history": normal.map((a: any) => e("blockchain.scripthash.get_history", [a.scripthash])),
  "el_history_medium": medium.map((a: any) => e("blockchain.scripthash.get_history", [a.scripthash])),
  "el_unspent_medium": medium.map((a: any) => e("blockchain.scripthash.listunspent", [a.scripthash])),
  "el_balance_busy": busy.map((a: any) => e("blockchain.scripthash.get_balance", [a.scripthash])),
};
for (const [k, v] of Object.entries(files)) await Bun.write(`${out}/${k}.txt`, v.join("\n") + "\n");
console.log(Object.entries(files).map(([k, v]) => `${k}:${v.length}`).join(" "));

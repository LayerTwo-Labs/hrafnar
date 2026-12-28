// One Electrum client subscribed to headers; mines N empty blocks and prints
// the time from the RPC call to the notification.  bun blk.ts <port> <rpc-url> <cookie> [n]
import { connect } from "node:net";
const [portS, rpcUrl, cookieFile, nS] = process.argv.slice(2);
const auth = "Basic " + Buffer.from((await Bun.file(cookieFile).text()).trim()).toString("base64");
async function rpc(method: string, params: unknown[]) {
  const r = await fetch(rpcUrl, { method: "POST", headers: { authorization: auth }, body: JSON.stringify({ id: 1, method, params }) });
  return ((await r.json()) as any).result;
}
let want = -1, got!: () => void, buf = "";
const sock = connect({ host: "127.0.0.1", port: Number(portS) });
await new Promise<void>((r) => sock.on("connect", () => r()));
sock.on("data", (d) => {
  buf += d.toString();
  let nl: number;
  while ((nl = buf.indexOf("\n")) >= 0) {
    const j = JSON.parse(buf.slice(0, nl)); buf = buf.slice(nl + 1);
    if (j.method === "blockchain.headers.subscribe" && j.params[0].height === want) got();
  }
});
sock.write(JSON.stringify({ id: 0, method: "blockchain.headers.subscribe", params: [] }) + "\n");
await Bun.sleep(500);
let h = await rpc("getblockcount", []);
const lat: number[] = [], rpcMs: number[] = [];
for (let i = 0; i < Number(nS ?? 10); i++) {
  want = ++h;
  const p = new Promise<void>((r) => (got = r));
  const t = performance.now(); console.log("rpc at", Date.now());
  const g = rpc("generateblock", ["raw(51)", []]).then(() => rpcMs.push(Math.round(performance.now() - t)));
  await Promise.race([p, Bun.sleep(20000).then(() => { throw new Error("no notification in 20s"); })]);
  lat.push(Math.round(performance.now() - t));
  await g; await Bun.sleep(400);
}
console.log("notify_ms", lat.join(" "), "| rpc_ms", rpcMs.join(" "));
process.exit(0);

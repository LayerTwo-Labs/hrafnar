// 1,800 Electrum clients, each subscribed to headers and 20 scripts; then
// empty blocks are mined and the time until every client has the new tip
// is measured.  bun clients.ts <electrum-port> <server-pid> <rpc-url> <cookie-file> <manifest>
import { connect } from "node:net";
const [portS, pidS, rpcUrl, cookieFile, mp] = process.argv.slice(2);
const N = 1800, SCRIPTS = 20;
const m: any = await Bun.file(mp).json();
const auth = "Basic " + Buffer.from((await Bun.file(cookieFile).text()).trim()).toString("base64");
async function rpc(method: string, params: unknown[]) {
  const r = await fetch(rpcUrl, { method: "POST", headers: { authorization: auth }, body: JSON.stringify({ id: 1, method, params }) });
  return ((await r.json()) as any).result;
}
const rss = () => Number(Bun.spawnSync(["ps", "-o", "rss=", "-p", pidS]).stdout.toString().trim()) / 1024;
const rssBefore = rss();

let ready = 0, tipSeen = 0, wantHeight = -1, tFirst = 0;
let allReady!: () => void, allTip!: () => void;
const readyP = new Promise<void>((r) => (allReady = r));
const t0 = performance.now();
for (let c = 0; c < N; c++) {
  const sock = connect({ host: "127.0.0.1", port: Number(portS) });
  let buf = "", answers = 0, sawTip = -1;
  sock.on("connect", () => {
    let out = JSON.stringify({ id: 0, method: "blockchain.headers.subscribe", params: [] }) + "\n";
    for (let s = 0; s < SCRIPTS; s++) {
      const sh = m.normal[(c * SCRIPTS + s) % m.normal.length].scripthash;
      out += JSON.stringify({ id: s + 1, method: "blockchain.scripthash.subscribe", params: [sh] }) + "\n";
    }
    sock.write(out);
  });
  sock.on("data", (d) => {
    buf += d.toString();
    let nl: number;
    while ((nl = buf.indexOf("\n")) >= 0) {
      const line = buf.slice(0, nl);
      buf = buf.slice(nl + 1);
      const j = JSON.parse(line);
      if (j.id !== undefined && j.id !== null) {
        if (++answers === SCRIPTS + 1 && ++ready === N) allReady();
      } else if (j.method === "blockchain.headers.subscribe") {
        const h = j.params[0].height;
        if (h === wantHeight && sawTip !== h) {
          sawTip = h;
          if (tipSeen === 0) tFirst = performance.now(); if (++tipSeen === N) allTip();
        }
      }
    }
  });
  sock.on("error", (e) => { console.error("socket error", String(e)); process.exit(1); });
}
await Promise.race([readyP, Bun.sleep(60000).then(() => { throw new Error(`only ${ready}/${N} clients subscribed after 60s`); })]);
const subscribeMs = performance.now() - t0;
await Bun.sleep(3000);
const rssWith = rss();

const lat: number[] = [];
let height = await rpc("getblockcount", []);
for (let i = 0; i < 3; i++) {
  wantHeight = ++height;
  tipSeen = 0;
  const p = new Promise<void>((r) => (allTip = r));
  const t = performance.now(); console.error("CLIENT gen", (Date.now() % 100000000).toFixed(1));
  await rpc("generateblock", ["raw(51)", []]);
  await Promise.race([p, Bun.sleep(60000).then(() => { throw new Error(`block ${wantHeight}: only ${tipSeen}/${N} clients notified after 60s`); })]);
  lat.push(performance.now() - t); console.error("first_ms", Math.round(tFirst - t), "all_ms", Math.round(performance.now() - t));
  await Bun.sleep(1500);
}
lat.sort((a, b) => a - b);
console.log(JSON.stringify({ clients: N, subscribe_ms: Math.round(subscribeMs), rss_before_mb: Math.round(rssBefore), rss_with_clients_mb: Math.round(rssWith), block_to_all_ms: lat.map((x) => Math.round(x)), median_ms: Math.round(lat[1]) }));
process.exit(0);

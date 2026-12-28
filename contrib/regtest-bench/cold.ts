// cold.ts <reqs-dir> <electrum-port>: time the first merkle proof for each block
// against a second and later ones. Start the server fresh first.
import { connect } from "node:net";
const reqs = process.argv[2];
const port = Number(process.argv[3]);
const lines = (await Bun.file(`${reqs}/el_merkle.txt`).text()).split("\n").filter(Boolean);
const seen = new Set<number>(); const firsts: string[] = [];
for (const l of lines) { const h = JSON.parse(l).params[1]; if (!seen.has(h)) { seen.add(h); firsts.push(l); } }
const sock = connect({ host: "127.0.0.1", port }); sock.setNoDelay(true);
await new Promise((r) => sock.on("connect", r));
let buf = ""; let waiter: (() => void) | null = null;
sock.on("data", (d) => { buf += d.toString(); if (buf.includes("\n")) { buf = ""; waiter?.(); } });
async function ask(l: string) { const t = Bun.nanoseconds(); const p = new Promise<void>((r) => (waiter = r)); sock.write(l + "\n"); await p; return (Bun.nanoseconds() - t) / 1000; }
for (let i = 0; i < 200; i++) await ask('{"id":0,"method":"server.ping","params":[]}');
const cold: number[] = [], warm: number[] = [];
for (const l of firsts) cold.push(await ask(l));
for (const l of firsts) warm.push(await ask(l));
const q = (a: number[], p: number) => [...a].sort((x, y) => x - y)[Math.floor(a.length * p)].toFixed(0);
console.log(`${firsts.length} blocks: first proof p50 ${q(cold, 0.5)} us, p90 ${q(cold, 0.9)}, p99 ${q(cold, 0.99)}; repeat p50 ${q(warm, 0.5)} us, p99 ${q(warm, 0.99)}`);
sock.end();

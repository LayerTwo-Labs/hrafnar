// same.ts <reqs-dir> <httpA> <elA> <httpB> <elB> [passes]: every benchmark request,
// sent to two servers, must get the same answer. Two passes compare first answers and
// then cached ones.
import { connect } from "node:net";
const [K, ha, ea, hb, eb, passesArg] = process.argv.slice(2);
const passes = Number(passesArg ?? 1);
function electrum(port: number, lines: string[]): Promise<string[]> {
  return new Promise((resolve, reject) => {
    const sock = connect({ host: "127.0.0.1", port: Number(port) });
    let buf = ""; const out: string[] = [];
    sock.on("connect", () => sock.write(lines[0] + "\n"));
    sock.on("data", (d) => { buf += d.toString(); let nl: number;
      while ((nl = buf.indexOf("\n")) >= 0) { out.push(buf.slice(0, nl)); buf = buf.slice(nl + 1);
        if (out.length === lines.length) { sock.end(); resolve(out); } else sock.write(lines[out.length] + "\n"); } });
    sock.on("error", reject);
  });
}
const files = ["rest_tx","rest_merkle","rest_address","rest_address_txs","rest_address_utxo","rest_busy","rest_busy_txs","rest_busy_utxo","rest_block_txs","el_tx","el_merkle","el_balance","el_history","el_history_medium","el_unspent_medium","el_balance_busy"];
let bad = 0, total = 0;
for (let pass = 0; pass < passes; pass++) for (const f of files) {
  let lines = (await Bun.file(`${K}/${f}.txt`).text()).split("\n").filter(Boolean);
  lines = [...new Set(lines)].slice(0, f.includes("busy") ? 3 : 400);
  let n = 0, diff = 0;
  if (f.startsWith("el_")) {
    const [a, b] = await Promise.all([electrum(Number(ea), lines), electrum(Number(eb), lines)]);
    for (let i = 0; i < lines.length; i++) { n++; if (a[i] !== b[i] || a[i].includes('"error"')) { diff++; if (bad++ < 5) console.log("DIFF", f, lines[i].slice(0, 100), "\n ", a[i].slice(0, 160), "\n ", b[i].slice(0, 160)); } }
  } else {
    for (const p of lines) {
      const [ra, rb] = await Promise.all([fetch(`http://127.0.0.1:${ha}${p}`), fetch(`http://127.0.0.1:${hb}${p}`)]);
      const [a, b] = [await ra.text(), await rb.text()];
      n++; if (a !== b || ra.status !== 200 || rb.status !== 200) { diff++; if (bad++ < 5) console.log("DIFF", f, p, ra.status, rb.status, "\n ", a.slice(0, 160), "\n ", b.slice(0, 160)); }
    }
  }
  total += n;
  console.log(`pass ${pass + 1} ${f}: ${n} requests, ${diff} differ`);
}
console.log(bad ? `${bad} DIFFERENCES` : `all ${total} answers identical`);
process.exit(bad ? 1 : 0);

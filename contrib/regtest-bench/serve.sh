#!/bin/bash
# serve.sh <label> <http-port> <electrum-port> <reqs-dir>
#
# Per request type: requests/second at 32 connections (median of five one-second
# runs) with that run's median and 99th-percentile latency, then latency with a
# single connection. Needs ./lt beside this script (cc -O2 -o lt lt.c -lpthread).
#
# Output: label type req/s errors bytes/req p50_us@32 p99_us@32 | p50_us@1 p99_us@1
set -u
here=$(cd "$(dirname "$0")" && pwd)
label=$1; http=$2; electrum=$3; reqs=$4
for f in rest_tx rest_merkle rest_address rest_address_txs rest_address_utxo rest_busy rest_busy_txs rest_busy_utxo rest_block_txs rest_tip el_tx el_merkle el_balance el_history el_history_medium el_unspent_medium el_balance_busy; do
  if [[ $f == rest_* ]]; then mode=http; port=$http; else mode=electrum; port=$electrum; fi
  "$here/lt" $mode $port 32 1 0.2 "$reqs/$f.txt" > /dev/null
  out=""
  for i in 1 2 3 4 5; do out="$out$("$here/lt" $mode $port 32 0.3 1 "$reqs/$f.txt")"$'\n'; done
  med=$(echo "$out" | grep . | sort -n | sed -n 3p)
  one=$("$here/lt" $mode $port 1 0.3 1 "$reqs/$f.txt" | awk '{print $4, $5}')
  echo "$label $f $med | $one"
done

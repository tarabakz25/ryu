#!/usr/bin/env bash
# Build tables over a grid of (min_count, k0, epsilon), tune each on dev, and
# report dev / validation. 64 cases are never used here.
# usage: scripts/sweep-table.sh <counts-dir> <out-dir> [min_counts] [k0s] [epsilons]
set -euo pipefail
counts=$1; out=$2
min_counts=${3:-"3 5 10"}; k0s=${4:-"3 10 30"}; epsilons=${5:-"0.25 0.5 1.0"}
root=$(cd "$(dirname "$0")/.." && pwd)
ryu=$root/target/release/ryu
mkdir -p "$out"
echo -e "min_count\tk0\tepsilon\tMB\tdev\tvalidation"
for m in $min_counts; do for k in $k0s; do for e in $epsilons; do
  name="m$m-k$k-e$e"
  "$ryu" table --vocab "$root/data/vocab.bin" --counts "$counts" --min-count "$m" --k0 "$k" --epsilon "$e" \
    --out "$out/$name.ryu" 2>/dev/null
  "$ryu" tune --table "$out/$name.ryu" --set dev --out "$out/$name.params.json" "$root/data/cases/dev.jsonl" 2>/dev/null
  dev=$("$ryu" eval --table "$out/$name.ryu" --params "$out/$name.params.json" "$root/data/cases/dev.jsonl" --json \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["sets"]["dev"]["table"])')
  val=$("$ryu" eval --table "$out/$name.ryu" --params "$out/$name.params.json" "$root/data/cases/validation.jsonl" --json \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["sets"]["validation"]["table"])')
  mb=$(python3 -c "import os; print(round(os.path.getsize('$out/$name.ryu')/1e6,1))")
  echo -e "$m\t$k\t$e\t$mb\t$dev\t$val"
done; done; done

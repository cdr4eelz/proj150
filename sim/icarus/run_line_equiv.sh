#!/usr/bin/env bash
# Pixel-equivalence of the same-row-run LineEngine (+ ScanLineRunner SOLID_MASK) against the original
# one-pixel-per-write engine. Icarus only; ~3 seeds with different random back-pressure.
#   sim/icarus/run_line_equiv.sh [NRAND]      (default 500 random lines per seed, ~1.4k directed lines)
set -euo pipefail
cd "$(dirname "$0")"
S=../../proj150.srcs/sources_1/imports/src
NRAND=${1:-500}
mkdir -p out; : > out/line_equiv.log
for c in "1 3" "2 0" "3 6"; do set -- $c
  iverilog -g2012 -I $S/base_util -I $S/gpu -o out/tbeq.vvp -s tb_line_equiv -Ptb_line_equiv.SEED=$1 \
    -Ptb_line_equiv.FULLP=$2 -Ptb_line_equiv.NRAND=$NRAND line_equiv/tb_line_equiv.v $S/gpu/LineEngine.v \
    $S/gpu/ScanLineRunner.v line_equiv/LineEngine_ref.v line_equiv/ScanLineRunner_ref.v
  vvp -n out/tbeq.vvp | grep -aE "^(lines|13:|14:|EQUIV_|LINE MISMATCH|FB MISMATCH|WATCHDOG)" | tee -a out/line_equiv.log
done
! grep -aq "EQUIV_FAIL\|MISMATCH\|WATCHDOG" out/line_equiv.log
echo "line_equiv: $(grep -ac EQUIV_PASS out/line_equiv.log)/3 PASS"

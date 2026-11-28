#!/usr/bin/env bash
# GPU draw-time measurement (FILL, FILL + lines, proj7 fan) through the real MemoryDDR / RequestController /
# MigUiAdapter + behavioral MIG UI. Prints UI clocks per 32-byte write request and GPU clocks per frame.
#   sim/icarus/run_perf.sh [tag] [rdy_pct ...]      (default tag "perf", rdy_pct 100 70 60)
set -euo pipefail
cd "$(dirname "$0")"
S=../../proj150.srcs/sources_1/imports/src
tag=${1:-perf}; shift || true
pcts=${*:-100 70 60}
SRC=$(ls $S/MemoryDDR.v $S/base_mem/MigUiAdapter.v $S/base_mem/Cache.v $S/base_mem/RequestController.v \
         $S/base_mem/DDRStage.v $S/gpu/*.v)
mkdir -p out
iverilog -g2012 -o out/perf_$tag.vvp -I $S -I $S/gpu -I $S/base_util -DPF_TESTPAT=0 -DRD_CREDIT=1 \
    -DPIXEL_PF_FULL=448 -DPIXEL_PF_EMPTY=1600 -DSTUB_LOG2=21 tb_memddr.v models/*.v $SRC
for p in $pcts; do
    echo "=== $tag RDY_PCT=$p"
    vvp -n out/perf_$tag.vvp +PF=0 +OPS=50 +GP=2 +GP_TMO=20000000 +RDY_PCT=$p > out/${tag}_rdy$p.log 2>&1 || true
    grep -aE '^PERF|SUMMARY|RESULT' out/${tag}_rdy$p.log
done

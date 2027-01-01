#!/bin/bash
# Fetches BOOM (Chipyard 1.13.0's version) and turns it into Verilog: bench/boom/generate.sh [medium|large|mega[-sfb] ...]
#   -> build/boom/rtl_<size>_<L2_KB>/ (one file per module, files.f). About 5 minutes the first time, 1 GB.
#
# No sbt: its plugins come from a host that not every machine may reach. The sources, the versions of the
# libraries and the compiler options are those of Chipyard's build.sbt; only what BOOM needs is compiled.
# Needs git, a JDK (17 or 21), Maven, curl.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd); w=$root/build/boom; g=$w/chipyard/generators; mkdir -p "$w/dl"
# FPGA=1: for synthesis -> build/boom/fpga_<size>_<L2_KB>: memories with asynchronous reads marked "distributed"
# (firtool's own workaround for a Vivado bug); nothing else differs
L2_KB=${L2_KB:-256}; FPGA=${FPGA:-0}; kind=rtl; [ "$FPGA" = 0 ] || kind=fpga; sizes=${*:-medium large mega}

if [ ! -d "$w/chipyard" ]; then
    git clone -q --depth 1 -b 1.13.0 https://github.com/ucb-bar/chipyard "$w/chipyard"
fi
(cd "$w/chipyard" && git submodule -q update --init --depth 1 generators/{boom,rocket-chip,diplomacy,hardfloat,rocket-chip-inclusive-cache} tools/cde)
[ -d "$w/dl/jars" ] || (cp "$root/bench/boom/pom.xml" "$w/dl/" && cd "$w/dl" &&
    mvn -q -B org.apache.maven.plugins:maven-dependency-plugin:3.6.1:copy-dependencies -DoutputDirectory=jars)
firtool=$w/dl/firtool-1.75.0/bin/firtool               # the version Chipyard 1.13.0 asks for
[ -x "$firtool" ] || curl -sSfL https://github.com/llvm/circt/releases/download/firtool-1.75.0/firrtl-bin-linux-x64.tar.gz | tar xz -C "$w/dl"

jars=$(ls "$w"/dl/jars/*.jar | tr '\n' ':'); opt="-nowarn -deprecation -unchecked -Ytasty-reader -Ymacro-annotations"
scalac() { java -Xmx7g -Xss16m -cp "$jars" scala.tools.nsc.Main $opt -Xplugin:"$(ls "$w"/dl/jars/chisel-plugin_*.jar)" "$@"; }
if [ ! -e "$w/classes/.done" ] || [ "$root/bench/boom/BoomGen.scala" -nt "$w/classes/.done" ]; then
    rm -rf "$w/classes"; mkdir -p "$w/macros" "$w/classes"
    scalac -cp "$jars" -d "$w/macros" $(find "$g/rocket-chip/macros/src/main" -name '*.scala')
    scalac -cp "$jars$w/macros" -d "$w/classes" "$root/bench/boom/BoomGen.scala" $(find "$w/chipyard/tools/cde/cde/src/chipsalliance/rocketchip" \
        "$g/diplomacy/diplomacy/src/diplomacy" "$g/hardfloat/hardfloat/src/main/scala" "$g/rocket-chip/src/main/scala" \
        "$g/boom/src/main/scala" "$g/rocket-chip-inclusive-cache/design/craft" -name '*.scala')
    cp -r "$g/rocket-chip/src/main/resources/." "$g/boom/src/main/resources/." "$w/classes/"
    touch "$w/classes/.done"
fi
one() {
    local s=$1 o=$w/${kind}_$1_$L2_KB; rm -rf "$o"; mkdir -p "$o"
    java -Xmx4500m -Xss64m -cp "$jars$w/macros:$w/classes" boomcmp.BoomGen "$s" "$L2_KB" "$o" > "$o/elaborate.log" 2>&1
    # Memories stay behavioural Verilog (block RAM or LUT-RAM is up to the tool). Assertions are inside `ifndef SYNTHESIS
    # Yosys wants no packed arrays; the predicate table of the -sfb variants (simulated only) cannot be written without
    local packed=disallowPackedArrays,; case $s in *-sfb) packed=;; esac
    "$firtool" --format=fir --split-verilog --disable-annotation-unknown --disable-all-randomization --strip-debug-info \
        --lowering-options=disallowLocalVariables,${packed}locationInfoStyle=none \
        $([ "$FPGA" = 0 ] || echo --add-vivado-ram-address-conflict-synthesis-bug-workaround) "$o/BoomTop.fir" -o "$o" > "$o/firtool.log" 2>&1 || { tail -5 "$o/firtool.log"; return 1; }
    rm "$o/BoomTop.fir"
    echo "$o: $(ls "$o" | grep -c 'v$') files, $(cat "$o"/*.sv | wc -l) lines"
}
pids=; for s in $sizes; do one "$s" & pids="$pids $!"; done            # (side by side: 10 GB of memory)
for p in $pids; do wait "$p"; done

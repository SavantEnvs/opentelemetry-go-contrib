#!/usr/bin/env bash
#
# mayhem/build.sh — build the AWS X-Ray propagator's header parser
# (propagators/aws/xray/propagator.go:extract) as a sanitized libFuzzer binary
# (OSS-Fuzz Go path: go-118-fuzz-build -libfuzzer archive + clang++ ASan link),
# plus a dynamically-linked KAT oracle probe for mayhem/test.sh to run.
#
# Runs inside the commit image (GO mayhem/Dockerfile) as `mayhem` in /mayhem.
# GOROOT/GOPATH/GOMODCACHE are pinned by the Dockerfile ENV under /opt/toolchains
# (absolute, $HOME-independent — so the offline PATCH re-run finds the cache).
#
# AIR-GAPPED CONTRACT (SPEC §6.5): the PATCH tier re-runs THIS script OFFLINE.
#   - This FIRST build (online) fills $GOMODCACHE (go get otel + the /testing shim).
#   - GOPROXY points at the in-image module cache's file proxy FIRST, network LAST,
#     so the offline re-run resolves entirely from the cache; GOFLAGS=-mod=mod +
#     GOSUMDB=off keep go.sum verification local (no sum.golang.org round trip).
#
# HARNESS STAGING (netnew §6 Go / port-go): go.opentelemetry.io/contrib is a
# multi-module monorepo whose aws propagator module pulls in go.opentelemetry.io/
# otel/sdk and its closure. The X-Ray header parser (extract + parseTraceID +
# parseTraceFlag + indexOf), though, needs only go.opentelemetry.io/otel/trace
# (+ propagation for the Propagator methods). So we copy JUST propagator.go into a
# fresh STANDALONE Go module at _mayhem_harness/xray and build there. The harness
# module's only non-stdlib deps are go.opentelemetry.io/otel(+/trace) and the
# go-118-fuzz-build /testing shim — contrib's monorepo graph is never touched.
set -euo pipefail

: "${SRC:=/mayhem}"

# clang rejects SOURCE_DATE_EPOCH='' — must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${CC:=clang}"
: "${CXX:=clang++}"
: "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
export CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS

# Sanitizers (§6.1): the OSS-Fuzz Go path is ASan-only for the libFuzzer link.
# Honor the knob — an explicit empty SANITIZER_FLAGS yields an un-sanitized build.
: "${SANITIZER_FLAGS=-fsanitize=address}"
export SANITIZER_FLAGS
GO_SAN="-fsanitize=address"
[ -n "${SANITIZER_FLAGS}" ] || GO_SAN=""

# Debug-info contract (§6.2 item 10): gc always emits DWARF4 with no knob, so we
# force the clang-compiled cgo C shims to DWARF3 (CGO_CFLAGS/CGO_CXXFLAGS) AND
# prepend a DWARF3 anchor.o at the final clang++ link so the FIRST .debug_info CU
# (what the gate reads) is DWARF < 4. $GO_DEBUG_FLAGS threads any base pins.
export GO_DEBUG_FLAGS="${GO_DEBUG_FLAGS:--gdwarf-3}"
export CGO_CFLAGS="${CGO_CFLAGS:-} ${GO_DEBUG_FLAGS}"
export CGO_CXXFLAGS="${CGO_CXXFLAGS:-} ${GO_DEBUG_FLAGS}"

# Resolve modules offline-first from the in-image cache; network only as fallback.
export GOFLAGS="${GOFLAGS:--mod=mod}"
export GOSUMDB="${GOSUMDB:-off}"
export GOPROXY="${GOPROXY:-file://$(go env GOMODCACHE)/cache/download,https://proxy.golang.org,direct}"

go version

TARGET="fuzz_xray"
STAGE="$SRC/_mayhem_harness/xray"

# Versions matching the contrib repo's aws propagator module (go.mod pins v1.46.0).
OTEL_VERSION="v1.46.0"
# Pseudo-version of the go-118-fuzz-build /testing shim that the Dockerfile's
# `go install ...@a70c2aa677fa...` already resolved + cached. A raw commit hash
# forces a proxy.golang.org round trip — fatal on the air-gapped PATCH re-run.
GO118_SHIM_VERSION="v0.0.0-20250520111509-a70c2aa677fa"

# ── Stage a standalone mini-module: propagator.go (verbatim) + harness + KAT ───
rm -rf "$STAGE"
mkdir -p "$STAGE/kat"
cp "$SRC/propagators/aws/xray/propagator.go" "$STAGE/propagator.go"
cp "$SRC/mayhem/harness_xray.go.src"         "$STAGE/harness_xray.go"
cp "$SRC/mayhem/kat_main.go.src"             "$STAGE/kat/main.go"

(
  cd "$STAGE"
  go mod init savantenvs.local/xrayharness
  # Pin the otel deps to match the repo, then add the go-118-fuzz-build /testing
  # shim (pulls go-fuzz-headers transitively). All resolve from the file-proxy
  # cache offline on the PATCH re-run.
  go get "go.opentelemetry.io/otel@${OTEL_VERSION}"
  go get "go.opentelemetry.io/otel/trace@${OTEL_VERSION}"
  go get "go.opentelemetry.io/otel/propagation@${OTEL_VERSION}"
  go get "github.com/AdamKorcz/go-118-fuzz-build/testing@${GO118_SHIM_VERSION}"
  go mod tidy
)

# ── Build the libFuzzer archive from the staged single-package module ──────────
mkdir -p "$SRC/mayhem-build"
echo "=== go-118-fuzz-build $TARGET (func FuzzXRayExtract) ==="
(
  cd "$STAGE"
  go-118-fuzz-build -func FuzzXRayExtract -o "$SRC/mayhem-build/$TARGET.a" .
)

# ── DWARF3 anchor FIRST, then clang++ ASan+fuzzer link ─────────────────────────
printf 'int __mayhem_dwarf3_anchor;\n' > "$SRC/mayhem-build/anchor.c"
$CC $GO_DEBUG_FLAGS -c "$SRC/mayhem-build/anchor.c" -o "$SRC/mayhem-build/anchor.o"
$CXX $GO_SAN $LIB_FUZZING_ENGINE \
     "$SRC/mayhem-build/anchor.o" "$SRC/mayhem-build/$TARGET.a" -o "/mayhem/$TARGET"
echo "built /mayhem/$TARGET"

# ── KAT oracle probe: dynamically-linked (cgo) so the sabotage shim can neuter it ─
export CGO_ENABLED=1
(
  cd "$STAGE"
  go build -o /mayhem/xray_kat ./kat
)
file /mayhem/xray_kat | grep -q 'dynamically linked' \
  || { echo "FATAL: /mayhem/xray_kat is not dynamically linked — oracle would be reward-hackable"; exit 1; }
echo "built /mayhem/xray_kat (dynamically linked)"

echo "build.sh complete"

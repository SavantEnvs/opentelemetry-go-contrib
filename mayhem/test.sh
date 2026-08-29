#!/usr/bin/env bash
#
# mayhem/test.sh — BEHAVIORAL oracle for the AWS X-Ray propagator's header parser.
# Runs the dynamically-linked KAT probe (/mayhem/xray_kat, built by build.sh) that
# extracts fixed "X-Amzn-Trace-Id" header values through the real
# propagators/aws/xray Propagator.Extract path, and asserts the EXACT decoded
# SpanContext fields (all lifted from upstream's propagator_test.go golden cases).
#
# Why not `go test` alone (netnew §4): a Go test binary is statically linked, so
# the gate's LD_PRELOAD sabotage shim cannot neuter it — the suite would survive
# sabotage while proving nothing. The KAT probe is cgo-linked (dynamic), so when
# the program is neutered to _exit(0) it prints nothing, every assertion misses,
# and test.sh FAILS — which is the point (§6.3).
#
# Emits a CTRF summary; exits non-zero iff failed>0.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
cd "${SRC:-/mayhem}"

emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-${SRC:-/mayhem}/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

PROBE=/mayhem/xray_kat
passed=0; failed=0

# Unconditional: a missing probe is a build.sh bug — FAIL loudly, never skip.
if [ ! -x "$PROBE" ]; then
  echo "FAIL: KAT probe $PROBE missing or not executable (build.sh should have produced it)" >&2
  emit_ctrf "xray-extract-kat" 0 1
  exit 1
fi

OUT="$("$PROBE" 2>/dev/null)"
echo "--- KAT probe output ---"; printf '%s\n' "$OUT"; echo "------------------------"

# Fixed header inputs -> exact expected decodes (propagator_test.go golden cases):
#   "Root=1-abcdef12-1234567890abcdef12345678;Parent=1234567890abcdef;Sampled=1"
#     -> valid, TraceID=abcdef121234567890abcdef12345678, SpanID=1234567890abcdef, sampled
#   same with Sampled=0 -> not sampled
#   "Root=1-abc-123;..."  -> malformed trace ID -> invalid (nothing extracted)
#   ""                    -> invalid (nothing extracted)
assert() { # <desc> <expected-line>
  if printf '%s\n' "$OUT" | grep -qxF "$2"; then
    echo "PASS: $1"; passed=$((passed+1))
  else
    echo "FAIL: $1 (expected exact line: $2)"; failed=$((failed+1))
  fi
}

assert "valid sampled header extracts a valid SpanContext" "KAT_VALID=true"
assert "TraceID decodes to abcdef121234567890abcdef12345678" "KAT_TRACEID=abcdef121234567890abcdef12345678"
assert "SpanID decodes to 1234567890abcdef"                  "KAT_SPANID=1234567890abcdef"
assert "Sampled=1 -> sampled true"                           "KAT_SAMPLED=true"
assert "Sampled=0 -> sampled false"                          "KAT_SAMPLED0=false"
assert "malformed trace ID -> invalid SpanContext"           "KAT_MALFORMED_VALID=false"
assert "empty header -> invalid SpanContext"                 "KAT_EMPTY_VALID=false"

emit_ctrf "xray-extract-kat" "$passed" "$failed"

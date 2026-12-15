#!/usr/bin/env bash
#
# mayhem/test.sh — upstream's own test suite: pytest over tests/ (as .github/workflows/all.yml runs it),
# against the pedalboard_native extension mayhem/build.sh built (mayhem/out/py) and the Python package in
# pedalboard/. Python packages come from test-requirements.txt, pre-installed in the image's venv.
#
# Each test file runs in its own pytest process, in parallel; the counts are summed from their JUnit XML.
# (pytest-xdist can't be used: some parametrizations, e.g. the plugin parameter lists, are collected in a
# different order by each worker.) A file whose run leaves no JUnit XML counts as one failed test.
#
# Deselected, with the reason:
#  - test_external_plugins.py::test_show_editor[CHOWTapeModel.vst3]: opens the plugin's GUI window, which
#    needs an X display (there is none in the image).
#  - test_type_hints.py::test_type_checker_passes[pyright-*]: pyright downloads Node.js on first use; the
#    build is offline. The mypy cases still run.
# Tests upstream skips itself (no audio device, TensorFlow not installed, missing optional plugins) stay
# skipped and are counted as skipped.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${SRC:=/mayhem}"
cd "$SRC"

emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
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

PY="${PYENV:-/opt/toolchains/deps/pyenv-pedalboard}/bin/python"
NATIVE="$SRC/mayhem/out/py"
if [ ! -x "$PY" ] || ! ls "$NATIVE"/pedalboard_native*.so >/dev/null 2>&1; then
  echo "test.sh: $PY or $NATIVE/pedalboard_native*.so missing — run mayhem/build.sh first" >&2
  emit_ctrf pytest 0 1
  exit 1
fi

RES="$(mktemp -d "${TMPDIR:-/tmp}/pedalboard-pytest.XXXXXX")"
export RES PY PYTHONPATH="$NATIVE${PYTHONPATH:+:$PYTHONPATH}"
DESELECT=(
  --deselect "tests/test_external_plugins.py::test_show_editor[CHOWTapeModel.vst3]"
)
for f in tests/mypy_fixtures/*.py; do
  DESELECT+=(--deselect "tests/test_type_hints.py::test_type_checker_passes[pyright-$(basename "$f")]")
done
export DESELECT_ARGS="${DESELECT[*]@Q}"

ls tests/test_*.py | xargs -P "${MAYHEM_JOBS:-$(nproc)}" -I{} bash -c '
  f="{}"; n="$(basename "$f" .py)"
  eval "set -- $DESELECT_ARGS"
  "$PY" -m pytest "$f" -q -p no:cacheprovider --junitxml="$RES/$n.xml" "$@" > "$RES/$n.log" 2>&1
  echo "$? $f" >> "$RES/rc"'

# Sum the JUnit XML counts (system python, isolated: the venv's python is part of what is tested).
read -r passed failed skipped < <(/usr/bin/python3 -I - "$RES" tests/test_*.py <<'PY'
import os, sys, xml.etree.ElementTree as ET
res, files = sys.argv[1], sys.argv[2:]
p = f = s = 0
for t in files:
    n = os.path.splitext(os.path.basename(t))[0]
    try:
        root = ET.parse(os.path.join(res, n + '.xml')).getroot()
        suites = [root] if root.tag == 'testsuite' else root.findall('testsuite')
        for su in suites:
            tot = int(su.get('tests', 0)); fl = int(su.get('failures', 0)) + int(su.get('errors', 0))
            sk = int(su.get('skipped', 0))
            p += tot - fl - sk; f += fl; s += sk
    except (OSError, ET.ParseError, ValueError):
        print(f'no JUnit XML from {t}: counted as 1 failed test', file=sys.stderr)
        f += 1
print(p, f, s)
PY
)
: "${passed:=0}" "${failed:=1}" "${skipped:=0}"
# A pytest process that exited non-zero (other than 5, "no tests collected") must have reported a failure.
while read -r rc f; do
  case "$rc" in 0|5) ;; *) grep -q . "$RES/$(basename "$f" .py).log" && tail -n 30 "$RES/$(basename "$f" .py).log"
                         [ "$failed" -gt 0 ] || failed=1 ;; esac
done < "$RES/rc"
echo "pytest: $passed passed, $failed failed, $skipped skipped"
emit_ctrf pytest "$passed" "$failed" "$skipped"
rc=$?
rm -rf "$RES"
exit $rc

# Shared stubs for the PABS test suite. Loaded with `load helpers`.

PABS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
export PABS_DIR

# Logger replacements for tests that source a single lib.
stub_logger() {
    WARNINGS=0; ERRORS=0
    log()      { echo "LOG: $*"; }
    log_warn() { echo "WARN: $*"; : $(( WARNINGS++ )); }
    log_err()  { echo "ERR: $*"; : $(( ERRORS++ )); }
    die()      { echo "DIE: $*"; exit 1; }
}

# Run a snippet in a fresh strict-mode shell, so the code under test can set
# traps and exit without touching the bats shell.
strict_run() {
    run bash -c "set -euo pipefail
$1"
}

#!/bin/zsh
# Execute only the already-built Swift fault tests, in two isolated processes.
set -eu
cd "$(dirname "$0")/../../.."
a2_fault_dir="$(mktemp -d /private/tmp/a2m4-fault-live-XXXXXX)"
chmod 700 "$a2_fault_dir"
mkdir "$a2_fault_dir/home"
isolated() {
    env "HOME=$a2_fault_dir/home" "CFFIXED_USER_HOME=$a2_fault_dir/home" \
        "AGENT2SSH_CONFIG_DIR=$a2_fault_dir" "AGENT2SSH_M4_FAULT_FIXTURE=$a2_fault_dir" "$@"
}
echo "Evidence: $a2_fault_dir"
if isolated AGENT2SSH_M4_FAULT_STEP=interrupt \
    swift test --package-path apps/macos --disable-automatic-resolution --jobs 3 --skip-build \
    --filter 'NativeFaultSubprocessTests/isolatedWorkerIsActuallyInterrupted' \
    > "$a2_fault_dir/interruption.log" 2>&1; then
    echo "The isolated worker unexpectedly exited normally." >&2
    exit 1
fi
test -f "$a2_fault_dir/native-run-status.json"
rg 'isolatedWorkerIsActuallyInterrupted.*started' "$a2_fault_dir/interruption.log"
worker_pid="$(jq -er '.active.pid | select(type == "number" and . > 0)' "$a2_fault_dir/native-run-status.json")"
if kill -0 "$worker_pid" 2>/dev/null; then
    echo "The isolated worker is still running." >&2
    exit 1
fi
echo "Isolated worker $worker_pid exited after its SIGKILL checkpoint."
isolated AGENT2SSH_M4_FAULT_STEP=reopen \
    swift test --package-path apps/macos --disable-automatic-resolution --jobs 3 --skip-build \
    --filter 'NativeFaultSubprocessTests/newProcessRecognizesInterruptionAndRemovesItsOwnActiveMarkerOnExit' \
    > "$a2_fault_dir/reopen.log" 2>&1
rg 'Test run with 1 test.*passed' "$a2_fault_dir/reopen.log"

"""Verifica término do processo e descarte do diretório isolado dos benchmarks."""
import os
from pathlib import Path
import signal
import subprocess

helper = Path(__file__).with_name("workspace.sh").resolve()
wait_for_signal = """python3 -c 'import signal, time; signal.signal(signal.SIGINT, signal.SIG_DFL); print("ready", flush=True); time.sleep(30)'"""
for status, action in [(0, "exit 0"), (17, "exit 17"), (130, wait_for_signal), (143, wait_for_signal)]:
    script = """
        set -euo pipefail
        source "$1"
        create_benchmark_workspace vocabulary
        touch "$TASK_TEMP/vocabulary-benchmark" "$TASK_TEMP/PTBRTextNormalizerReference.swift"
        printf '%s\\n' "$TASK_TEMP"
    """ + action
    process = subprocess.Popen(
        ["/bin/bash", "-c", script, "workspace-test", str(helper)],
        start_new_session=True, stdout=subprocess.PIPE, text=True,
    )
    try:
        path = process.stdout.readline().strip()
        assert path and Path(path).name.startswith("zspeak-vocabulary-bench.")
        if status >= 128:
            assert process.stdout.readline().strip() == "ready"
            os.killpg(process.pid, status - 128)
        assert process.wait(timeout=5) == status
        assert not os.path.lexists(path), path
        try:
            os.killpg(process.pid, 0)
        except ProcessLookupError:
            pass
        else:
            raise AssertionError(f"Processo residual no grupo {process.pid}")
    finally:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGTERM)
            process.wait(timeout=5)
print("Descarte verificado em sucesso, erro, SIGINT e SIGTERM.")

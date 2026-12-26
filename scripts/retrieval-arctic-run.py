# SPDX-License-Identifier: MIT OR Apache-2.0
"""One-worker, bounded local Arctic phases; no service CLI or package installation."""
import fcntl
import os
import pathlib
import subprocess
import sys

if os.environ.get('RETRIEVAL_ARCTIC_APPROVED') != '1':
    raise SystemExit('Explicit memory clearance required')
base = pathlib.Path('.retrieval-rerun')
lock = (base / 'arctic.lock').open('a')
fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
phase = sys.argv[1] if len(sys.argv) > 1 else 'embed'
if phase not in ['embed', 'latency']:
    raise SystemExit('Choose embed or latency')
script = 'scripts/retrieval-arctic.mjs' if phase == 'embed' else 'scripts/retrieval-arctic-latency.mjs'
result = subprocess.run(['/run/current-system/sw/bin/bun', script], timeout=225)
raise SystemExit(result.returncode)

# SPDX-License-Identifier: MIT OR Apache-2.0
"""One-worker, bounded local Arctic phases; no service CLI or package installation."""
import argparse
import fcntl
import os
import pathlib
import subprocess
import sys

PHASES = {'embed': 'scripts/retrieval-arctic.mjs', 'latency': 'scripts/retrieval-arctic-latency.mjs'}

# Parse the whole command line before touching benchmark state: an invalid
# invocation must not create or lock .retrieval-rerun/arctic.lock, and must
# not launch a worker. There is no default phase -- the only in-tree caller
# (scripts/retrieval-complete.py) always passes one explicitly.
parser = argparse.ArgumentParser(
    description='Run one bounded local Arctic phase.',
    allow_abbrev=False,
)
parser.add_argument('phase', choices=sorted(PHASES), help='bounded phase to run')
args = parser.parse_args()

if os.environ.get('RETRIEVAL_ARCTIC_APPROVED') != '1':
    raise SystemExit('Explicit memory clearance required')
base = pathlib.Path('.retrieval-rerun')
lock = (base / 'arctic.lock').open('a')
fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
script = PHASES[args.phase]
result = subprocess.run(['/run/current-system/sw/bin/bun', script], timeout=225)
raise SystemExit(result.returncode)

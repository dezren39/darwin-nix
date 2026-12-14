# SPDX-License-Identifier: MIT OR Apache-2.0
"""Model-free continuation: each bounded phase does new work; no sleep or status polling."""
import json
import os
import pathlib
import subprocess

if os.environ.get('RETRIEVAL_ARCTIC_APPROVED') != '1':
    raise SystemExit('Explicit memory clearance required')
base = pathlib.Path('.retrieval-rerun')
for phase in ['embed', 'latency']:
    for _ in range(100):
        result = subprocess.run(['python3', '-I', 'scripts/retrieval-arctic-run.py', phase], text=True, capture_output=True, timeout=235)
        if result.stderr:
            print(result.stderr, end='', flush=True)
        print(result.stdout, end='', flush=True)
        if result.returncode:
            raise SystemExit(result.returncode)
        receipts = [json.loads(line) for line in result.stdout.splitlines() if line.startswith('{')]
        if len(receipts) != 1:
            raise SystemExit('Expected one bounded-phase receipt')
        receipt = receipts[0]
        if receipt.get('stoppedForMemory'):
            raise SystemExit('Paused: free memory dropped below30%; worker stopped')
        if receipt['complete']:
            break
        progressed = receipt.get('embeddedThisRun', receipt.get('requestsThisRun', 0))
        if not progressed:
            raise SystemExit('Phase made no progress; not retrying blindly')
    else:
        raise SystemExit('Too many phases; explicit investigation required')
subprocess.run(['python3', '-I', 'scripts/retrieval-metrics.py'], check=True, stdout=subprocess.DEVNULL)
subprocess.run(['python3', '-I', 'scripts/retrieval-report.py'], check=True)
print(json.dumps({'complete': True, 'report': 'docs/retrieval-rerun-2026-12-14.md', 'remaining_model_workers': 0}), flush=True)

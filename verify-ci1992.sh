#!/bin/bash
cd /home/user/git/nix-ci1992
echo "=== gc-root ==="
nix build ".#checks.x86_64-linux.gc-root-activation-tests" --no-link --print-build-logs 2>&1 | tail -4
echo "=== laptop-agent ==="
nix build ".#checks.x86_64-linux.laptop-agent-tests" --no-link --print-build-logs 2>&1 | tail -4
echo "=== meta-quota (neighbour check) ==="
nix build ".#checks.x86_64-linux.meta-quota-export-home-manager-module" --no-link 2>&1 | tail -2
echo "=== check names (fleet-brokers must be absent) ==="
nix eval ".#checks.x86_64-linux" --apply builtins.attrNames --json 2>/dev/null | python3 -c "import json,sys; n=json.load(sys.stdin); print(len(n), \"checks\"); print(\"fleet-brokers present:\", any(\"fleet\" in x for x in n))"
echo "=== VERIFY DONE ==="

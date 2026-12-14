#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Measure on-demand catalogs without printing tool text or credentials.
Counts full catalogs with replacement decoding only when their UTF-8 is invalid;
that result is a diagnostic proxy, never claimed as a valid native tool schema.
"""
import json,subprocess,time,tiktoken
enc=tiktoken.get_encoding('o200k_base')
for budget in [2000,1000000]:
    args=['mcpx','catalog','--budget',str(budget)];start=time.perf_counter()
    result=subprocess.run(args,capture_output=True,timeout=45);elapsed=(time.perf_counter()-start)*1000
    if result.returncode:raise SystemExit(f'{args} exited {result.returncode}; not an empty catalog')
    error=None
    try:text=result.stdout.decode('utf-8')
    except UnicodeDecodeError as exc:
        error={'start':exc.start,'end':exc.end,'reason':exc.reason};text=result.stdout.decode('utf-8',errors='replace')
    print(json.dumps({'command':args,'exit':result.returncode,'elapsed_ms':round(elapsed,2),'bytes':len(result.stdout),
        'decoded_characters':len(text),'o200k_proxy_tokens':len(enc.encode(text)),'utf8_error':error,
        'replacement_characters':text.count('\ufffd'),'not_native_schema_count':True}))

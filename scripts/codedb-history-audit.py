# SPDX-License-Identifier: MIT OR Apache-2.0
"""Read-only audit: print tool/root/mode/time, never prompts, source or credentials."""
import collections
import datetime
import json
import pathlib
import re
import shlex
import sqlite3
import time

def cli_semantic(rest):
    """Token-level flag parse: only exact flags count, never substrings."""
    try:
        tokens = shlex.split(rest, posix=False)  # keep quotes: '--local' quoted is a value, not a flag
    except ValueError:
        tokens = rest.split()
    semantic = '(omitted: upstream hybrid default)'
    i = 0
    while i < len(tokens):
        tok = tokens[i]
        if tok == '--':
            break
        if tok == '--local':
            semantic = 'local'
        elif tok == '--local=true':
            semantic = 'local'
        elif tok == '--local=false':
            semantic = 'hybrid'
        elif tok == '--semantic' and i + 1 < len(tokens):
            i += 1
            value = tokens[i].strip('\"\'')
            if value in ('local', 'hybrid'):
                semantic = value
        elif tok.startswith('--semantic='):
            value = tok.split('=', 1)[1].strip('\"\'')
            if value in ('local', 'hybrid'):
                semantic = value
        elif tok.startswith('--') and '=' not in tok and i + 1 < len(tokens) and not tokens[i + 1].startswith('-'):
            i += 1  # presumed option value, e.g. --query '--local'
        i += 1
    return semantic

home = pathlib.Path.home()
ledger = home / '.local/state/mcpx/call-ledger'
counts = collections.Counter()
ledger_rows = []
for file in sorted(ledger.glob('*.jsonl')):
    for line in file.open():
        if not line.strip():
            continue  # blank retained line (#2848): skip, don't abort
        try:
            row = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(row, dict) and row.get('server') == 'codedb':
            counts[row.get('tool')] += 1
            ledger_rows.append({key: row.get(key) for key in ['ts', 'tool', 'outcome']})

con = sqlite3.connect(f'file:{home}/.local/share/opencode/opencode.db?mode=ro', uri=True)
cutoff = int((time.time() - 720 * 3600) * 1000)
# Include all retained matching tool records in this window; no sampling.
rows = con.execute('''select p.session_id,p.time_created,p.data from session_part p
where p.type='tool' and p.time_created>? and p.data like '%codedb%'
order by p.time_created''', (cutoff,))
invocations = []
matched_records = 0
for sid, timestamp, raw in rows:
    matched_records += 1
    try:
        part = json.loads(raw)
    except (json.JSONDecodeError, TypeError):
        continue
    if not isinstance(part, dict) or not isinstance(part.get('state', {}), dict):
        continue  # malformed retained record (#2848)
    inp = part.get('state', {}).get('input', {})
    if isinstance(inp, str):
        try:
            inp = json.loads(inp)
        except json.JSONDecodeError:
            continue
    if not isinstance(inp, dict):
        continue
    name = part.get('name', '')
    source = inp.get('source', inp.get('code', inp.get('command', '')))
    if not isinstance(source, str):
        continue
    # Only literal invocations, not mentions inside descriptions or source reads.
    pattern = r'tools\.codedb\.codedb_context\s*\(\s*\{([^}]+)\}'
    for args in re.findall(pattern, source):
        project = re.search(r'project\s*:\s*[\'"]([^\'"]+)', args)
        mode = re.search(r'semantic\s*:\s*[\'"]([^\'"]+)', args)
        invocations.append({'session': sid, 'time': datetime.datetime.fromtimestamp(timestamp / 1000, datetime.timezone.utc).isoformat(), 'surface': name, 'project': project.group(1) if project else '(not literal)', 'semantic': mode.group(1) if mode else '(omitted: upstream hybrid default)'})
    if name in ['shell', 'bash']:
        # A CLI invocation requires a line starting with codedb, not a quoted script body.
        for command in source.splitlines():
            match = re.match(r'^codedb\s+(\S+)\s+context\b(.*)', command)
            if match:
                invocations.append({'session': sid, 'time': datetime.datetime.fromtimestamp(timestamp / 1000, datetime.timezone.utc).isoformat(), 'surface': name, 'project': match.group(1), 'semantic': cli_semantic(match.group(2))})
print(json.dumps({'ledger_files': len(list(ledger.glob('*.jsonl'))), 'ledger_tool_counts': dict(counts), 'ledger_rows': ledger_rows, 'session_window_hours': 720, 'matching_tool_records': matched_records, 'literal_context_invocations': invocations, 'limits': 'Literal invocations only; dynamically constructed calls and external CLI history are not proof of network traffic. Ledger stores no project or semantic arguments.'}, indent=2))

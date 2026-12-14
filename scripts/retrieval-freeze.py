# SPDX-License-Identifier: MIT OR Apache-2.0
"""Freeze independent next-used gold from local session metadata; never print raw data."""
import collections
import datetime
import hashlib
import fcntl
import json
import os
import pathlib
import re
import sqlite3
import subprocess
import time

END = int(datetime.datetime.fromisoformat('2026-12-14T16:35:30+00:00').timestamp() * 1000)
START = END - 90 * 86400000
OWN = 'ses_e5d8b512d2dffemDo4K8VqGVSR'
TARGET = 200
OUT = pathlib.Path('.retrieval-rerun')
OUT.mkdir(exist_ok=True)
LOCK = (OUT / 'freeze.lock').open('a')
fcntl.flock(LOCK, fcntl.LOCK_EX | fcntl.LOCK_NB)
if any(OUT.glob('*-scores.json')):
    raise SystemExit('Refusing to replace evidence after scoring began')
PROTOCOL = pathlib.Path('docs/retrieval-rerun-protocol-2026-12-14.md').read_text()
SETUP_ONLY = {'skill', 'glob', 'grep', 'mcpx_discover'}
PILOT = set(json.loads(pathlib.Path('scripts/retrieval-results-2026-12-14.json').read_text())['toolRetrieval']['queryStrings'])
COUNTS = collections.Counter()
SENSITIVE = re.compile(r'(?i)(?:bearer\s+[a-z0-9_.-]{16,}|(?:sk-|ghp_|github_pat_|AKIA)[a-z0-9_-]{16,}|-----BEGIN .*PRIVATE KEY|(?:password|api[_-]?key|secret[_-]?key)\s*[=:]\s*[\"\'][^\"\']{8,})')
BAD_PATH = re.compile(r'(?i)(?:/node_modules/|/\.git/|/\.aws/|/\.ssh/|/tmp/|/private/tmp/|/var/folders/|/nix/store/|/opencode/tmp/|benchmark|retrieval-(?:bench|rerun|results)|/evals/|(?:^|/)(?:\.env[^/]*|\.npmrc|auth\.json|service\.json|credentials[^/]*|secrets[^/]*|[^/]*\.(?:pem|key))$)')
SUFFIXES = {'.md', '.txt', '.json', '.jsonc', '.ts', '.tsx', '.js', '.mjs', '.go', '.py', '.nix', '.yaml', '.yml', '.sh', '.toml', '.sql'}
DB = sqlite3.connect(f'file:{pathlib.Path.home()}/.local/share/opencode/opencode.db?mode=ro', uri=True)


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


def decode(value):
    if isinstance(value, str):
        try:
            return json.loads(value)
        except json.JSONDecodeError:
            return value
    return value


def input_of(part):
    value = decode(part.get('state', {}).get('input', {}))
    return value if isinstance(value, dict) else {}


def completed(part):
    state = part.get('state', {})
    if state.get('status') != 'completed' or state.get('metadata', {}).get('error'):
        return False
    for content in state.get('content', []):
        if not isinstance(content, dict):
            continue
        text = content.get('text', '')
        if not isinstance(text, str):
            continue
        value = decode(text)
        if isinstance(value, dict) and (value.get('isError') is True or value.get('ok') is False or value.get('error')):
            return False
        if text.lstrip().startswith(('Error:', '[tool_error]')):
            return False
    return True


def valid_query(value, maximum=1600):
    return isinstance(value, str) and 3 <= len(value.strip()) <= maximum and not SENSITIVE.search(value) and value.strip() not in PILOT


captures = {}
for kind, data in DB.execute('select type,data from messaging_message where writer=? and type in (?,?) order by time_created', (OWN, 'retrieval-rerun-catalog', 'retrieval-rerun-skills')):
    captures[kind] = json.loads(data)
if len(captures) != 2:
    raise RuntimeError('Both current catalog and skill captures are required')

mcp_result = subprocess.run(['mcpx', '--json', 'search', '--search-limit', '10000', ''], capture_output=True, check=True)
mcp = json.loads(mcp_result.stdout)
parser_env = dict(os.environ, NODE_PATH=str(pathlib.Path.home() / '.local/share/opencode/worktree/opencode-permission-zero/node_modules'))
parameter_result = subprocess.run(['node', 'scripts/retrieval-signatures.cjs'], input=json.dumps(captures['retrieval-rerun-catalog']['catalog']).encode(), capture_output=True, check=True, env=parser_env)
parameters = json.loads(parameter_result.stdout)
tools = {}
aliases = {}
for item in captures['retrieval-rerun-catalog']['catalog']:
    name = item['path'].removeprefix('tools.')
    tools['tool:' + name] = {'id': 'tool:' + name, 'kind': 'tool', 'path': name, 'description': item['description'], 'signature': item['signature'], 'parameters': parameters[item['path']]}
    aliases[name] = 'tool:' + name
for item in mcp:
    name = item['function']
    ident = 'tool:' + name
    if ident not in tools:
        tools[ident] = {'id': ident, 'kind': 'tool', 'path': name, 'description': item['description'], 'parameters': list(item.get('inputSchema', {}).get('properties', {}))}
    for alias in [name, item.get('native'), item.get('call', '').removeprefix('tools.').removesuffix('(args)')]:
        if alias:
            aliases[alias] = ident
for item in captures['retrieval-rerun-skills']['result']['data']['skills']:
    if item.get('policyDenied') or not item.get('description'):
        continue
    ident = 'skill:' + item['id']
    tools[ident] = {'id': ident, 'kind': 'skill', 'path': item['id'], 'description': item['description'], 'parameters': []}
    aliases['skill:' + item['id']] = ident
    aliases['skill:' + item['name']] = ident

repo_cache = {}
file_cache = {}


def repo_for(path):
    directory = path if path.is_dir() else path.parent
    initial = str(directory)
    if initial in repo_cache:
        return repo_cache[initial]
    ancestors = [directory, *directory.parents]
    root = next((parent for parent in ancestors if (parent / '.git').exists()), None)
    if root is None:
        repo_cache[initial] = None
        return None
    result = subprocess.run(['git', '-C', str(root), 'rev-parse', '--git-common-dir'], capture_output=True, text=True, check=True)
    common = pathlib.Path(result.stdout.strip())
    if not common.is_absolute():
        common = root / common
    value = (digest(str(common.resolve()))[:16], root)
    for parent in ancestors:
        repo_cache[str(parent)] = value
        if parent == root:
            break
    return value


def file_for(raw, directory):
    if not isinstance(raw, str):
        return None
    path = pathlib.Path(raw).expanduser()
    if not path.is_absolute():
        path = pathlib.Path(directory) / path
    path = path.resolve()
    key = str(path)
    if key in file_cache:
        return file_cache[key]
    if BAD_PATH.search(key) or path.suffix.lower() not in SUFFIXES or not path.is_file() or path.stat().st_size > 128 * 1024:
        file_cache[key] = None
        return None
    repo = repo_for(path)
    if repo is None:
        file_cache[key] = None
        return None
    repo_id, root = repo
    value = {'id': 'file:' + repo_id + ':' + path.relative_to(root).as_posix(), 'scope': repo_id, 'path': str(path), 'relative': path.relative_to(root).as_posix()}
    file_cache[key] = value
    return value


raw_tools = []
raw_docs = []
reads = collections.Counter()
file_info = {}
sessions = DB.execute('select id,directory from session_v2 where time_created<=? and time_updated>=? order by id', (END, START)).fetchall()
start = time.monotonic()
for number, (sid, directory) in enumerate(sessions):
    if sid == OWN:
        continue
    COUNTS['sessions_inspected'] += 1
    pending_tool = None
    pending_doc = None
    user_text = ''
    user_id = None
    first_tool = False
    task_read_pending = False
    records = DB.execute('''select m.id,coalesce(p.ordinal,-1),coalesce(p.time_created,m.time_created),p.type,p.data,m.type,m.data
      from session_message m left join session_part p on p.message_id=m.id
      where m.session_id=? and m.time_created between ? and ?
      order by m.seq,p.ordinal''', (sid, START, END))
    for mid, ordinal, timestamp, kind, raw, role, message_raw in records:
        COUNTS['events_inspected'] += 1
        if raw is not None:
            COUNTS['parts_inspected'] += 1
        part = json.loads(raw) if raw is not None else {}
        if role == 'user':
            if mid != user_id:
                if pending_tool:
                    COUNTS['tool_interrupted_user'] += 1
                pending_tool = pending_doc = None
                user_text = json.loads(message_raw).get('text', '')
                if not isinstance(user_text, str):
                    user_text = ''
                user_id = mid
                first_tool = True
                task_read_pending = True
            if kind == 'text':
                text = part.get('text', '')
                if isinstance(text, str):
                    user_text += text + '\n'
            continue
        if kind != 'tool':
            continue
        COUNTS['tools_inspected'] += 1
        name = part.get('name', '')
        inp = input_of(part)
        success = completed(part)
        if first_tool and name == 'skill' and success:
            skill = inp.get('id', inp.get('name'))
            gold = aliases.get('skill:' + str(skill))
            query = user_text.strip()
            if gold and valid_query(query) and not any(marker in query for marker in ['<background-result', '<system-update', '/skill ']):
                raw_tools.append({'query': query, 'gold': gold, 'scope': 'skill', 'source': 'skill', 'session': sid, 'message': mid, 'ordinal': ordinal, 'time': timestamp})
                COUNTS['skill_gold_observed'] += 1
            else:
                COUNTS['skill_excluded'] += 1
        first_read_task = user_text.strip() if task_read_pending and valid_query(user_text.strip()) and not any(marker in user_text for marker in ['<background-result', '<system-update']) else None
        task_read_source = 'task-first-read' if first_tool else 'task-after-setup-read'
        task_first_read = task_read_pending and name == 'read' and success
        if name not in SETUP_ONLY or not success:
            task_read_pending = False
        first_tool = False

        if name == 'read' and success:
            info = file_for(inp.get('path', inp.get('filePath')), directory)
            if info:
                reads[info['id']] += 1
                file_info[info['id']] = info
                if task_first_read and first_read_task:
                    raw_docs.append({'query': first_read_task, 'gold': info['id'], 'scope': info['scope'], 'source': task_read_source, 'session': sid, 'message': mid, 'ordinal': ordinal, 'time': timestamp})
                    COUNTS['doc_first_read_gold_observed'] += 1
                if pending_doc:
                    scope_path = pending_doc.pop('_scope_path')
                    scope_repo = repo_for(pathlib.Path(scope_path)) if pathlib.Path(scope_path).exists() else None
                    if scope_repo and scope_repo[0] == info['scope']:
                        raw_docs.append({**pending_doc, 'gold': info['id'], 'scope': info['scope']})
                        COUNTS['doc_gold_observed'] += 1
                    else:
                        COUNTS['doc_scope_ambiguous'] += 1
            elif pending_doc:
                COUNTS['doc_read_ineligible'] += 1
        elif pending_doc:
            COUNTS['doc_next_tool_not_read'] += 1
        pending_doc = None
        if name in ['grep', 'glob'] and success:
            query = inp.get('pattern', inp.get('query'))
            if valid_query(query, 300):
                scope_path = inp.get('path', directory)
                scope_path = str(pathlib.Path(scope_path).expanduser())
                if not pathlib.Path(scope_path).is_absolute():
                    scope_path = str(pathlib.Path(directory) / scope_path)
                source_kind = name + '-operators' if re.search(r'[.*+?^$()|{}\[\]\\]', query) else name
                pending_doc = {'query': query.strip(), 'source': source_kind, 'session': sid, 'message': mid, 'ordinal': ordinal, 'time': timestamp, '_scope_path': scope_path}
            else:
                COUNTS['doc_query_ineligible'] += 1

        if name == 'execute':
            calls = part.get('state', {}).get('metadata', {}).get('toolCalls', [])
            if not isinstance(calls, list):
                COUNTS['tool_missing_actual_metadata'] += 1
                pending_tool = None
                continue
            group = []
            def consume(group):
                global pending_tool
                if not pending_tool or not group:
                    return
                if len(group) == 1 and group[0].get('status') == 'completed' and success:
                    gold = aliases.get(group[0].get('tool'))
                    if gold and tools[gold]['kind'] == 'tool':
                        scope = pending_tool['scope']
                        if not scope or tools[gold]['path'].startswith(scope.removeprefix('tools.') + '.') or tools[gold]['path'] == scope.removeprefix('tools.'):
                            raw_tools.append({**pending_tool, 'gold': gold})
                            COUNTS['tool_gold_observed'] += 1
                        else:
                            COUNTS['tool_scope_mismatch'] += 1
                    else:
                        COUNTS['tool_unavailable_gold'] += 1
                else:
                    COUNTS['tool_ambiguous_or_failed_next'] += 1
                pending_tool = None
            for call in calls:
                if not isinstance(call, dict):
                    continue
                if call.get('tool') == 'search':
                    consume(group)
                    group = []
                    if pending_tool:
                        COUNTS['tool_interrupted_search'] += 1
                    data = decode(call.get('input', {}))
                    query = data.get('query') if isinstance(data, dict) else data
                    scope = data.get('namespace', '') if isinstance(data, dict) else ''
                    if valid_query(query) and call.get('status') == 'completed':
                        pending_tool = {'query': query.strip(), 'scope': scope or '', 'source': 'tool', 'session': sid, 'message': mid, 'ordinal': ordinal, 'time': timestamp}
                    else:
                        pending_tool = None
                        COUNTS['tool_query_ineligible'] += 1
                else:
                    group.append(call)
            consume(group)
        elif pending_tool:
            COUNTS['tool_next_part_unrelated'] += 1
            pending_tool = None
    if (number + 1) % 500 == 0:
        print(json.dumps({'sessions_inspected': number + 1, 'parts': COUNTS['parts_inspected']}), flush=True)

# Candidate file pool is chosen independently of query relevance.
documents = []
bytes_used = 0
for ident, count in sorted(reads.items(), key=lambda item: (-item[1], item[0])):
    if count < 2 or len(documents) >= 1000:
        continue
    info = file_info[ident]
    try:
        text = pathlib.Path(info['path']).read_text(encoding='utf-8')
    except (UnicodeDecodeError, OSError):
        COUNTS['doc_snapshot_unreadable'] += 1
        continue
    if '\x00' in text or SENSITIVE.search(text):
        COUNTS['doc_snapshot_sensitive_or_binary'] += 1
        continue
    size = len(text.encode())
    if bytes_used + size > 32 * 1024 * 1024:
        COUNTS['doc_snapshot_byte_cap'] += 1
        continue
    documents.append({**info, 'text': text, 'sha256': digest(text), 'reads': count})
    bytes_used += size
scopes = collections.Counter(doc['scope'] for doc in documents)
doc_ids = {doc['id'] for doc in documents}
raw_docs = [row for row in raw_docs if row['gold'] in doc_ids and scopes[row['scope']] >= 20]


def freeze(rows, corpus):
    grouped = collections.defaultdict(list)
    for row in rows:
        normalized = ' '.join(row['query'].lower().split())
        grouped[(row['scope'], normalized)].append(row)
    clean = []
    for key, cases in grouped.items():
        if len({case['gold'] for case in cases}) != 1:
            COUNTS[corpus + '_conflicting_gold'] += 1
            continue
        row = min(cases, key=lambda value: (value['time'], value['session'], value['ordinal']))
        row['selection'] = digest('20261214|' + corpus + '|' + row['scope'] + '|' + row['query'] + '|' + row['gold'])
        clean.append(row)
    clean.sort(key=lambda row: row['selection'])
    return clean[:TARGET], len(clean)

queries_tools, available_tools = freeze(raw_tools, 'tools')
queries_docs, available_docs = freeze(raw_docs, 'documents')
protocol = pathlib.Path('docs/retrieval-rerun-protocol-2026-12-14.md').read_text()
if protocol != PROTOCOL:
    raise SystemExit('Protocol changed during extraction; no evidence written')
dataset = {'protocolSha256': digest(protocol), 'window': {'start': START, 'end': END}, 'tools': sorted(tools.values(), key=lambda item: item['id']), 'documents': documents, 'queries': {'tools': queries_tools, 'documents': queries_docs}, 'weights': [0.1, 0.25, 0.5, 0.75, 0.9], 'bootstrap': {'resamples': 2000, 'seed': 20261214, 'unit': 'session'}, 'exclusions': dict(COUNTS)}
encoded = json.dumps(dataset, sort_keys=True, ensure_ascii=False, separators=(',', ':'))
(OUT / 'dataset.json').write_text(encoded)
summary = {'protocolSha256': digest(protocol), 'datasetSha256': digest(encoded), 'scoringStarted': False, 'sessionsInspected': COUNTS['sessions_inspected'], 'partsInspected': COUNTS['parts_inspected'], 'toolsCandidates': sum(item['kind'] == 'tool' for item in tools.values()), 'skillCandidates': sum(item['kind'] == 'skill' for item in tools.values()), 'documentCandidates': len(documents), 'documentSnapshotBytes': bytes_used, 'eligibleUniqueQueries': {'tools': available_tools, 'documents': available_docs}, 'selectedQueries': {'tools': len(queries_tools), 'documents': len(queries_docs)}, 'selectedSessions': {kind: len({row['session'] for row in cases}) for kind, cases in dataset['queries'].items()}, 'sourceKinds': {kind: dict(collections.Counter(row['source'] for row in cases)) for kind, cases in dataset['queries'].items()}, 'weights': dataset['weights'], 'seconds': round(time.monotonic() - start, 3), 'exclusions': dict(COUNTS)}
(OUT / 'freeze-summary.json').write_text(json.dumps(summary, indent=2))
print(json.dumps(summary, indent=2), flush=True)
if len(queries_tools) < 100 or len({row['session'] for row in queries_tools}) < 20 or not queries_docs:
    raise SystemExit('Frozen evidence does not meet the amended pre-registered minimum; no scoring allowed.')

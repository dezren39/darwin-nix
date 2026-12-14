# SPDX-License-Identifier: MIT OR Apache-2.0
"""Independent downstream audit of every query/configuration, not a relevance model."""
import array
import collections
import hashlib
import json
import math
import pathlib
import random

base = pathlib.Path('.retrieval-rerun')
raw = (base / 'dataset.json').read_bytes()
data = json.loads(raw)
freeze = json.loads((base / 'freeze-summary.json').read_text())
report = json.loads((base / 'full-metrics.json').read_text())
lexical = json.loads((base / 'bm25-scores.json').read_text())
dense = json.loads((base / 'arctic-scores.json').read_text())
assert hashlib.sha256(raw).hexdigest() == freeze['datasetSha256'] == report['datasetSha256'] == lexical['datasetSha256'] == dense['datasetSha256']
assert hashlib.sha256(pathlib.Path('docs/retrieval-rerun-protocol-2026-12-14.md').read_bytes()).hexdigest() == freeze['protocolSha256']
assert data['weights'] == [.1, .25, .5, .75, .9]
vector_meta = json.loads((base / 'arctic-vector-manifest.json').read_text())
blob = (base / 'arctic-vectors.f32').read_bytes()
offsets = list(vector_meta['offsets'].values())
assert offsets and len(offsets) == len(set(offsets))
assert data['queries']['tools'] and data['queries']['documents']
assert vector_meta['datasetSha256'] == freeze['datasetSha256']
for offset in offsets:
    assert offset >= 0 and offset % (768 * 4) == 0 and offset + 768 * 4 <= len(blob)
    vector = array.array('f')
    vector.frombytes(blob[offset:offset + 768 * 4])
    assert len(vector) == 768 and all(math.isfinite(value) for value in vector)
    assert abs(sum(value * value for value in vector) - 1) < 1e-4
latency = json.loads((base / 'arctic-query-latency.json').read_text())
assert latency['datasetSha256'] == freeze['datasetSha256']


def percentile(values, p):
    values = sorted(values)
    x = p * (len(values) - 1)
    index = math.floor(x)
    return values[index] * (1 - (x - index)) + values[min(len(values) - 1, index + 1)] * (x - index)


def ranked(scores):
    return [ident for ident, score in sorted(scores.items(), key=lambda item: (-item[1], item[0]))]


def measures(ids, expected):
    position = ids.index(expected) + 1 if expected in ids else math.inf
    return [float(position <= 1), float(position <= 3), float(position <= 10), 0.0 if math.isinf(position) else 1.0 / position]


checked = 0
for corpus in ['tools', 'documents']:
    queries = data['queries'][corpus]
    actual_lex = {row['selection']: dict(row['scores']) for row in lexical['corpora'][corpus]}
    actual_dense = {row['selection']: dict(row['scores']) for row in dense['corpora'][corpus]}
    values = collections.defaultdict(list)
    for query in queries:
        left, right = actual_lex[query['selection']], actual_dense[query['selection']]
        if corpus == 'documents':
            eligible = {item['id'] for item in data['documents'] if item['scope'] == query['scope']}
        elif query['source'] == 'skill':
            eligible = {item['id'] for item in data['tools'] if item['kind'] == 'skill'}
        else:
            prefix = query['scope'].removeprefix('tools.')
            eligible = {item['id'] for item in data['tools'] if item['kind'] == 'tool' and (not prefix or item['path'] == prefix or item['path'].startswith(prefix + '.'))}
        assert set(right) == eligible
        assert query['gold'] in right and set(left).issubset(right)
        assert all(math.isfinite(value) and value > 0 for value in left.values())
        assert all(math.isfinite(value) and -1.001 <= value <= 1.001 for value in right.values())
        times = latency['times'][query['selection']]
        assert len(times) == 10 and all(math.isfinite(value) and value > 0 for value in times)
        all_ids = sorted(right)
        lvalues = [left.get(key, 0) for key in all_ids]
        rvalues = [right[key] for key in all_ids]
        lmin, lmax, rmin, rmax = min(lvalues), max(lvalues), min(rvalues), max(rvalues)
        lex_norm = [0 if lmax == lmin else (value - lmin) / (lmax - lmin) for value in lvalues]
        sem_norm = [0 if rmax == rmin else (value - rmin) / (rmax - rmin) for value in rvalues]
        values['BM25'].append(measures(ranked(left), query['gold']))
        values['Arctic'].append(measures(ranked(right), query['gold']))
        for weight in data['weights']:
            combined = dict(zip(all_ids, [weight * b + (1 - weight) * a for a, b in zip(lex_norm, sem_norm)]))
            values[f'Arctic-weight-{weight}'].append(measures(ranked(combined), query['gold']))
        rrf = collections.defaultdict(float)
        for ids in [ranked(left), ranked(right)]:
            for index, key in enumerate(ids, 1):
                rrf[key] += 1 / (60 + index)
        values['RRF-k60'].append(measures(ranked(rrf), query['gold']))
        checked += len(values)
    for stratum, expected in report['corpora'][corpus].items():
        indices = [i for i, query in enumerate(queries) if stratum == 'all' or query['source'] == stratum]
        groups = collections.defaultdict(list)
        for index in indices:
            groups[queries[index]['session']].append(index)
        sessions = sorted(groups)
        assert expected['queries'] == len(indices) and expected['sessions'] == len(sessions)
        rng = random.Random(data['bootstrap']['seed'])
        draws = [collections.Counter(rng.choices(sessions, k=len(sessions))) for _ in range(2000)]
        boot = {}
        for method, rows in values.items():
            totals = {sid: [sum(rows[index][m] for index in group) for m in range(4)] for sid, group in groups.items()}
            # Independently aggregate weighted cluster sums, not the implementation's flattened query lists.
            samples = [[sum(count * totals[sid][m] for sid, count in draw.items()) / sum(count * len(groups[sid]) for sid, count in draw.items()) for m in range(4)] for draw in draws]
            boot[method] = samples
            for m, metric in enumerate(['hit1', 'hit3', 'hit10', 'mrr']):
                point = sum(rows[index][m] for index in indices) / len(indices)
                result = expected['methods'][method][metric]
                assert abs(point - result['value']) < 1e-12
                assert abs(percentile([row[m] for row in samples], .025) - result['lo95']) < 1e-12
                assert abs(percentile([row[m] for row in samples], .975) - result['hi95']) < 1e-12
        for method, baselines in expected['pairedDifferences'].items():
            for baseline, metrics in baselines.items():
                for m, metric in enumerate(['hit1', 'hit3', 'hit10', 'mrr']):
                    deltas = [a[m] - b[m] for a, b in zip(boot[method], boot[baseline])]
                    assert abs(metrics[metric]['value'] - (expected['methods'][method][metric]['value'] - expected['methods'][baseline][metric]['value'])) < 1e-12
                    assert abs(percentile(deltas, .025) - metrics[metric]['lo95']) < 1e-12
                    assert abs(percentile(deltas, .975) - metrics[metric]['hi95']) < 1e-12
receipt = {'datasetSha256': freeze['datasetSha256'], 'queryConfigurationPairs': checked, 'vectorsValidated': len(offsets), 'uncachedLatencyRequests': sum(len(x) for x in latency['times'].values()), 'allPointMetricsAndClusterIntervalsRecomputed': True, 'candidateScopesValidated': True, 'newModelCalls': 0}
(base / 'independent-audit.json').write_text(json.dumps(receipt, indent=2))
print(json.dumps(receipt))

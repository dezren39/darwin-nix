# SPDX-License-Identifier: MIT OR Apache-2.0
"""Deterministic paired session-cluster bootstrap; no model-based relevance judgments."""
import collections
import json
import pathlib
import random
import time
import subprocess
import os

BASE = pathlib.Path('.retrieval-rerun')
BM25 = json.loads((BASE / 'bm25-scores.json').read_text())
ARCTIC = json.loads((BASE / 'arctic-scores.json').read_text()) if (BASE / 'arctic-scores.json').exists() else None
if ARCTIC and BM25['datasetSha256'] != ARCTIC['datasetSha256']:
    raise RuntimeError('Methods must use the identical frozen evidence set')
DATA = json.loads((BASE / 'dataset.json').read_text())
METRICS = ['hit1', 'hit3', 'hit10', 'mrr']


def quantile(values, q):
    ordered = sorted(values)
    position = (len(ordered) - 1) * q
    lower = int(position)
    fraction = position - lower
    return ordered[lower] + (ordered[min(len(ordered) - 1, lower + 1)] - ordered[lower]) * fraction


def evaluate(ranking, gold):
    rank = next((index + 1 for index, key in enumerate(ranking) if key == gold), None)
    return [int(rank is not None and rank <= k) for k in [1, 3, 10]] + [1 / rank if rank else 0]


def normalize(scores, candidates):
    values = {key: scores.get(key, 0) for key in candidates}
    low, high = min(values.values()), max(values.values())
    return {key: (value - low) / (high - low) if high > low else 0 for key, value in values.items()}


def ordered(scores):
    return sorted(scores, key=lambda key: (-scores[key], key))


def scope_candidates(corpus, row):
    if corpus == 'documents':
        return [item['id'] for item in DATA['documents'] if item['scope'] == row['scope']]
    if row['source'] == 'skill':
        return [item['id'] for item in DATA['tools'] if item['kind'] == 'skill']
    prefix = row['scope'].removeprefix('tools.')
    return [item['id'] for item in DATA['tools'] if item['kind'] == 'tool' and (not prefix or item['path'] == prefix or item['path'].startswith(prefix + '.'))]


report = {'bm25SourceSha256': BM25['sourceSha256'], 'datasetSha256': BM25['datasetSha256'], 'bootstrap': DATA['bootstrap'], 'arcticComplete': ARCTIC is not None and all(not row.get('queryInferenceLatencyPending', True) for row in ARCTIC['resources'].values()), 'corpora': {}, 'resources': {'BM25': BM25['resources']}}
if ARCTIC:
    report['resources']['Arctic'] = ARCTIC['resources']
    report['resources']['ArcticMemorySamples'] = [row for file in sorted(BASE.glob('arctic-memory-*.json')) for row in json.loads(file.read_text())]
    report['resources']['Fusion'] = {}
    manifest = json.loads((BASE / 'arctic-vector-manifest.json').read_text())
    report['resources']['ArcticPreparation'] = {'uniqueInputs': len(manifest['offsets']), 'batches': len(manifest['batches']), 'batchWallSeconds': sum(row['ms'] for row in manifest['batches']) / 1000, 'vectorBinaryBytes': (BASE / 'arctic-vectors.f32').stat().st_size}
    latency_path = BASE / 'arctic-query-latency.json'
    if latency_path.exists():
        query_latency = json.loads(latency_path.read_text())
        report['resources']['ArcticQueryColdStarts'] = query_latency['starts']
for corpus in ['tools', 'documents']:
    cases = BM25['corpora'][corpus]
    queries = DATA['queries'][corpus]
    if len(cases) != len(queries):
        raise RuntimeError('Missing BM25 queries')
    dense = {row['selection']: row for row in ARCTIC['corpora'][corpus]} if ARCTIC else {}
    methods = collections.defaultdict(list)
    fusion_times = collections.defaultdict(list)
    for case, query in zip(cases, queries):
        if case['selection'] != query['selection']:
            raise RuntimeError('Case order mismatch')
        lexical = dict(case['scores'])
        methods['BM25'].append(evaluate(ordered(lexical), case['gold']))
        if not ARCTIC:
            continue
        semantic = dict(dense[case['selection']]['scores'])
        candidates = scope_candidates(corpus, query)
        if set(semantic) != set(candidates):
            raise RuntimeError('Dense candidate scope mismatch')
        methods['Arctic'].append(evaluate(ordered(semantic), case['gold']))
        lex_norm, dense_norm = normalize(lexical, candidates), normalize(semantic, candidates)
        for weight in DATA['weights']:
            scores = {key: weight * dense_norm[key] + (1 - weight) * lex_norm[key] for key in candidates}
            methods[f'Arctic-weight-{weight}'].append(evaluate(ordered(scores), case['gold']))
        fusion = collections.Counter()
        for ranking in [ordered(lexical), ordered(semantic)]:
            for index, key in enumerate(ranking):
                fusion[key] += 1 / (61 + index)
        methods['RRF-k60'].append(evaluate(ordered(fusion), case['gold']))
        # Profile actual score-composition code, separate from model/lexical stages.
        for _ in range(10):
            for weight in DATA['weights']:
                began = time.perf_counter()
                left, right = normalize(lexical, candidates), normalize(semantic, candidates)
                ordered({key: weight * right[key] + (1 - weight) * left[key] for key in candidates})
                fusion_times[f'Arctic-weight-{weight}'].append((time.perf_counter() - began) * 1000)
            began = time.perf_counter()
            combined = collections.Counter()
            for ranking in [ordered(lexical), ordered(semantic)]:
                for index, key in enumerate(ranking):
                    combined[key] += 1 / (61 + index)
            ordered(combined)
            fusion_times['RRF-k60'].append((time.perf_counter() - began) * 1000)
    if ARCTIC:
        report['resources']['Fusion'][corpus] = {method: {'medianMs': quantile(values, .5), 'p95Ms': quantile(values, .95), 'repeats': 10, 'samples': len(values)} for method, values in fusion_times.items()}
        report['resources']['Fusion'][corpus]['sharedScoringProcessRssBytes'] = int(subprocess.check_output(['/bin/ps', '-o', 'rss=', '-p', str(os.getpid())], text=True).strip()) * 1024

    subsets = {'all': list(range(len(cases)))}
    for source in sorted({row['source'] for row in cases}):
        subsets[source] = [index for index, row in enumerate(cases) if row['source'] == source]
    report['corpora'][corpus] = {}
    for subset, indices in subsets.items():
        clusters = collections.defaultdict(list)
        for index in indices:
            clusters[cases[index]['session']].append(index)
        sessions = sorted(clusters)
        rng = random.Random(DATA['bootstrap']['seed'])
        # Same resampled query indices for every method and every paired comparison.
        draws = [[index for session in rng.choices(sessions, k=len(sessions)) for index in clusters[session]] for _ in range(DATA['bootstrap']['resamples'])]
        scores = {}
        distributions = {}
        for method, values in methods.items():
            point = [sum(values[index][metric] for index in indices) / len(indices) for metric in range(4)]
            boot = [[sum(values[index][metric] for index in draw) / len(draw) for metric in range(4)] for draw in draws]
            distributions[method] = boot
            scores[method] = {name: {'value': point[i], 'lo95': quantile([row[i] for row in boot], .025), 'hi95': quantile([row[i] for row in boot], .975)} for i, name in enumerate(METRICS)}
        paired = {}
        for method in methods:
            paired[method] = {}
            for baseline in ['BM25', 'Arctic']:
                if baseline not in methods or baseline == method:
                    continue
                paired[method][baseline] = {}
                for i, name in enumerate(METRICS):
                    differences = [left[i] - right[i] for left, right in zip(distributions[method], distributions[baseline])]
                    paired[method][baseline][name] = {'value': scores[method][name]['value'] - scores[baseline][name]['value'], 'lo95': quantile(differences, .025), 'hi95': quantile(differences, .975)}
        report['corpora'][corpus][subset] = {'queries': len(indices), 'sessions': len(sessions), 'methods': scores, 'pairedDifferences': paired}
name = 'full-metrics.json' if ARCTIC else 'bm25-metrics.json'
(BASE / name).write_text(json.dumps(report, indent=2))
print(json.dumps(report, indent=2))

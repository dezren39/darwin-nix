# SPDX-License-Identifier: MIT OR Apache-2.0
"""Independent arithmetic/signature oracles, without scoring the private evidence set."""
import ast
import json
import os
import pathlib
import subprocess
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
TREE = ast.parse((ROOT / 'scripts/retrieval-metrics.py').read_text())
NAMES = {'evaluate', 'quantile', 'normalize', 'ordered'}
FUNCTIONS = [node for node in TREE.body if isinstance(node, ast.FunctionDef) and node.name in NAMES]
SCOPE = {}
exec(compile(ast.Module(body=FUNCTIONS, type_ignores=[]), 'isolated-metric-functions', 'exec'), SCOPE)


class Metrics(unittest.TestCase):
    def test_known_rank(self):
        self.assertEqual(SCOPE['evaluate'](['a', 'b', 'gold'], 'gold'), [0, 1, 1, 1 / 3])

    def test_absence_is_zero_not_dropped(self):
        self.assertEqual(SCOPE['evaluate'](['a'], 'missing'), [0, 0, 0, 0])

    def test_metric_boundaries(self):
        self.assertEqual(SCOPE['evaluate'](['gold'], 'gold'), [1, 1, 1, 1])
        self.assertEqual(SCOPE['evaluate']([str(i) for i in range(10)] + ['gold'], 'gold'), [0, 0, 0, 1 / 11])

    def test_percentile_interpolation(self):
        self.assertEqual(SCOPE['quantile']([0, 2], .5), 1)
        self.assertEqual(SCOPE['quantile']([4, 0, 2], 0), 0)
        self.assertEqual(SCOPE['quantile']([4, 0, 2], 1), 4)

    def test_missing_lexical_score_is_zero(self):
        self.assertEqual(SCOPE['normalize']({'b': 3}, ['a', 'b']), {'a': 0, 'b': 1})

    def test_flat_scores_are_deterministic(self):
        self.assertEqual(SCOPE['normalize']({'a': 2, 'b': 2}, ['a', 'b']), {'a': 0, 'b': 0})
        self.assertEqual(SCOPE['ordered']({'b': 1, 'a': 1}), ['a', 'b'])

    def test_signature_names_are_parsed_not_executed(self):
        env = dict(os.environ)
        env['NODE_PATH'] = env.get('RETRIEVAL_TYPESCRIPT_PATH', str(pathlib.Path.home() / '.local/share/opencode/worktree/opencode-permission-zero/node_modules'))
        cases = [
            {'path': 'tool.a', 'signature': 'tools.tool.a({ /** documentation */ query: string; optional?: number }): Promise<unknown>'},
            {'path': 'tool.b', 'signature': 'tools.tool.b(): Promise<unknown>'},
            {'path': 'tool.c', 'signature': 'tools.tool.c(query: string): Promise<unknown>'},
        ]
        result = subprocess.run(['node', str(ROOT / 'scripts/retrieval-signatures.cjs')], input=json.dumps(cases), text=True, capture_output=True, check=True, env=env)
        self.assertEqual(json.loads(result.stdout), {'tool.a': ['query', 'optional'], 'tool.b': [], 'tool.c': ['query']})


if __name__ == '__main__':
    unittest.main()

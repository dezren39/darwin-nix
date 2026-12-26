#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Oracle: declared model/provider/global warming precedence, not zero for Opus."""
import importlib.util
import pathlib
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('warming_check', pathlib.Path(__file__).with_name('context-warming-check.py'))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class WarmingPolicyTests(unittest.TestCase):
    policy = {'global': False, 'providers': {'github-copilot': False},
              'models': {'github-copilot/claude-opus-5.5': True}}

    def events(self, models):
        markers = [(str(index), 2000, 'run') for index, _ in enumerate(models)]
        generations = [{'session': str(index), 'at': 2050, 'run': 'run',
                        'provider': 'github-copilot', 'model': model} for index, model in enumerate(models)]
        first = {str(index): 1000 for index, _ in enumerate(models)}
        return markers, generations, first

    def test_allowed_opus_warm_passes(self):
        result = check.evaluate_warming(*self.events(['claude-opus-5.5']), self.policy)
        self.assertTrue(result['pass'])
        self.assertEqual(result['allowed_warm_requests'], 1)
        self.assertEqual(result['forbidden_warm_requests'], [])

    def test_allowed_opus_plus_forbidden_sol_fails_only_for_sol(self):
        result = check.evaluate_warming(*self.events(['claude-opus-5.5', 'gpt-6.1-sol']), self.policy)
        self.assertFalse(result['pass'])
        self.assertEqual(result['allowed_warm_requests'], 1)
        self.assertEqual([event['model'] for event in result['forbidden_warm_requests']], ['gpt-6.1-sol'])

    def test_provider_default_beats_global_and_model_beats_provider(self):
        policy = {**self.policy, 'global': True}
        self.assertFalse(check.warming_allowed(policy, 'github-copilot', 'gpt-6.1-sol'))
        self.assertTrue(check.warming_allowed(policy, 'github-copilot', 'claude-opus-5.5'))
        self.assertTrue(check.warming_allowed({'global': {}}, 'other', 'model'))

    def test_unmatched_warm_is_unknown_not_success(self):
        markers, _, first = self.events(['claude-opus-5.5'])
        result = check.evaluate_warming(markers, [], first, self.policy)
        self.assertFalse(result['pass'])
        self.assertEqual(result['unmatched_warm_markers'], 1)

    def test_two_markers_one_generation_second_is_unmatched(self):
        # #2788: one generation request answers one warm marker; the
        # second marker must report unmatched, not double-count the
        # same allowed generation.
        markers = [('s', 2000, 'run'), ('s', 2010, 'run')]
        generations = [{'session': 's', 'at': 2050, 'run': 'run',
                        'provider': 'github-copilot', 'model': 'claude-opus-5.5'}]
        result = check.evaluate_warming(markers, generations, {'s': 1000}, self.policy)
        self.assertEqual(result['checked_warm_requests'], 1)
        self.assertEqual(result['allowed_warm_requests'], 1)
        self.assertEqual(result['unmatched_warm_markers'], 1)
        self.assertFalse(result['pass'])

    def test_index_keeps_window_boundaries_and_stable_equal_time_order(self):
        markers = [('s', 1000, 'run')]
        generations = [
            {'session': 's', 'at': 4001, 'run': 'run', 'provider': 'p', 'model': 'late'},
            {'session': 's', 'at': 1000, 'run': 'run', 'provider': 'p', 'model': 'first'},
            {'session': 's', 'at': 1000, 'run': 'run', 'provider': 'p', 'model': 'second'},
            {'session': 's', 'at': 4000, 'run': 'run', 'provider': 'p', 'model': 'boundary'},
            {'session': 's', 'at': 999, 'run': 'other', 'provider': 'p', 'model': 'wrong-run'},
        ]
        result = check.evaluate_warming(
            markers, generations, {'s': 1000},
            {'global': False, 'models': {'p/first': True}},
        )
        self.assertEqual(result['checked_warm_requests'], 1)
        self.assertEqual(result['allowed_warm_requests'], 1)
        self.assertEqual(result['forbidden_warm_requests'], [])
        self.assertTrue(result['pass'])

    def test_readonly_db_uri_encodes_query_and_fragment(self):
        # #2723: ?/# in the path must not become URI parameters.
        uri = check.readonly_db_uri('/tmp/a?mode=rwc#b.db')
        self.assertEqual(uri, 'file:/tmp/a%3Fmode%3Drwc%23b.db?mode=ro')

    def test_jsonc_layers_keep_model_override_without_mutating_sources(self):
        with tempfile.TemporaryDirectory() as directory:
            base = pathlib.Path(directory) / 'base.jsonc'
            project = pathlib.Path(directory) / 'project.jsonc'
            base.write_text('''{ // user intent
              "warming": false,
              "providers": { "github-copilot": {
                "settings": {"cache":{"warming":false}},
                "models": {"claude-opus-5.5":{"settings":{"cache":{"warming":true}}}},
              } },
            }''')
            project.write_text('{"warming":true}')
            original = base.read_bytes(), project.read_bytes()
            policy = check.load_policy([str(base), str(project)])
            self.assertTrue(check.warming_allowed(policy, 'github-copilot', 'claude-opus-5.5'))
            self.assertFalse(check.warming_allowed(policy, 'github-copilot', 'gpt-6.1-sol'))
            self.assertEqual((base.read_bytes(), project.read_bytes()), original)


if __name__ == '__main__':
    unittest.main()

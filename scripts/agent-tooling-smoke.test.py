# SPDX-License-Identifier: MIT OR Apache-2.0
"""Fixture tests for agent-tooling-smoke.py fake API recording (issue #2799)."""
import importlib.util
import pathlib
import sys
import threading
import unittest
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer

SCRIPT = pathlib.Path(__file__).with_name("agent-tooling-smoke.py")
spec = importlib.util.spec_from_file_location("agent_tooling_smoke", SCRIPT)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class FakeApiTest(unittest.TestCase):
    def test_non_get_requests_are_recorded(self):
        requests = []
        server = ThreadingHTTPServer(
            ("127.0.0.1", 0), module.kubernetes_api_handler(requests))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        base = f"http://127.0.0.1:{server.server_port}"
        try:
            with urllib.request.urlopen(base + "/api/v1/namespaces/smoke-test") as resp:
                self.assertEqual(resp.status, 200)
            for method in ("POST", "PUT", "DELETE"):
                req = urllib.request.Request(
                    base + "/api/v1/namespaces/default/secrets",
                    data=b"{}", method=method)
                with self.assertRaises(urllib.error.HTTPError) as caught:
                    urllib.request.urlopen(req)
                self.assertEqual(caught.exception.code, 404)
        finally:
            server.shutdown()
            server.server_close()
        self.assertEqual(requests, [
            ("GET", "/api/v1/namespaces/smoke-test"),
            ("POST", "/api/v1/namespaces/default/secrets"),
            ("PUT", "/api/v1/namespaces/default/secrets"),
            ("DELETE", "/api/v1/namespaces/default/secrets"),
        ])


class NonObjectReplyTest(unittest.TestCase):
    def test_array_line_is_named_failure_not_attribute_error(self):
        # #2849: a JSON array line used to crash reply.get in call().
        with self.assertRaises(AssertionError) as caught:
            module.Mcp([sys.executable, "-c", "print('[1,2]')"])
        self.assertIn("not an MCP response", str(caught.exception))


if __name__ == "__main__":
    unittest.main()

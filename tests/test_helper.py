import json
import os
from pathlib import Path
import subprocess
import tempfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread
import tomllib
import unittest


HELPER = Path(__file__).resolve().parents[1] / "bin" / "omarchy-copilot-proxy"


class CatalogHandler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_GET(self):
        if self.path == "/":
            status, body = 200, b"Server running"
        elif self.path == "/v1/models":
            if self.headers.get("Authorization") == "Bearer local-test-key":
                status = 200
                body = json.dumps({"data": [
                    {"id": "<b>invalid</b>"},
                    {
                        "id": "gpt-6.2-sol",
                        "supported_endpoints": ["/chat/completions", "/responses"],
                        "capabilities": {"supports": {"reasoning_effort": ["max", "<b>invalid</b>"]}},
                    },
                ]}).encode()
            else:
                status, body = 401, b"Unauthorized"
        else:
            status, body = 404, b"Not found"
        self.send_response(status)
        self.end_headers()
        self.wfile.write(body)


class HelperTest(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith("COPILOT_PROXY_")}
        self.env.update(HOME=str(self.home), XDG_CONFIG_HOME=str(self.home / "config"),
                        CLAUDE_CONFIG_DIR=str(self.home / "claude-account"),
                        CODEX_HOME=str(self.home / "codex-account"))

    def run_helper(self, command, *options):
        return subprocess.run([HELPER, command, "--service", "test-copilot-proxy", *options],
                              env=self.env, check=True, capture_output=True,
                              text=True, timeout=10).stdout

    def test_catalog_rejects_markup_and_reports_key_requirement(self):
        with ThreadingHTTPServer(("127.0.0.1", 0), CatalogHandler) as server:
            thread = Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                port = ["--port", str(server.server_port)]
                locked = json.loads(self.run_helper("status", *port))
                self.assertTrue(locked["reachable"])
                self.assertTrue(locked["proxy"]["locked"])
                unlocked = json.loads(self.run_helper("status", *port, "--api-key", "local-test-key"))
                self.assertFalse(unlocked["proxy"]["locked"])
                self.assertEqual(unlocked["proxy"]["modelCatalog"], [
                    {"id": "gpt-6.2-sol", "endpoints": ["/responses"], "efforts": ["max"], "context": 0},
                ])
            finally:
                server.shutdown()
                thread.join()

    def test_claude_defaults_and_effort(self):
        config = Path(self.env["CLAUDE_CONFIG_DIR"]) / "settings.json"
        self.run_helper("use-claude", "--api-key", "local-test-key")
        env = json.loads(config.read_text())["env"]
        self.assertEqual(env["ANTHROPIC_MODEL"], "claude-sonnet-5.6[1m]")
        self.assertEqual(env["ANTHROPIC_AUTH_TOKEN"], "local-test-key")
        self.assertEqual(env["CLAUDE_CODE_EFFORT_LEVEL"], "max")
        self.run_helper("use-claude", "--effort", "default")
        self.assertNotIn("CLAUDE_CODE_EFFORT_LEVEL", json.loads(config.read_text())["env"])

    def test_codex_defaults_and_unwire(self):
        config = Path(self.env["CODEX_HOME"]) / "config.toml"
        config.parent.mkdir()
        original = 'model = "original"\n\n[profiles.work]\nmodel = "work-model"\n'
        config.write_text(original)
        self.run_helper("use-codex", "--api-key", "local-test-key")
        wired = tomllib.loads(config.read_text())
        self.assertEqual(wired["model"], "gpt-6.2-sol")
        self.assertEqual(wired["model_reasoning_effort"], "max")
        self.assertEqual(wired["model_providers"]["copilot_proxy"]["experimental_bearer_token"], "local-test-key")
        self.run_helper("use-codex")
        self.run_helper("unset-codex")
        self.assertEqual(tomllib.loads(config.read_text()), tomllib.loads(original))


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""fish_proxy.py 单元测试：mock 上游 + 本地代理（随机端口、临时配置目录）。

运行：
    python3 -m unittest discover -s tools/tts_proxy -p 'test_*.py' -v
"""

import io
import json
import os
import stat
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import fish_proxy


# ---------------------------------------------------------------------------
# Mock 上游
# ---------------------------------------------------------------------------


class MockUpstreamHandler(BaseHTTPRequestHandler):
    """记录收到的请求，并按预设响应返回。"""

    def log_message(self, fmt, *args):
        return

    def _record(self):
        store = self.server.requests  # type: ignore[attr-defined]
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length > 0 else b""
        store.append(
            {
                "method": self.command,
                "path": self.path,
                "headers": {k.lower(): v for k, v in self.headers.items()},
                "body": body,
            }
        )

    def _respond(self):
        server = self.server  # type: ignore[attr-defined]
        if server.response_status == 429:
            body = json.dumps(
                {"status": 429, "message": "Too many requests."}
            ).encode("utf-8")
            self.send_response(429)
            self.send_header("Content-Type", "application/json")
            self.send_header("x-fish-error-code", "concurrency_exceeded")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        # 默认成功响应：原样回显请求体，便于断言转发内容。
        body = self._recorded_body()
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _recorded_body(self) -> bytes:
        rec = self.server.requests[-1]  # type: ignore[attr-defined]
        return rec["body"]

    def do_GET(self):
        self._record()
        self._respond()

    def do_POST(self):
        self._record()
        self._respond()


class MockUpstream(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, host="127.0.0.1"):
        self.requests = []
        self.response_status = 200
        super().__init__((host, 0), MockUpstreamHandler)

    @property
    def base_url(self) -> str:
        return f"http://{self.server_address[0]}:{self.server_address[1]}"


# ---------------------------------------------------------------------------
# 测试基类
# ---------------------------------------------------------------------------


class ProxyTestBase(unittest.TestCase):
    def setUp(self):
        self.tmp_dir = tempfile.mkdtemp(prefix="kikoflu-proxy-test-")
        # 写入假 Fish key（测试专用；真实 key 绝不进入测试或仓库）。
        self.fake_key = "test-key-1234567890"
        key_path = os.path.join(self.tmp_dir, fish_proxy.KEY_FILENAME)
        with open(key_path, "w", encoding="utf-8") as f:
            f.write(self.fake_key + "\n")
        os.chmod(key_path, 0o600)

        self.upstream = MockUpstream()
        self.up_thread = threading.Thread(target=self.upstream.serve_forever, daemon=True)
        self.up_thread.start()

        self.log_buffer = io.StringIO()
        self.proxy = fish_proxy.FishProxyServer(
            config_dir=self.tmp_dir,
            host="127.0.0.1",
            port=0,
            upstream_base=self.upstream.base_url,
            access_log=self.log_buffer,
        )
        self.proxy_thread = threading.Thread(
            target=self.proxy.serve_forever, daemon=True
        )
        self.proxy_thread.start()

        self.proxy_host, self.proxy_port = self.proxy.server_address
        self.proxy_base = f"http://{self.proxy_host}:{self.proxy_port}"

        # 读取自动生成的 token 供鉴权请求使用（仅测试内存内使用，不写入日志断言之外）。
        token_path = self.proxy.proxy_config.config_dir / fish_proxy.TOKEN_FILENAME
        self.token = token_path.read_text(encoding="utf-8").strip()

    def tearDown(self):
        self.proxy.server_close()
        self.upstream.server_close()

    def _request(self, method: str, path: str, body: bytes = None,
                 headers: dict = None, expect_error: bool = False):
        url = self.proxy_base + path
        req = urllib.request.Request(url=url, data=body, method=method)
        for k, v in (headers or {}).items():
            req.add_header(k, v)
        try:
            with urllib.request.urlopen(req, timeout=10) as resp:
                return resp.status, dict(resp.headers), resp.read()
        except urllib.error.HTTPError as err:
            body = err.read()
            if expect_error:
                return err.code, dict(err.headers), body
            raise

    def tearDownChecks(self):
        pass


# ---------------------------------------------------------------------------
# 测试用例
# ---------------------------------------------------------------------------


class FishProxyTests(ProxyTestBase):
    def test_health_ok_and_no_secret_leak(self):
        status, headers, body = self._request("GET", "/health")
        self.assertEqual(status, 200)
        data = json.loads(body.decode("utf-8"))
        self.assertTrue(data["ok"])
        self.assertTrue(data["key_configured"])
        self.assertEqual(data["upstream"], self.upstream.base_url)
        # 响应中不得出现 key 或 token。
        self.assertNotIn(self.fake_key, body.decode("utf-8"))
        self.assertNotIn(self.token, body.decode("utf-8"))

    def test_token_file_auto_generated_with_600_permission(self):
        token_path = self.tmp_dir + "/" + fish_proxy.TOKEN_FILENAME
        self.assertTrue(os.path.exists(token_path))
        mode = stat.S_IMODE(os.stat(token_path).st_mode)
        self.assertEqual(mode, 0o600)
        self.assertTrue(self.token)

    def test_missing_token_returns_401(self):
        status, _, body = self._request(
            "POST", "/fish/v1/tts", body=b'{"text":"hi"}',
            headers={"Content-Type": "application/json"}, expect_error=True,
        )
        self.assertEqual(status, 401)
        data = json.loads(body.decode("utf-8"))
        self.assertFalse(data["ok"])

    def test_wrong_token_returns_401(self):
        status, _, body = self._request(
            "GET", "/fish/model",
            headers={"X-Kikoflu-Token": "wrong-token"}, expect_error=True,
        )
        self.assertEqual(status, 401)
        self.assertNotIn(self.token, body.decode("utf-8"))

    def test_tts_forwards_body_model_header_and_injects_authorization(self):
        payload = json.dumps(
            {"text": "你好", "reference_id": "voice-1", "format": "mp3"}
        ).encode("utf-8")
        headers = {
            "Content-Type": "application/json",
            "model": "s3-pro-free",
            "X-Kikoflu-Token": self.token,
        }
        status, _, body = self._request("POST", "/fish/v1/tts", body=payload, headers=headers)
        self.assertEqual(status, 200)
        self.assertEqual(body, payload)

        self.assertEqual(len(self.upstream.requests), 1)
        rec = self.upstream.requests[0]
        self.assertEqual(rec["method"], "POST")
        self.assertEqual(rec["path"], "/v1/tts")
        # 注入 Authorization。
        self.assertEqual(rec["headers"]["authorization"], "Bearer " + self.fake_key)
        # model 请求头被保留。
        self.assertEqual(rec["headers"]["model"], "s3-pro-free")
        # Content-Type 被保留。
        self.assertEqual(rec["headers"]["content-type"], "application/json")
        # 上游收到的 body 与原始字节一致。
        self.assertEqual(rec["body"], payload)
        # 客户端 token 不应出现在转发给上游的请求头中。
        self.assertNotIn("x-kikoflu-token", rec["headers"])

    def test_model_multipart_forwarded_as_is(self):
        boundary = "kikoflu-test-boundary-123"
        body = (
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="type"\r\n\r\ntts\r\n'
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="title"\r\n\r\n测试音色\r\n'
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="train_mode"\r\n\r\nfast\r\n'
            f"--{boundary}--\r\n"
        ).encode("utf-8")
        headers = {
            "Content-Type": f"multipart/form-data; boundary={boundary}",
            "X-Kikoflu-Token": self.token,
        }
        status, _, resp_body = self._request("POST", "/fish/model", body=body, headers=headers)
        self.assertEqual(status, 200)
        self.assertEqual(resp_body, body)

        rec = self.upstream.requests[0]
        self.assertEqual(rec["method"], "POST")
        self.assertEqual(rec["path"], "/model")
        self.assertEqual(
            rec["headers"]["content-type"],
            f"multipart/form-data; boundary={boundary}",
        )
        self.assertEqual(rec["headers"]["authorization"], "Bearer " + self.fake_key)
        self.assertEqual(rec["body"], body)

    def test_get_model_forwarded_with_authorization(self):
        headers = {"X-Kikoflu-Token": self.token}
        status, _, body = self._request("GET", "/fish/model", headers=headers)
        self.assertEqual(status, 200)
        rec = self.upstream.requests[0]
        self.assertEqual(rec["method"], "GET")
        self.assertEqual(rec["path"], "/model")
        self.assertEqual(rec["headers"]["authorization"], "Bearer " + self.fake_key)

    def test_unknown_path_returns_404(self):
        status, _, body = self._request(
            "GET", "/fish/unknown", headers={"X-Kikoflu-Token": self.token},
            expect_error=True,
        )
        self.assertEqual(status, 404)
        status2, _, _ = self._request("POST", "/admin", expect_error=True)
        self.assertEqual(status2, 404)
        # 404 不应触达上游。
        self.assertEqual(len(self.upstream.requests), 0)

    def test_upstream_429_status_and_body_relayed(self):
        self.upstream.response_status = 429
        headers = {
            "Content-Type": "application/json",
            "model": "s3-pro-free",
            "X-Kikoflu-Token": self.token,
        }
        status, resp_headers, body = self._request(
            "POST", "/fish/v1/tts", body=b'{"text":"hi"}', headers=headers,
            expect_error=True,
        )
        self.assertEqual(status, 429)
        self.assertEqual(resp_headers.get("x-fish-error-code"), "concurrency_exceeded")
        data = json.loads(body.decode("utf-8"))
        self.assertEqual(data["status"], 429)

    def test_logs_contain_no_key_or_token(self):
        # 发起若干已鉴权与未鉴权请求。
        self._request(
            "GET", "/health",
        )
        self._request(
            "POST", "/fish/v1/tts", body=b'{"text":"hi"}',
            headers={"Content-Type": "application/json", "model": "s3-pro-free",
                     "X-Kikoflu-Token": self.token},
        )
        self._request(
            "POST", "/fish/v1/tts", body=b'{"text":"hi"}',
            headers={"Content-Type": "application/json"}, expect_error=True,
        )
        log_text = self.log_buffer.getvalue()
        self.assertNotIn(self.fake_key, log_text)
        self.assertNotIn(self.token, log_text)
        # 日志只允许出现方法、路径、状态、耗时等非敏感字段。
        self.assertIn("status=", log_text)
        self.assertIn("elapsed_ms=", log_text)


if __name__ == "__main__":
    unittest.main(verbosity=2)

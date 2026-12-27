#!/usr/bin/env python3
"""Local-only stdio transport for CET's temporary workspace."""
import http.client
import json
import os
import re
import sys
from urllib.parse import urlsplit

LIMIT = 512 * 1024


def output(payload):
    data = json.dumps(payload, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
    sys.stdout.buffer.write(data.encode("utf-8") + b"\n")
    sys.stdout.buffer.flush()


def fail(identifier, code, message):
    output({"jsonrpc": "2.0", "id": identifier, "error": {"code": code, "message": message}})


def main():
    url = os.environ.get("CET_MCP_URL", "")
    token = os.environ.pop("CET_MCP_TOKEN", "")
    if not re.fullmatch(r"http://127\.0\.0\.1:[1-9][0-9]{0,4}/mcp", url) or not re.fullmatch(
            r"[A-Za-z0-9_-]{43}", token):
        sys.stderr.write("Set CET_MCP_URL and CET_MCP_TOKEN from CET's local access panel.\n")
        return 2
    try:
        port = urlsplit(url).port
    except ValueError:
        return 2
    headers = {"Authorization": "Bearer " + token, "Content-Type": "application/json"}
    while True:
        line = sys.stdin.buffer.readline(LIMIT + 1)
        if not line:
            break
        if len(line) > LIMIT:
            fail(None, -32600, "Request exceeds the workspace limit")
            return 1
        try:
            msg = json.loads(line)
        except (ValueError, RecursionError):
            fail(None, -32700, "Invalid JSON")
            continue
        if not isinstance(msg, dict) or not isinstance(msg.get("method"), str) or msg.get("jsonrpc") != "2.0":
            fail(None, -32600, "Invalid request")
            continue
        identifier = msg.get("id")
        if identifier is not None and type(identifier) not in (str, int):
            fail(None, -32600, "Invalid request id")
            continue
        if "id" not in msg and not msg["method"].startswith("notifications/"):
            continue
        if msg["method"] == "initialize" and "Mcp-Session-Id" in headers:
            fail(identifier, -32600, "Session already initialized")
            continue
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=25)
        try:
            conn.request("POST", "/mcp", line.rstrip(b"\r\n"), headers)
            response = conn.getresponse()
            if response.status == 202 and "id" not in msg:
                continue
            if response.status != 200:
                if "id" in msg:
                    fail(identifier, -32000, "CET refused the request. Check session and permissions.")
                if response.status in (401, 403, 404, 410):
                    return 1
                continue
            if msg["method"] == "initialize":
                session = response.getheader("Mcp-Session-Id", "")
                if not re.fullmatch(r"[A-Za-z0-9_-]{43}", session):
                    raise ValueError("invalid session")
                headers["Mcp-Session-Id"] = session
            raw = response.read(8 * 1024 * 1024 + 1)
            if len(raw) > 8 * 1024 * 1024:
                raise ValueError("oversized response")
            result = json.loads(raw)
            if not isinstance(result, dict) or result.get("id") != identifier or result.get("jsonrpc") != "2.0":
                raise ValueError("mismatched reply")
            if "id" in msg:
                output(result)
        except (OSError, ValueError, RecursionError, http.client.HTTPException):
            if "id" in msg:
                fail(identifier, -32000, "CET transport failed. Request not retried.")
            return 1
        finally:
            conn.close()
    if "Mcp-Session-Id" in headers:
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
        try:
            conn.request("DELETE", "/mcp", headers=headers)
            conn.getresponse().read(1024)
        except (OSError, http.client.HTTPException):
            pass
        finally:
            conn.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Minimal HTTP + WebSocket relay server for QuaX Mod sync behind Cloudflare Tunnel.

Listens on 127.0.0.1:8766 (by default) under a configurable path prefix (default: /quax-sync).
Designed to sit directly behind `cloudflared` (no self-signed certs or open ports needed):

  - WebSocket tunnel endpoint:  GET  {PREFIX}/tunnel   (collector phone connects outbound)
  - Proxy API endpoints:        ANY  {PREFIX}/v1/{path} (main phone calls these)
  - Health endpoint:            GET  {PREFIX}/health    (local / monitoring check)

Frame protocol (100% aligned with lib/sync/sync_relay_tunnel.dart):
  - Relay -> Collector request:  {"id": str, "method": str, "path": "/v1/...", "headers": dict, "body_b64": str}
  - Collector -> Relay response: {"id": str, "status": int, "headers": dict, "body_b64": str}
  - Heartbeat frames:            {"type": "ping", "ts": int} / {"type": "pong", "ts": int}

Environment variables:
  RELAY_HOST          Bind host (default: 127.0.0.1)
  RELAY_PORT          Bind port (default: 8766)
  RELAY_PREFIX        Base URL prefix (default: /quax-sync)
  RELAY_TUNNEL_TOKEN  Bearer token required for {PREFIX}/tunnel
  RELAY_CLIENT_TOKEN  Optional separate Bearer token for {PREFIX}/v1/* (defaults to RELAY_TUNNEL_TOKEN)
  RELAY_TIMEOUT_SEC   Per-request proxy timeout in seconds (default: 45)
  RELAY_HEARTBEAT_SEC WebSocket heartbeat interval in seconds (default: 35)
"""

from __future__ import annotations

import asyncio
import base64
import hmac
import json
import logging
import os
import time
import uuid
from typing import Dict, Optional

from aiohttp import WSMsgType, web

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("quax-relay")

HOP_BY_HOP_HEADERS = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "content-length",
    "host",
}


def _normalize_prefix(raw: str) -> str:
    value = raw.strip()
    if not value or value == "/":
        return ""
    if not value.startswith("/"):
        value = "/" + value
    return value.rstrip("/")


def _extract_bearer(headers: web.HeaderProxy) -> str:
    auth = headers.get("Authorization", "")
    if len(auth) > 7 and auth[:7].lower() == "bearer ":
        return auth[7:].strip()
    return ""


def _constant_time_eq(a: str, b: str) -> bool:
    return hmac.compare_digest(a.encode("utf-8"), b.encode("utf-8"))


class RelayState:
    def __init__(self, tunnel_token: str, client_token: str, timeout_sec: float, heartbeat_sec: float) -> None:
        self.tunnel_token = tunnel_token
        self.client_token = client_token
        self.timeout_sec = timeout_sec
        self.heartbeat_sec = heartbeat_sec
        self.active_ws: Optional[web.WebSocketResponse] = None
        self.active_since: Optional[float] = None
        self.pending: Dict[str, asyncio.Future[dict]] = {}
        self._lock = asyncio.Lock()

    async def set_active(self, ws: web.WebSocketResponse) -> None:
        old_ws: Optional[web.WebSocketResponse] = None
        async with self._lock:
            old_ws = self.active_ws
            self.active_ws = ws
            self.active_since = time.time()
        if old_ws is not None and old_ws is not ws and not old_ws.closed:
            log.info("Replacing previous collector WebSocket tunnel")
            await old_ws.close(code=4001, message=b"replaced")

    async def clear_active(self, ws: web.WebSocketResponse) -> None:
        async with self._lock:
            if self.active_ws is ws:
                self.active_ws = None
                self.active_since = None
                for req_id, fut in list(self.pending.items()):
                    if not fut.done():
                        fut.set_exception(ConnectionError("collector disconnected"))
                    self.pending.pop(req_id, None)

    def resolve(self, req_id: str, frame: dict) -> None:
        fut = self.pending.pop(req_id, None)
        if fut is not None and not fut.done():
            fut.set_result(frame)


async def handle_health(request: web.Request) -> web.Response:
    state: RelayState = request.app["state"]
    connected = state.active_ws is not None and not state.active_ws.closed
    return web.json_response(
        {
            "ok": True,
            "collector_connected": connected,
            "collector_since": int(state.active_since * 1000) if state.active_since else None,
            "pending_requests": len(state.pending),
        }
    )


async def handle_tunnel(request: web.Request) -> web.StreamResponse:
    state: RelayState = request.app["state"]
    token = _extract_bearer(request.headers)
    if not state.tunnel_token or not _constant_time_eq(token, state.tunnel_token):
        return web.json_response({"error": "unauthorized"}, status=401)

    ws = web.WebSocketResponse(heartbeat=state.heartbeat_sec, max_msg_size=16 * 1024 * 1024)
    await ws.prepare(request)
    await state.set_active(ws)
    log.info("Collector tunnel connected from %s", request.remote)

    try:
        async for msg in ws:
            if msg.type != WSMsgType.TEXT:
                continue
            try:
                frame = json.loads(msg.data)
            except ValueError:
                continue
            if not isinstance(frame, dict):
                continue

            msg_type = frame.get("type")
            if msg_type == "ping":
                await ws.send_json({"type": "pong", "ts": frame.get("ts", int(time.time() * 1000))})
                continue
            if msg_type == "pong":
                continue

            req_id = frame.get("id")
            if isinstance(req_id, str):
                state.resolve(req_id, frame)
    finally:
        await state.clear_active(ws)
        log.info("Collector tunnel disconnected")

    return ws


async def handle_proxy(request: web.Request) -> web.Response:
    state: RelayState = request.app["state"]
    token = _extract_bearer(request.headers)
    if not state.client_token or not _constant_time_eq(token, state.client_token):
        return web.json_response({"error": "unauthorized"}, status=401)

    ws = state.active_ws
    if ws is None or ws.closed:
        return web.json_response({"error": "collector_offline"}, status=503)

    tail = request.match_info.get("tail", "")
    normalized_path = f"/v1/{tail}" if tail else "/v1"
    if request.query_string:
        normalized_path = f"{normalized_path}?{request.query_string}"

    body = await request.read()
    fwd_headers = {
        k.lower(): v for k, v in request.headers.items() if k.lower() not in HOP_BY_HOP_HEADERS
    }
    req_id = uuid.uuid4().hex
    loop = asyncio.get_running_loop()
    fut: asyncio.Future[dict] = loop.create_future()
    state.pending[req_id] = fut

    try:
        await ws.send_json(
            {
                "id": req_id,
                "method": request.method,
                "path": normalized_path,
                "headers": fwd_headers,
                "body_b64": base64.b64encode(body).decode("ascii") if body else "",
            }
        )
        resp_frame = await asyncio.wait_for(fut, timeout=state.timeout_sec)
    except asyncio.TimeoutError:
        state.pending.pop(req_id, None)
        return web.json_response({"error": "collector_timeout"}, status=504)
    except Exception:
        state.pending.pop(req_id, None)
        return web.json_response({"error": "collector_disconnected"}, status=502)

    status = int(resp_frame.get("status", 502))
    raw_headers = resp_frame.get("headers") or {}
    resp_headers = {
        str(k): str(v) for k, v in raw_headers.items() if str(k).lower() not in HOP_BY_HOP_HEADERS
    }
    body_b64 = resp_frame.get("body_b64") or ""
    resp_body = base64.b64decode(body_b64) if body_b64 else b""
    return web.Response(status=status, headers=resp_headers, body=resp_body)


def create_app(
    *,
    tunnel_token: str,
    client_token: Optional[str] = None,
    prefix: str = "/quax-sync",
    timeout_sec: float = 45.0,
    heartbeat_sec: float = 35.0,
) -> web.Application:
    effective_prefix = _normalize_prefix(prefix)
    app = web.Application(client_max_size=4 * 1024 * 1024)
    app["state"] = RelayState(
        tunnel_token=tunnel_token,
        client_token=client_token if client_token is not None else tunnel_token,
        timeout_sec=timeout_sec,
        heartbeat_sec=heartbeat_sec,
    )
    app.router.add_get(f"{effective_prefix}/health", handle_health)
    app.router.add_get(f"{effective_prefix}/tunnel", handle_tunnel)
    app.router.add_route("*", f"{effective_prefix}/v1", handle_proxy)
    app.router.add_route("*", f"{effective_prefix}/v1/{{tail:.*}}", handle_proxy)
    return app


def main() -> None:
    host = os.environ.get("RELAY_HOST", "127.0.0.1")
    port = int(os.environ.get("RELAY_PORT", "8766"))
    prefix = os.environ.get("RELAY_PREFIX", "/quax-sync")
    tunnel_token = os.environ.get("RELAY_TUNNEL_TOKEN", "")
    client_token = os.environ.get("RELAY_CLIENT_TOKEN") or tunnel_token
    timeout_sec = float(os.environ.get("RELAY_TIMEOUT_SEC", "45"))
    heartbeat_sec = float(os.environ.get("RELAY_HEARTBEAT_SEC", "35"))

    if not tunnel_token:
        raise SystemExit("RELAY_TUNNEL_TOKEN must be set before starting quax-relay")

    app = create_app(
        tunnel_token=tunnel_token,
        client_token=client_token,
        prefix=prefix,
        timeout_sec=timeout_sec,
        heartbeat_sec=heartbeat_sec,
    )
    log.info("Starting quax-relay on %s:%d prefix=%s heartbeat=%ss", host, port, _normalize_prefix(prefix), heartbeat_sec)
    web.run_app(app, host=host, port=port, access_log=None)


if __name__ == "__main__":
    main()

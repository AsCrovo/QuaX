# QuaX Sync Relay Server

Minimal HTTP + WebSocket reverse-tunnel relay designed to run on `127.0.0.1:8766` behind Cloudflare Tunnel (`cloudflared`).

## Features

- Single-file `aiohttp` service (`relay_server.py`) with zero bloat.
- Constant-time `Authorization: Bearer` validation for both `{PREFIX}/tunnel` and `{PREFIX}/v1/*`.
- Single active collector replacement: a newer phone tunnel connection cleanly replaces the stale socket (close code `4001`).
- 35-second WebSocket heartbeat + JSON `ping`/`pong` handling to stay well under Cloudflare Tunnel's 100s idle timeout.
- Transparent forwarding of `gzip` responses (`content-encoding: gzip`) and normalization of `{PREFIX}/v1/...` -> `/v1/...`.

## Install & Run

```bash
pip install -r requirements.txt
export RELAY_TUNNEL_TOKEN="$(openssl rand -hex 32)"
# Optional: separate token for main phone requests
# export RELAY_CLIENT_TOKEN="<client-token>"
python3 relay_server.py
```

## Cloudflare Tunnel (`cloudflared`) Ingress Example

Add a path-scoped rule above the catch-all rule in `/etc/cloudflared/config.yml`:

```yaml
ingress:
  - hostname: relay.example.com
    path: /quax-sync/.*
    service: http://127.0.0.1:8766
  - service: http_status:404
```

Then configure:
- Old collector phone relay URL: `wss://relay.example.com/quax-sync/tunnel`
- Main phone remote sync base URL: `https://relay.example.com/quax-sync`

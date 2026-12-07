#!/usr/bin/env python3
"""Idempotently create the default OpenViking account + admin user, then write ovcli.conf.

Environment
-----------
ROOT_API_KEY       root admin key (required)
OPENVIKING_URL     server base url, default http://127.0.0.1:1933
ADMIN_ACCOUNT_ID   account id, default "default"
ADMIN_USER_ID      user id, default "admin"
DATA_DIR           mounted config dir, default <script dir>/data
"""

import json
import os
import pathlib
import sys
import urllib.error
import urllib.request

BASE = os.environ.get("OPENVIKING_URL", "http://127.0.0.1:1933").rstrip("/")
ROOT = (os.environ.get("ROOT_API_KEY") or "").strip()
ACCOUNT = os.environ.get("ADMIN_ACCOUNT_ID", "default")
USER = os.environ.get("ADMIN_USER_ID", "admin")
DATA_DIR = pathlib.Path(
    os.environ.get("DATA_DIR", pathlib.Path(__file__).resolve().parent / "data")
)

if not ROOT:
    sys.exit("[bootstrap] ROOT_API_KEY is not set")


def call(method: str, path: str, payload=None):
    body = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(
        BASE + path,
        data=body,
        method=method,
        headers={"X-API-Key": ROOT, "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.status, json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as exc:
        raw = exc.read() or b"{}"
        try:
            return exc.code, json.loads(raw)
        except ValueError:
            return exc.code, {"raw": raw.decode("utf-8", "replace")}
    except Exception as exc:  # noqa: BLE001 - network level failure
        return 0, {"error": {"code": "NETWORK", "message": str(exc)}}


def error_code(body) -> str:
    return ((body or {}).get("error") or {}).get("code", "")


user_key = None

status, body = call(
    "POST", "/api/v1/admin/accounts", {"account_id": ACCOUNT, "admin_user_id": USER}
)

if status in (200, 201):
    user_key = (body.get("result") or {}).get("user_key")
    print(f"[bootstrap] created account '{ACCOUNT}' with admin '{USER}'")
elif error_code(body) == "ALREADY_EXISTS":
    print(f"[bootstrap] account '{ACCOUNT}' already exists, checking user '{USER}'")
    status, body = call(
        "POST", f"/api/v1/admin/accounts/{ACCOUNT}/users",
        {"user_id": USER, "role": "admin"},
    )
    if status in (200, 201):
        user_key = (body.get("result") or {}).get("user_key")
        print(f"[bootstrap] created admin user '{USER}'")
    elif error_code(body) in ("ALREADY_EXISTS", "CONFLICT"):
        print(f"[bootstrap] user '{USER}' already exists (key is not re-issued)")
    else:
        print(f"[bootstrap] failed to create user: {status} {body}", file=sys.stderr)
else:
    print(f"[bootstrap] failed to create account: {status} {body}", file=sys.stderr)
    sys.exit(1)

# ovcli.conf lives inside the mounted dir so the container CLI / bot can use it.
ovcli_path = DATA_DIR / "ovcli.conf"
current = {}
if ovcli_path.exists():
    try:
        current = json.loads(ovcli_path.read_text(encoding="utf-8"))
    except ValueError:
        current = {}

current["url"] = BASE
current["root_api_key"] = ROOT
if user_key:
    current["api_key"] = user_key

DATA_DIR.mkdir(parents=True, exist_ok=True)
ovcli_path.write_text(
    json.dumps(current, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
)
os.chmod(ovcli_path, 0o600)
print(f"[bootstrap] wrote {ovcli_path}")

if user_key:
    print(f"[bootstrap] user API key (store it safely): {user_key}")
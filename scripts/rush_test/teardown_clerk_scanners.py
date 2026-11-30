#!/usr/bin/env python3
"""Delete synthetic load-test scanner users from a Clerk development instance.

Runs from the operator's laptop (no Rails/Render shell needed) using the Clerk
development secret key and the CLERK_USER_IDS printed by seed_scanners.rb:

  CLERK_SECRET_KEY=sk_test_... CLERK_USER_IDS=user_1,user_2 \\
    python3 scripts/rush_test/teardown_clerk_scanners.py

Safety rails:
  - Refuses any live key (sk_live_) and requires sk_test_*.
  - Fetches each user first (GET /v1/users/{id}) and refuses to delete unless
    the user has a load-scanner-*+clerk_test@example.com email AND
    public_metadata.hafapass_rush_test == true.
  - Treats 404 as already deleted (idempotent).
  - Never prints CLERK_SECRET_KEY.
"""
import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_CLERK_API = "https://api.clerk.com/v1"
TEST_KEY_RE = re.compile(r"^sk_test_[A-Za-z0-9]+$")
SYNTHETIC_EMAIL_RE = re.compile(r"^load-scanner-[a-z0-9_-]+\+clerk_test@example\.com$", re.IGNORECASE)


class RefusedError(RuntimeError):
    pass


def validate_secret_key(secret_key):
    key = (secret_key or "").strip()
    if not key:
        raise RefusedError("CLERK_SECRET_KEY is required")
    if key.startswith("sk_live_"):
        raise RefusedError("Refusing live Clerk secret key (sk_live_)")
    if not TEST_KEY_RE.match(key):
        raise RefusedError("CLERK_SECRET_KEY must be a Clerk development secret key (sk_test_...)")
    return key


def is_synthetic_scanner_user(user):
    if not isinstance(user, dict):
        return False
    metadata = user.get("public_metadata")
    if not isinstance(metadata, dict) or metadata.get("hafapass_rush_test") is not True:
        return False
    emails = [
        entry.get("email_address", "")
        for entry in (user.get("email_addresses") or [])
        if isinstance(entry, dict)
    ]
    return any(SYNTHETIC_EMAIL_RE.match(str(addr)) for addr in emails)


def default_requester(method, url, headers):
    req = urllib.request.Request(url, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            return resp.status, resp.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as err:
        return err.code, err.read().decode("utf-8", errors="replace")


def delete_clerk_users(user_ids, secret_key, api_base=DEFAULT_CLERK_API, requester=default_requester):
    key = validate_secret_key(secret_key)
    base = api_base.rstrip("/")
    headers = {"Authorization": f"Bearer {key}", "Accept": "application/json"}

    ids = []
    seen = set()
    for raw in user_ids:
        uid = str(raw).strip()
        if uid and uid not in seen:
            seen.add(uid)
            ids.append(uid)

    if not ids:
        raise RefusedError("CLERK_USER_IDS (or --user-id) is required and must not be empty")

    deleted, not_found, refused, errors = [], [], [], []
    for uid in ids:
        encoded = urllib.parse.quote(uid, safe="")
        url = f"{base}/users/{encoded}"
        try:
            status, body = requester("GET", url, headers)
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            errors.append({"clerk_user_id": uid, "step": "get", "error": str(exc)})
            continue
        if status == 404:
            not_found.append(uid)
            continue
        if not (200 <= status < 300):
            errors.append({"clerk_user_id": uid, "step": "get", "status": status})
            continue
        try:
            user = json.loads(body) if body else {}
        except json.JSONDecodeError:
            errors.append({"clerk_user_id": uid, "step": "parse", "status": status})
            continue
        if not is_synthetic_scanner_user(user):
            refused.append({"clerk_user_id": uid, "error": "missing load-scanner synthetic marker"})
            continue

        try:
            del_status, _del_body = requester("DELETE", url, headers)
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            errors.append({"clerk_user_id": uid, "step": "delete", "error": str(exc)})
            continue
        if del_status == 404:
            not_found.append(uid)
        elif 200 <= del_status < 300:
            deleted.append(uid)
        else:
            errors.append({"clerk_user_id": uid, "step": "delete", "status": del_status})

    return {"deleted": deleted, "not_found": not_found, "refused": refused, "errors": errors}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--user-id", action="append", default=[], help="Clerk user_... ID (repeatable; or set CLERK_USER_IDS)")
    parser.add_argument("--api-base", default=os.environ.get("CLERK_API_URL", DEFAULT_CLERK_API))
    args = parser.parse_args(argv)

    env_ids = [item.strip() for item in os.environ.get("CLERK_USER_IDS", "").split(",") if item.strip()]
    user_ids = args.user_id or env_ids

    try:
        result = delete_clerk_users(user_ids, os.environ.get("CLERK_SECRET_KEY", ""), api_base=args.api_base)
    except RefusedError as exc:
        print(f"REFUSED: {exc}", file=sys.stderr)
        return 2

    print(json.dumps(result, indent=2))
    return 0 if (not result["refused"] and not result["errors"]) else 1


if __name__ == "__main__":
    sys.exit(main())

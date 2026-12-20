#!/usr/bin/env -S python3 -I
# Akimbo status line for a profile's Claude Code.
#
# Claude Code pipes session JSON to this script (documented at
# https://code.claude.com/docs/en/statusline.md). For Pro/Max logins it includes
# `rate_limits` after the first response. We print a short usage line and save
# just the rate_limits part to $CLAUDE_CONFIG_DIR/akimbo-usage.json, which the
# Akimbo app shows. Nothing is sent anywhere.

import json, os, sys, time

try:
    data = json.load(sys.stdin)
except Exception:
    data = {}

limits = data.get("rate_limits") or {}
parts = []
for key, label in (("five_hour", "5h"), ("seven_day", "week")):
    pct = (limits.get(key) or {}).get("used_percentage")
    if isinstance(pct, (int, float)):
        parts.append(f"{label} {round(pct)}%")

config_dir = os.environ.get("CLAUDE_CONFIG_DIR")
if limits and config_dir:
    path = os.path.join(config_dir, "akimbo-usage.json")
    tmp = path + ".tmp"
    try:
        with open(tmp, "w") as f:
            json.dump({"saved_at": int(time.time()), "rate_limits": limits}, f)
        os.replace(tmp, path)
    except OSError:
        pass

print(" · ".join(parts) if parts else "")

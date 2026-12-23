#!/usr/bin/env python3
"""Render the reusable server-gateway templates with a project config.

Dry-run by default. Pass --apply to write files. Never reads real secrets from
the host; all values come from the config JSON you supply.
"""
import argparse
import json
import os
import re
import sys

PLACEHOLDER_RE = re.compile(r"<[A-Z][A-Z0-9_]{2,}>")
FORBIDDEN_OUTPUTS = {"/", "C:\\", "D:\\", os.path.expanduser("~")}
SECRET_TOKENS = (
    "<GATEWAY_KEY>",
    "<DB_PASSWORD>",
    "<JWT_SECRET>",
    "<STATS_PASSWORD>",
    "<STATS_USER>",
)
SECRET_FILE_MODE = 0o600


def load_config(path):
    with open(path, "r", encoding="utf-8") as fh:
        cfg = json.load(fh)
    if not isinstance(cfg, dict):
        raise RuntimeError("config must be a JSON object")
    for key, val in cfg.items():
        if not isinstance(key, str) or not isinstance(val, str):
            raise RuntimeError("config keys and values must be strings")
    return cfg


def render_text(text, cfg):
    missing = set()
    for token in PLACEHOLDER_RE.findall(text):
        if token not in cfg:
            missing.add(token)
    if missing:
        raise RuntimeError("unset placeholders: " + ", ".join(sorted(missing)))
    for key, val in cfg.items():
        text = text.replace(key, val)
    return text


def safe_output_dir(path):
    full = os.path.abspath(path)
    if full.rstrip("\\/") in {p.rstrip("\\/") for p in FORBIDDEN_OUTPUTS}:
        raise RuntimeError("refusing to write to a root or home directory: " + full)
    return full


def main():
    ap = argparse.ArgumentParser(description="Render server gateway templates")
    ap.add_argument("--config", required=True, help="JSON file of placeholder -> value")
    ap.add_argument("--templates", default=os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "templates"))
    ap.add_argument("--out", required=True, help="output directory")
    ap.add_argument("--apply", action="store_true", help="actually write files (default: dry-run)")
    args = ap.parse_args()

    cfg = load_config(args.config)
    templates = os.path.abspath(args.templates)
    out = safe_output_dir(args.out)
    if not os.path.isdir(templates):
        raise RuntimeError("templates directory not found: " + templates)

    plan = []
    for root, _dirs, files in os.walk(templates):
        for name in sorted(files):
            src = os.path.join(root, name)
            rel = os.path.relpath(src, templates)
            dst = os.path.join(out, rel)
            with open(src, "r", encoding="utf-8", newline="") as fh:
                body = fh.read()
            rendered = render_text(body, cfg)
            leftover = PLACEHOLDER_RE.findall(rendered)
            if leftover:
                raise RuntimeError("unresolved placeholders after rendering %s: %s" % (rel, leftover))
            has_secret = any(token in body or token in rendered for token in SECRET_TOKENS)
            plan.append((rel, dst, rendered, has_secret))

    for rel, dst, body, _has_secret in plan:
        tag = "WRITE" if args.apply else "DRY"
        print("%s %s -> %s (%d bytes)" % (tag, rel, dst, len(body.encode("utf-8"))))
    if not args.apply:
        print("DRY_RUN files=%d config_keys=%d (pass --apply to write)" % (len(plan), len(cfg)))
        return 0
    secret_count = 0
    for rel, dst, body, has_secret in plan:
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        with open(dst, "w", encoding="utf-8", newline="") as fh:
            fh.write(body)
        if has_secret:
            os.chmod(dst, SECRET_FILE_MODE)
            secret_count += 1
    print("APPLIED files=%d secret_files=%d out=%s" % (len(plan), secret_count, out))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print("RENDER_ERROR: %s" % exc, file=sys.stderr)
        sys.exit(1)

#!/usr/bin/env python3
"""Read-only redaction gate for this reusable server operations kit.

The gate is purely shape- and whitelist-based: it carries no embedded project
vocabulary, so it cannot leak the data it is meant to protect. It scans every
text file in the package, including this verifier itself and every text member
of any zip archive found under the package root.
"""
import ipaddress
import json
import os
import re
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CONFIG_REL = "kit-config.example.json"

TOKEN_RE = re.compile(r"<[A-Z][A-Z0-9_]{2,}>")
HEX_RE = re.compile(r"\b[0-9a-f]{32,}\b")
IPV4_RE = re.compile(r"\b(\d{1,3}(?:\.\d{1,3}){3})\b")
SECRET_LINE_RE = re.compile(
    r"(?i)^\s*(stats auth|jwt-secret|db-uri|cos_secret_id|cos_secret_key|wecom_webhook)\s*[:=]?\s*(.*)$"
)
HW_SPEC_RE = re.compile(r"(?i)\d+\s*(?:v?cpu|gib|gb\s+ram)|\d+\s*\u6838")
VAR_RE = re.compile(r"\$\{[^}]+\}|\$[A-Za-z_][A-Za-z0-9_]*")
WORD_RE = re.compile(r"[A-Za-z0-9_]+")
SAFE_RESIDUAL_WORDS = frozenset({"postgres", "localhost"})


def load_allowed_tokens(root):
    """Return the set of angle-bracket tokens declared by the example config."""
    config_path = os.path.join(root, CONFIG_REL)
    with open(config_path, "r", encoding="utf-8") as fh:
        cfg = json.load(fh)
    if not isinstance(cfg, dict):
        raise ValueError("example config must be a JSON object")
    return {key for key in cfg if isinstance(key, str) and TOKEN_RE.fullmatch(key)}


def is_safe_secret_value(raw_value):
    """Accept only empty values, placeholders, or shell/env variable references.

    A value may combine placeholders and variable references with benign syntax
    such as URL separators and loopback literals. Any remaining plain word
    (for example a hardcoded password or key) makes the line unsafe.
    """
    value = raw_value.strip().strip("\"'")
    if not value:
        return True
    if not (TOKEN_RE.search(value) or VAR_RE.search(value)):
        return False
    residual = TOKEN_RE.sub(" ", VAR_RE.sub(" ", value))
    for word in WORD_RE.findall(residual):
        if word.isdigit() or word.lower() in SAFE_RESIDUAL_WORDS:
            continue
        return False
    return True


def iter_text_sources(root):
    """Yield (label, text) for every readable text file and zip text member."""
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in sorted(filenames):
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            if name.lower().endswith(".zip"):
                try:
                    with zipfile.ZipFile(full) as archive:
                        for member in archive.infolist():
                            if member.is_dir():
                                continue
                            try:
                                data = archive.read(member)
                            except (OSError, zipfile.BadZipFile) as exc:
                                yield rel + "!" + member.filename + " (ERROR)", "read error: %s" % exc
                                continue
                            if b"\x00" in data:
                                continue
                            try:
                                member_text = data.decode("utf-8")
                            except UnicodeDecodeError:
                                continue
                            yield rel + "!" + member.filename, member_text
                except (OSError, zipfile.BadZipFile) as exc:
                    yield rel + "!* (ERROR)", "bad zip: %s" % exc
                continue
            try:
                with open(full, "rb") as fh:
                    raw = fh.read()
            except OSError as exc:
                yield rel + " (ERROR)", "read error: %s" % exc
                continue
            if b"\x00" in raw:
                continue
            try:
                text = raw.decode("utf-8")
            except UnicodeDecodeError:
                continue
            yield rel, text


def scan(root):
    """Scan all text sources and return (line_count, file_count, findings)."""
    allowed = load_allowed_tokens(root)
    findings = []
    line_count = 0
    file_count = 0
    for label, text in iter_text_sources(root):
        file_count += 1
        prose = label.lower().endswith((".md", ".yaml"))
        for lineno, line in enumerate(text.splitlines(), 1):
            line_count += 1
            for token in TOKEN_RE.findall(line):
                if token not in allowed:
                    findings.append((label, lineno, "unlisted placeholder token " + token))
            if HEX_RE.search(line):
                findings.append((label, lineno, "long hex literal"))
            for match in IPV4_RE.finditer(line):
                ip = match.group(1)
                try:
                    public = ipaddress.IPv4Address(ip).is_global
                except ValueError:
                    public = True
                if public:
                    findings.append((label, lineno, "public ipv4 literal " + ip))
            secret = SECRET_LINE_RE.search(line)
            if secret and not is_safe_secret_value(secret.group(2)):
                findings.append((label, lineno, "unredacted secret assignment"))
            if prose and HW_SPEC_RE.search(line):
                findings.append((label, lineno, "concrete host sizing in prose"))
    return line_count, file_count, findings


def main():
    try:
        lines, files, findings = scan(ROOT)
    except (OSError, ValueError) as exc:
        print("REDACTION ERROR: %s" % exc, file=sys.stderr)
        return 2
    for label, lineno, reason in findings:
        print("[FAIL] %s:%d %s" % (label, lineno, reason))
    if findings:
        print("REDACTION FAIL lines=%d findings=%d files=%d" % (lines, len(findings), files))
        return 1
    print("REDACTION OK lines=%d findings=0 files=%d" % (lines, files))
    return 0


if __name__ == "__main__":
    sys.exit(main())

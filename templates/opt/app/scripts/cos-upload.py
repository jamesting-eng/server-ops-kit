#!/usr/bin/env python3
"""Minimal Tencent COS V5 XML API client using only Python stdlib.

Environment variables: COS_SECRET_ID, COS_SECRET_KEY, COS_HOST (or COS_BUCKET/COS_REGION).
Operations: put, get, head, record, prune.
Verification uses HeadObject; if the scoped CAM policy omits name/cos:HeadObject (HTTP 403),
it falls back to GetObject with Range bytes=0-0 to verify object existence, total size and ETag.
The local index records keys uploaded by put+record; prune deletes ONLY index entries under
postgres/<APP>-timestamp.dump.gz(.sha256) older than the requested age, so no
bucket-listing (GetBucket) permission is required. Never prints credentials.
"""
import argparse
import hashlib
import hmac
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Dict, Optional, Tuple


PRUNE_KEY_RE = re.compile(r"^postgres/<APP>-[0-9]{8}-[0-9]{6}\.dump\.gz(\.sha256)?$")
PRUNE_PREFIX = "postgres/"
DEFAULT_INDEX = "/var/log/<APP>/cos-backup-index.tsv"


def hmac_sha1_hex(key: bytes, message: str) -> str:
    """Return hex HMAC-SHA1 of message with key."""
    return hmac.new(key, message.encode("utf-8"), hashlib.sha1).hexdigest()


def url_encode(value: str, safe: str = "") -> str:
    """Percent-encode a string for COS V5 canonical requests."""
    return urllib.parse.quote(value, safe=safe)


def resolve_host() -> str:
    """Resolve the COS endpoint host from environment."""
    host = os.environ.get("COS_HOST", "").strip()
    if host:
        return host
    bucket = os.environ.get("COS_BUCKET", "").strip()
    region = os.environ.get("COS_REGION", "").strip()
    if bucket and region:
        return "%s.cos.%s.myqcloud.com" % (bucket, region)
    raise RuntimeError("COS_HOST or COS_BUCKET+COS_REGION must be set")


def build_authorization(method: str, path: str, host: str, expires: int = 600) -> str:
    """Build COS V5 Authorization header signing the host header."""
    secret_id = os.environ.get("COS_SECRET_ID", "").strip()
    secret_key = os.environ.get("COS_SECRET_KEY", "").strip()
    if not secret_id or not secret_key:
        raise RuntimeError("COS_SECRET_ID and COS_SECRET_KEY must be set")
    now = int(time.time())
    key_time = "%d;%d" % (now - 60, now + expires)
    sign_key = hmac_sha1_hex(secret_key.encode("utf-8"), key_time)
    headers: Dict[str, str] = {"host": host}
    header_keys = sorted(headers.keys())
    http_headers = "&".join("%s=%s" % (k, url_encode(headers[k])) for k in header_keys)
    http_string = "\n".join([method.lower(), path, "", http_headers, ""])
    http_sha1 = hashlib.sha1(http_string.encode("utf-8")).hexdigest()
    string_to_sign = "sha1\n%s\n%s\n" % (key_time, http_sha1)
    signature = hmac_sha1_hex(sign_key.encode("utf-8"), string_to_sign)
    header_list = ";".join(header_keys)
    return (
        "q-sign-algorithm=sha1&q-ak=%s&q-sign-time=%s&q-key-time=%s"
        "&q-header-list=%s&q-url-param-list=&q-signature=%s"
    ) % (secret_id, key_time, key_time, header_list, signature)


def cos_request(method: str, object_key: str, body=None, content_length: Optional[int] = None,
                extra_headers: Optional[Dict[str, str]] = None, timeout: int = 600):
    """Execute a signed COS request and return the HTTPResponse."""
    host = resolve_host()
    path = "/" + object_key.lstrip("/")
    url = "https://%s%s" % (host, url_encode(path, safe="/"))
    request = urllib.request.Request(url, data=body, method=method)
    request.add_header("Host", host)
    request.add_header("Authorization", build_authorization(method, path, host))
    if content_length is not None:
        request.add_header("Content-Length", str(content_length))
    if body is not None and content_length is None:
        request.add_header("Content-Type", "application/octet-stream")
    if extra_headers:
        for key, value in extra_headers.items():
            request.add_header(key, value)
    try:
        return urllib.request.urlopen(request, timeout=timeout)
    except urllib.error.HTTPError as err:
        detail = err.read(1024).decode("utf-8", "replace").strip()
        raise CosHttpError(err.code, detail) from err
    except urllib.error.URLError as err:
        raise RuntimeError("COS %s network error: %s" % (method, err.reason)) from err


class CosHttpError(RuntimeError):
    """HTTP error from COS carrying status code and response body."""

    def __init__(self, code: int, detail: str = ""):
        super().__init__("COS HTTP %s %s" % (code, detail))
        self.code = code
        self.detail = detail


def md5_of_file(path: str) -> str:
    """Return lowercase hex MD5 of a local file."""
    digest = hashlib.md5()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def verify_remote(object_key: str, expected_size: int, expected_md5: str = "") -> Tuple[str, int, str]:
    """Verify remote object via HeadObject, or Range GET fallback on 403."""
    try:
        with cos_request("HEAD", object_key) as response:
            if response.status != 200:
                raise RuntimeError("HeadObject returned HTTP %s" % response.status)
            remote_size = int(response.headers.get("Content-Length", "-1"))
            etag = response.headers.get("ETag", "").strip('"')
        method_used = "HeadObject"
    except CosHttpError as err:
        if err.code != 403:
            raise
        with cos_request("GET", object_key, extra_headers={"Range": "bytes=0-0"}) as response:
            if response.status != 206:
                raise RuntimeError("Range GetObject returned HTTP %s" % response.status)
            content_range = response.headers.get("Content-Range", "")
            match = re.search(r"/(\d+)$", content_range)
            if not match:
                raise RuntimeError("Range GetObject missing total size: %s" % content_range)
            remote_size = int(match.group(1))
            etag = response.headers.get("ETag", "").strip('"')
            response.read(8192)
        method_used = "RangeGetObject(HeadObject-403)"
    if remote_size != expected_size:
        raise RuntimeError("Remote size mismatch: remote=%d expected=%d" % (remote_size, expected_size))
    if expected_md5 and etag and "-" not in etag and etag.lower() != expected_md5.lower():
        raise RuntimeError("Remote ETag mismatch: remote=%s local=%s" % (etag, expected_md5))
    return method_used, remote_size, etag


def verify_remote_any(object_key: str) -> Tuple[str, int, str]:
    """Verify remote existence without a known expected size."""
    try:
        with cos_request("HEAD", object_key) as response:
            return "HeadObject", int(response.headers.get("Content-Length", "-1")), response.headers.get("ETag", "").strip('"')
    except CosHttpError as err:
        if err.code != 403:
            raise
        with cos_request("GET", object_key, extra_headers={"Range": "bytes=0-0"}) as response:
            match = re.search(r"/(\d+)$", response.headers.get("Content-Range", ""))
            if not match:
                raise RuntimeError("Range GetObject missing total size")
            response.read(8192)
            return "RangeGetObject(HeadObject-403)", int(match.group(1)), response.headers.get("ETag", "").strip('"')


def cmd_put(args: argparse.Namespace) -> int:
    """Upload a local file with PutObject and verify remote existence and size."""
    size = os.path.getsize(args.local_file)
    expected = int(args.expected_size) if args.expected_size else size
    with open(args.local_file, "rb") as handle:
        with cos_request("PUT", args.object_key, body=handle, content_length=size) as response:
            if response.status != 200:
                raise RuntimeError("PutObject returned HTTP %s" % response.status)
    method_used, remote_size, etag = verify_remote(args.object_key, expected, md5_of_file(args.local_file))
    print("PUT_OK object=%s size=%d etag=%s verify=%s host=%s" % (
        args.object_key, remote_size, etag, method_used, resolve_host()))
    return 0


def cmd_get(args: argparse.Namespace) -> int:
    """Download an object with GetObject and verify Content-Length."""
    with cos_request("GET", args.object_key) as response:
        expected = int(response.headers.get("Content-Length", "-1"))
        written = 0
        with open(args.local_file, "wb") as handle:
            for chunk in iter(lambda: response.read(1024 * 1024), b""):
                handle.write(chunk)
                written += len(chunk)
    if expected >= 0 and written != expected:
        raise RuntimeError("GetObject size mismatch: written=%d expected=%d" % (written, expected))
    print("GET_OK object=%s size=%d" % (args.object_key, written))
    return 0


def cmd_head(args: argparse.Namespace) -> int:
    """Check object existence, size and ETag with HeadObject or Range GET fallback."""
    expected = int(args.expected_size) if args.expected_size else -1
    method_used, remote_size, etag = verify_remote(args.object_key, expected) if expected >= 0 else verify_remote_any(args.object_key)
    print("HEAD_OK object=%s size=%d etag=%s verify=%s host=%s" % (
        args.object_key, remote_size, etag, method_used, resolve_host()))
    return 0


def read_index(path: str) -> list:
    """Read the local upload index as (epoch, key, bytes) tuples."""
    if not os.path.exists(path):
        return []
    records = []
    with open(path, "r", encoding="ascii") as handle:
        for line in handle:
            parts = line.strip().split("\t")
            if len(parts) != 3:
                raise RuntimeError("malformed index line: %r" % line[:120])
            records.append((int(parts[0]), parts[1], int(parts[2])))
    return records


def write_index(path: str, records: list) -> None:
    """Atomically rewrite the local upload index."""
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="ascii") as handle:
        for ts, key, size in records:
            handle.write("%d\t%s\t%d\n" % (ts, key, size))
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(tmp, path)


def cmd_record(args: argparse.Namespace) -> int:
    """Append one uploaded object to the local index (idempotent by key)."""
    key = args.key
    if not PRUNE_KEY_RE.match(key):
        raise RuntimeError("refusing to index non-backup key: %s" % key)
    size = int(args.bytes)
    ts = int(args.ts) if args.ts else int(time.time())
    records = read_index(args.index)
    if any(r[1] == key for r in records):
        print("RECORD_EXISTS key=%s" % key)
        return 0
    records.append((ts, key, size))
    write_index(args.index, records)
    print("RECORD_OK key=%s bytes=%d ts=%d" % (key, size, ts))
    return 0


def prune_candidate(ts: int, key: str, days: int, now_ts: float) -> Tuple[bool, str, float]:
    """Decide whether one indexed object may be deleted; return (eligible, reason, age_days)."""
    if not key.startswith(PRUNE_PREFIX):
        return False, "outside-prefix", -1.0
    if not PRUNE_KEY_RE.match(key):
        return False, "not-timestamped-backup", -1.0
    if ts <= 0 or ts > now_ts + 3600:
        return False, "bad-timestamp", -1.0
    age_days = (now_ts - ts) / 86400.0
    if age_days <= days:
        return False, "within-retention", round(age_days, 2)
    return True, "expired", round(age_days, 2)


def cmd_prune(args: argparse.Namespace) -> int:
    """Delete only expired timestamped backup keys present in the local index."""
    if args.days < 1:
        raise RuntimeError("retention days must be >= 1")
    now_ts = int(args.now) if args.now else int(time.time())
    records = read_index(args.index)
    candidates = []
    keep = []
    for ts, key, size in records:
        eligible, reason, age = prune_candidate(ts, key, args.days, now_ts)
        if eligible:
            candidates.append((ts, key, size))
            print("PRUNE_CANDIDATE key=%s bytes=%d age_days=%.2f" % (key, size, age))
        else:
            keep.append((ts, key, size))
            if args.verbose:
                print("PRUNE_SKIP key=%s reason=%s age_days=%.2f" % (key, reason, age))
    if args.dry_run:
        print("PRUNE_DRY_RUN candidates=%d scanned=%d days=%d" % (len(candidates), len(records), args.days))
        return 0
    deleted_keys = []
    for ts, key, size in candidates:
        if not PRUNE_KEY_RE.match(key):
            raise RuntimeError("refusing to delete non-backup key: %s" % key)
        with cos_request("DELETE", key) as response:
            if response.status != 204:
                raise RuntimeError("DeleteObject returned HTTP %s for %s" % (response.status, key))
        deleted_keys.append(key)
        print("PRUNE_DELETED key=%s bytes=%d" % (key, size))
    if deleted_keys:
        removed = set(deleted_keys)
        write_index(args.index, [r for r in records if r[1] not in removed])
    print("PRUNE_DONE deleted=%d scanned=%d days=%d" % (len(deleted_keys), len(records), args.days))
    return 0


def main() -> int:
    """Parse arguments and dispatch a COS operation."""
    parser = argparse.ArgumentParser(description="Minimal stdlib COS V5 client")
    sub = parser.add_subparsers(dest="action", required=True)
    p_put = sub.add_parser("put", help="PutObject + HeadObject/Range verify")
    p_put.add_argument("local_file")
    p_put.add_argument("object_key")
    p_put.add_argument("expected_size", nargs="?", default=None)
    p_put.set_defaults(func=cmd_put)
    p_get = sub.add_parser("get", help="GetObject")
    p_get.add_argument("object_key")
    p_get.add_argument("local_file")
    p_get.set_defaults(func=cmd_get)
    p_head = sub.add_parser("head", help="HeadObject/Range verify")
    p_head.add_argument("object_key")
    p_head.add_argument("expected_size", nargs="?", default=None)
    p_head.set_defaults(func=cmd_head)
    p_record = sub.add_parser("record", help="Append an uploaded key to the local index")
    p_record.add_argument("--key", required=True)
    p_record.add_argument("--bytes", required=True)
    p_record.add_argument("--ts", default=None)
    p_record.add_argument("--index", default=DEFAULT_INDEX)
    p_record.set_defaults(func=cmd_record)
    p_prune = sub.add_parser("prune", help="Delete expired indexed backups only")
    p_prune.add_argument("--days", type=int, default=30)
    p_prune.add_argument("--dry-run", action="store_true")
    p_prune.add_argument("--verbose", action="store_true")
    p_prune.add_argument("--now", type=int, default=None)
    p_prune.add_argument("--index", default=DEFAULT_INDEX)
    p_prune.set_defaults(func=cmd_prune)
    args = parser.parse_args()
    try:
        return args.func(args)
    except Exception as exc:
        print("COS_ERROR: %s" % exc, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())

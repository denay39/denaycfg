import argparse
import asyncio
import ctypes
import ctypes.util
import errno
import gzip
import hashlib
import hmac
import io
import json
import os
import secrets
import signal
import sqlite3
import stat
import struct
import sys
import time
import unicodedata
import zipfile
from pathlib import Path

from aiohttp import WSMsgType, web

DEFAULT_STATE_DIR = "/var/lib/vault-sync"
DEFAULT_PORT = 8484
DEFAULT_MAX_FILE_MB = 250
DEFAULT_HISTORY_KEEP = 10
DEFAULT_SWEEP_SECONDS = 60
CHUNK_SIZE = 65536
ECHO_TTL_SECONDS = 5.0
AUTH_TIMEOUT_SECONDS = 5.0
LAST_SEEN_THROTTLE_MS = 60_000

ALLOWED_CORS_ORIGINS = frozenset({
    "app://obsidian.md",
    "capacitor://localhost",
    "http://localhost",
    "https://localhost",
})
CORS_ALLOW_METHODS = "GET, PUT, POST, DELETE, OPTIONS"
CORS_ALLOW_HEADERS = (
    "Authorization, Content-Type, If-Match, X-Client-Id, X-Mtime-Ms"
)
CORS_EXPOSE_HEADERS = "ETag, X-Rev, X-Sha256, X-Mtime-Ms, X-Size, X-Ts-Ms"

IGNORED_SEGMENTS = frozenset({
    ".git",
    ".trash",
    ".DS_Store",
    "Thumbs.db",
    "desktop.ini",
})
IGNORED_EXACT = frozenset({
    ".obsidian/workspace.json",
    ".obsidian/workspace-mobile.json",
    ".obsidian/sync.json",
    ".obsidian/plugins/vault-sync",
    ".obsidian/cache",
    ".obsidian/indexeddb",
})
IGNORED_PREFIXES = (
    ".obsidian/plugins/vault-sync/",
    ".obsidian/cache/",
    ".obsidian/indexeddb/",
)
PLUGIN_FILES = {
    "manifest.json": "application/json; charset=utf-8",
    "main.js": "application/javascript; charset=utf-8",
    "styles.css": "text/css; charset=utf-8",
}

IN_NONBLOCK = 0o0004000
IN_CLOEXEC = 0o2000000
IN_CLOSE_WRITE = 0x00000008
IN_MOVED_FROM = 0x00000040
IN_MOVED_TO = 0x00000080
IN_CREATE = 0x00000100
IN_DELETE = 0x00000200
IN_DELETE_SELF = 0x00000400
IN_MOVE_SELF = 0x00000800
IN_Q_OVERFLOW = 0x00004000
IN_IGNORED = 0x00008000
IN_ISDIR = 0x40000000
WATCH_MASK = (
    IN_CLOSE_WRITE
    | IN_MOVED_FROM
    | IN_MOVED_TO
    | IN_CREATE
    | IN_DELETE
    | IN_DELETE_SELF
    | IN_MOVE_SELF
)
INOTIFY_HEADER = struct.Struct("iIII")


def now_ms():
    return int(time.time() * 1000)


def normalize_rel_path(raw):
    if not isinstance(raw, str) or not raw:
        raise ValueError("empty path")
    if "\x00" in raw or "\\" in raw:
        raise ValueError("invalid characters in path")
    if raw.startswith("/") or raw.endswith("/"):
        raise ValueError("path must be relative")
    normalized = unicodedata.normalize("NFC", raw)
    parts = normalized.split("/")
    for part in parts:
        if part in ("", ".", ".."):
            raise ValueError("invalid path segment")
        if any(ord(ch) < 32 or ord(ch) == 127 for ch in part):
            raise ValueError("control character in path")
    return "/".join(parts)


def is_ignored_path(rel_path):
    if rel_path in IGNORED_EXACT:
        return True
    for prefix in IGNORED_PREFIXES:
        if rel_path.startswith(prefix):
            return True
    for part in rel_path.split("/"):
        if part in IGNORED_SEGMENTS or part.startswith(".vault-sync-tmp-"):
            return True
    return False


def safe_disk_path(vault_root, rel_path):
    clean = normalize_rel_path(rel_path)
    cur = vault_root
    for part in clean.split("/"):
        cur = cur / part
        if cur.is_symlink():
            raise ValueError("symlink not permitted")
    return cur


def hash_file(path):
    hasher = hashlib.sha256()
    size = 0
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(path, flags)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise ValueError("not a regular file")
        while True:
            chunk = os.read(fd, CHUNK_SIZE)
            if not chunk:
                break
            hasher.update(chunk)
            size += len(chunk)
        return hasher.hexdigest(), size, st.st_mtime_ns
    finally:
        os.close(fd)


@web.middleware
async def cors_middleware(request, handler):
    origin = request.headers.get("Origin", "")
    allowed = origin in ALLOWED_CORS_ORIGINS
    if request.method == "OPTIONS" and allowed:
        return web.Response(
            status=204,
            headers={
                "Access-Control-Allow-Origin": origin,
                "Access-Control-Allow-Methods": CORS_ALLOW_METHODS,
                "Access-Control-Allow-Headers": CORS_ALLOW_HEADERS,
                "Access-Control-Expose-Headers": CORS_EXPOSE_HEADERS,
                "Access-Control-Max-Age": "86400",
                "Vary": "Origin",
            },
        )
    try:
        response = await handler(request)
    except web.HTTPException as exc:
        if allowed:
            exc.headers["Access-Control-Allow-Origin"] = origin
            exc.headers["Access-Control-Expose-Headers"] = (
                CORS_EXPOSE_HEADERS
            )
            exc.headers["Vary"] = "Origin"
        raise
    if allowed:
        response.headers["Access-Control-Allow-Origin"] = origin
        response.headers["Access-Control-Expose-Headers"] = (
            CORS_EXPOSE_HEADERS
        )
        response.headers["Vary"] = "Origin"
    return response


def prune_empty_parents(vault_root, start_dir):
    cur = start_dir
    while cur != vault_root and vault_root in cur.parents:
        if cur.name == ".obsidian":
            break
        try:
            cur.rmdir()
        except OSError:
            break
        cur = cur.parent


class StateDB:
    def __init__(self, state_dir, history_keep=DEFAULT_HISTORY_KEEP):
        self.state_dir = Path(state_dir)
        self.history_dir = self.state_dir / "history"
        self.history_keep = max(0, int(history_keep))
        self.state_dir.mkdir(parents=True, exist_ok=True)
        os.chmod(self.state_dir, 0o700)
        self.history_dir.mkdir(parents=True, exist_ok=True)
        os.chmod(self.history_dir, 0o700)
        db_path = self.state_dir / "state.db"
        self.conn = sqlite3.connect(
            str(db_path),
            timeout=30.0,
            isolation_level=None,
        )
        self.conn.row_factory = sqlite3.Row
        self.conn.execute("PRAGMA journal_mode=WAL")
        self.conn.execute("PRAGMA synchronous=FULL")
        self.conn.execute("PRAGMA foreign_keys=ON")
        self._init_schema()
        self._last_seen_cache = {}

    def _init_schema(self):
        self.conn.executescript("""
            CREATE TABLE IF NOT EXISTS files (
                path TEXT PRIMARY KEY,
                rev INTEGER NOT NULL,
                sha256 TEXT NOT NULL,
                size INTEGER NOT NULL,
                mtime_ms INTEGER NOT NULL,
                mtime_ns INTEGER NOT NULL,
                deleted INTEGER NOT NULL DEFAULT 0,
                updated_ms INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS changelog (
                seq INTEGER PRIMARY KEY AUTOINCREMENT,
                path TEXT NOT NULL,
                rev INTEGER NOT NULL,
                sha256 TEXT NOT NULL,
                size INTEGER NOT NULL,
                mtime_ms INTEGER NOT NULL,
                deleted INTEGER NOT NULL,
                device TEXT NOT NULL,
                ts_ms INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_changelog_path
                ON changelog(path);
            CREATE TABLE IF NOT EXISTS history (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                path TEXT NOT NULL,
                rev INTEGER NOT NULL,
                sha256 TEXT NOT NULL,
                size INTEGER NOT NULL,
                blob_name TEXT NOT NULL,
                device TEXT NOT NULL,
                ts_ms INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_history_path
                ON history(path, id);
            CREATE TABLE IF NOT EXISTS tokens (
                name TEXT PRIMARY KEY,
                token_hash TEXT NOT NULL UNIQUE,
                created_ms INTEGER NOT NULL,
                last_seen_ms INTEGER,
                revoked INTEGER NOT NULL DEFAULT 0
            );
        """)

    def close(self):
        self.conn.close()

    def head_seq(self):
        row = self.conn.execute(
            "SELECT COALESCE(MAX(seq), 0) AS seq FROM changelog"
        ).fetchone()
        return int(row["seq"])

    def live_count(self):
        row = self.conn.execute(
            "SELECT COUNT(*) AS cnt FROM files WHERE deleted = 0"
        ).fetchone()
        return int(row["cnt"])

    def live_bytes(self):
        row = self.conn.execute(
            "SELECT COALESCE(SUM(size), 0) AS total "
            "FROM files WHERE deleted = 0"
        ).fetchone()
        return int(row["total"])

    def history_bytes(self):
        total = 0
        try:
            with os.scandir(self.history_dir) as entries:
                for entry in entries:
                    if entry.is_file(follow_symlinks=False):
                        total += entry.stat(follow_symlinks=False).st_size
        except OSError:
            pass
        return total

    def list_deleted(self, limit=500):
        rows = self.conn.execute(
            "SELECT f.path, f.rev, f.updated_ms, "
            "(SELECT h.id FROM history h WHERE h.path = f.path "
            "ORDER BY h.id DESC LIMIT 1) AS history_id, "
            "(SELECT h.size FROM history h WHERE h.path = f.path "
            "ORDER BY h.id DESC LIMIT 1) AS size, "
            "(SELECT h.device FROM history h WHERE h.path = f.path "
            "ORDER BY h.id DESC LIMIT 1) AS device "
            "FROM files f WHERE f.deleted = 1 "
            "ORDER BY f.updated_ms DESC LIMIT ?",
            (int(limit),),
        ).fetchall()
        return [
            {
                "path": row["path"],
                "rev": int(row["rev"]),
                "deleted_ms": int(row["updated_ms"]),
                "history_id": (
                    int(row["history_id"])
                    if row["history_id"] is not None
                    else None
                ),
                "size": int(row["size"]) if row["size"] is not None else 0,
                "device": row["device"] or "",
            }
            for row in rows
        ]

    def list_history_prefix(self, prefix, limit=200):
        rows = self.conn.execute(
            "SELECT id, path, rev, sha256, size, blob_name, device, ts_ms "
            "FROM history WHERE path LIKE ? ESCAPE '\\' "
            "ORDER BY id DESC LIMIT ?",
            (
                prefix.replace("\\", "\\\\")
                .replace("%", "\\%")
                .replace("_", "\\_")
                + "%",
                int(limit),
            ),
        ).fetchall()
        return [dict(row) for row in rows]

    def get_latest_history_entry(self, rel_path):
        row = self.conn.execute(
            "SELECT * FROM history WHERE path = ? ORDER BY id DESC LIMIT 1",
            (rel_path,),
        ).fetchone()
        return dict(row) if row else None

    def get_file(self, rel_path):
        row = self.conn.execute(
            "SELECT * FROM files WHERE path = ?",
            (rel_path,),
        ).fetchone()
        return dict(row) if row else None

    def all_files(self):
        rows = self.conn.execute("SELECT * FROM files").fetchall()
        return {row["path"]: dict(row) for row in rows}

    def get_changes_since(self, since_seq):
        head = self.head_seq()
        if since_seq <= 0 or since_seq > head:
            rows = self.conn.execute(
                "SELECT path, rev, sha256, size, mtime_ms, deleted "
                "FROM files WHERE deleted = 0 ORDER BY path ASC"
            ).fetchall()
            changes = [
                {
                    "seq": head,
                    "path": row["path"],
                    "rev": int(row["rev"]),
                    "sha256": row["sha256"],
                    "size": int(row["size"]),
                    "mtime_ms": int(row["mtime_ms"]),
                    "deleted": False,
                }
                for row in rows
            ]
            return head, True, changes

        rows = self.conn.execute(
            "SELECT c.seq, c.path, c.rev, c.sha256, c.size, "
            "c.mtime_ms, c.deleted "
            "FROM changelog c "
            "INNER JOIN ("
            "  SELECT path, MAX(seq) AS max_seq "
            "  FROM changelog WHERE seq > ? GROUP BY path"
            ") latest ON c.path = latest.path AND c.seq = latest.max_seq "
            "ORDER BY c.seq ASC",
            (since_seq,),
        ).fetchall()
        changes = [
            {
                "seq": int(row["seq"]),
                "path": row["path"],
                "rev": int(row["rev"]),
                "sha256": row["sha256"],
                "size": int(row["size"]),
                "mtime_ms": int(row["mtime_ms"]),
                "deleted": bool(row["deleted"]),
            }
            for row in rows
        ]
        return head, False, changes

    def snapshot_file(self, rel_path, rev, sha256, size, disk_path, device):
        if self.history_keep <= 0 or not disk_path.is_file():
            return
        blob_name = f"{sha256}.gz"
        blob_path = self.history_dir / blob_name
        if not blob_path.exists():
            suffix = secrets.token_hex(6)
            tmp = self.history_dir / f".{blob_name}.{suffix}.tmp"
            flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
            try:
                fd = os.open(disk_path, flags)
                try:
                    with os.fdopen(fd, "rb") as src:
                        with gzip.open(tmp, "wb", compresslevel=6) as dst:
                            while True:
                                chunk = src.read(CHUNK_SIZE)
                                if not chunk:
                                    break
                                dst.write(chunk)
                except Exception:
                    if tmp.exists():
                        tmp.unlink(missing_ok=True)
                    raise
                os.chmod(tmp, 0o600)
                os.replace(tmp, blob_path)
            except OSError:
                if tmp.exists():
                    tmp.unlink(missing_ok=True)
                return

        ts = now_ms()
        self.conn.execute("BEGIN IMMEDIATE")
        try:
            self.conn.execute(
                "INSERT INTO history "
                "(path, rev, sha256, size, blob_name, device, ts_ms) "
                "VALUES (?, ?, ?, ?, ?, ?, ?)",
                (rel_path, rev, sha256, size, blob_name, device, ts),
            )
            old_rows = self.conn.execute(
                "SELECT id, blob_name FROM history "
                "WHERE path = ? ORDER BY id DESC LIMIT -1 OFFSET ?",
                (rel_path, self.history_keep),
            ).fetchall()
            orphan_candidates = []
            for row in old_rows:
                self.conn.execute(
                    "DELETE FROM history WHERE id = ?",
                    (row["id"],),
                )
                orphan_candidates.append(row["blob_name"])
            self.conn.execute("COMMIT")
        except Exception:
            self.conn.execute("ROLLBACK")
            raise

        for candidate in set(orphan_candidates):
            ref = self.conn.execute(
                "SELECT 1 FROM history WHERE blob_name = ? LIMIT 1",
                (candidate,),
            ).fetchone()
            if ref is None:
                (self.history_dir / candidate).unlink(missing_ok=True)

    def record_upsert(self, rel_path, sha256, size, mtime_ns, device):
        mtime_ms = mtime_ns // 1_000_000
        ts = now_ms()
        self.conn.execute("BEGIN IMMEDIATE")
        try:
            cur = self.conn.execute(
                "SELECT rev FROM files WHERE path = ?",
                (rel_path,),
            ).fetchone()
            new_rev = (int(cur["rev"]) + 1) if cur else 1
            self.conn.execute(
                "INSERT INTO files "
                "(path, rev, sha256, size, mtime_ms, mtime_ns, deleted, "
                "updated_ms) VALUES (?, ?, ?, ?, ?, ?, 0, ?) "
                "ON CONFLICT(path) DO UPDATE SET "
                "rev = excluded.rev, sha256 = excluded.sha256, "
                "size = excluded.size, mtime_ms = excluded.mtime_ms, "
                "mtime_ns = excluded.mtime_ns, deleted = 0, "
                "updated_ms = excluded.updated_ms",
                (rel_path, new_rev, sha256, size, mtime_ms, mtime_ns, ts),
            )
            cursor = self.conn.execute(
                "INSERT INTO changelog "
                "(path, rev, sha256, size, mtime_ms, deleted, device, ts_ms) "
                "VALUES (?, ?, ?, ?, ?, 0, ?, ?)",
                (rel_path, new_rev, sha256, size, mtime_ms, device, ts),
            )
            seq = int(cursor.lastrowid)
            self.conn.execute("COMMIT")
        except Exception:
            self.conn.execute("ROLLBACK")
            raise
        return {
            "seq": seq,
            "path": rel_path,
            "rev": new_rev,
            "sha256": sha256,
            "size": size,
            "mtime_ms": mtime_ms,
            "deleted": False,
        }

    def update_mtime_only(self, rel_path, mtime_ns):
        mtime_ms = mtime_ns // 1_000_000
        self.conn.execute("BEGIN IMMEDIATE")
        try:
            self.conn.execute(
                "UPDATE files SET mtime_ns = ?, mtime_ms = ? WHERE path = ?",
                (mtime_ns, mtime_ms, rel_path),
            )
            self.conn.execute("COMMIT")
        except Exception:
            self.conn.execute("ROLLBACK")
            raise

    def record_delete(self, rel_path, device):
        ts = now_ms()
        self.conn.execute("BEGIN IMMEDIATE")
        try:
            cur = self.conn.execute(
                "SELECT rev, deleted FROM files WHERE path = ?",
                (rel_path,),
            ).fetchone()
            if cur is None or int(cur["deleted"]) == 1:
                self.conn.execute("COMMIT")
                return None
            new_rev = int(cur["rev"]) + 1
            self.conn.execute(
                "UPDATE files SET rev = ?, sha256 = '', size = 0, "
                "mtime_ms = ?, mtime_ns = ?, deleted = 1, updated_ms = ? "
                "WHERE path = ?",
                (new_rev, ts, ts * 1_000_000, ts, rel_path),
            )
            cursor = self.conn.execute(
                "INSERT INTO changelog "
                "(path, rev, sha256, size, mtime_ms, deleted, device, ts_ms) "
                "VALUES (?, ?, '', 0, ?, 1, ?, ?)",
                (rel_path, new_rev, ts, device, ts),
            )
            seq = int(cursor.lastrowid)
            self.conn.execute("COMMIT")
        except Exception:
            self.conn.execute("ROLLBACK")
            raise
        return {
            "seq": seq,
            "path": rel_path,
            "rev": new_rev,
            "sha256": "",
            "size": 0,
            "mtime_ms": ts,
            "deleted": True,
        }

    def list_history(self, rel_path):
        rows = self.conn.execute(
            "SELECT id, path, rev, sha256, size, blob_name, device, ts_ms "
            "FROM history WHERE path = ? ORDER BY id DESC",
            (rel_path,),
        ).fetchall()
        return [dict(row) for row in rows]

    def get_history_entry(self, rel_path, history_id):
        row = self.conn.execute(
            "SELECT * FROM history WHERE path = ? AND id = ?",
            (rel_path, history_id),
        ).fetchone()
        return dict(row) if row else None

    def create_token(self, name, replace=False):
        clean = name.strip()
        if not clean or len(clean) > 64:
            raise ValueError("device name must be 1-64 characters")
        token = f"vs_{secrets.token_urlsafe(32)}"
        digest = hashlib.sha256(token.encode("utf-8")).hexdigest()
        ts = now_ms()
        self.conn.execute("BEGIN IMMEDIATE")
        try:
            existing = self.conn.execute(
                "SELECT revoked FROM tokens WHERE name = ?",
                (clean,),
            ).fetchone()
            if (
                existing is not None
                and not existing["revoked"]
                and not replace
            ):
                raise ValueError(
                    f"active token already exists for '{clean}' "
                    "(pass --replace to rotate)"
                )
            self.conn.execute(
                "INSERT INTO tokens (name, token_hash, created_ms, "
                "last_seen_ms, revoked) VALUES (?, ?, ?, NULL, 0) "
                "ON CONFLICT(name) DO UPDATE SET "
                "token_hash = excluded.token_hash, "
                "created_ms = excluded.created_ms, "
                "last_seen_ms = NULL, revoked = 0",
                (clean, digest, ts),
            )
            self.conn.execute("COMMIT")
        except Exception:
            self.conn.execute("ROLLBACK")
            raise
        return token

    def list_tokens(self):
        rows = self.conn.execute(
            "SELECT name, created_ms, last_seen_ms, revoked "
            "FROM tokens ORDER BY name ASC"
        ).fetchall()
        return [dict(row) for row in rows]

    def revoke_token(self, name):
        self.conn.execute("BEGIN IMMEDIATE")
        try:
            cursor = self.conn.execute(
                "UPDATE tokens SET revoked = 1 WHERE name = ? AND revoked = 0",
                (name,),
            )
            changed = cursor.rowcount
            self.conn.execute("COMMIT")
        except Exception:
            self.conn.execute("ROLLBACK")
            raise
        return changed > 0

    def is_device_active(self, name):
        row = self.conn.execute(
            "SELECT revoked FROM tokens WHERE name = ?",
            (name,),
        ).fetchone()
        return row is not None and not row["revoked"]

    def verify_token(self, raw_token):
        if not raw_token or len(raw_token) > 256:
            return None
        digest = hashlib.sha256(raw_token.encode("utf-8")).hexdigest()
        row = self.conn.execute(
            "SELECT name, token_hash FROM tokens "
            "WHERE token_hash = ? AND revoked = 0",
            (digest,),
        ).fetchone()
        if row is None:
            return None
        if not hmac.compare_digest(row["token_hash"], digest):
            return None
        name = row["name"]
        ts = now_ms()
        prev = self._last_seen_cache.get(name, 0)
        if ts - prev >= LAST_SEEN_THROTTLE_MS:
            self._last_seen_cache[name] = ts
            self.conn.execute(
                "UPDATE tokens SET last_seen_ms = ? WHERE name = ?",
                (ts, name),
            )
        return name


class InotifyWatcher:
    def __init__(self, vault_root, on_paths, on_rescan):
        self.vault_root = vault_root
        self.on_paths = on_paths
        self.on_rescan = on_rescan
        self.fd = -1
        self.libc = None
        self.wd_to_dir = {}
        self.dir_to_wd = {}

    def start(self, loop):
        libc_name = ctypes.util.find_library("c") or "libc.so.6"
        try:
            self.libc = ctypes.CDLL(libc_name, use_errno=True)
            self.libc.inotify_init1.argtypes = [ctypes.c_int]
            self.libc.inotify_init1.restype = ctypes.c_int
            self.libc.inotify_add_watch.argtypes = [
                ctypes.c_int,
                ctypes.c_char_p,
                ctypes.c_uint32,
            ]
            self.libc.inotify_add_watch.restype = ctypes.c_int
            self.libc.inotify_rm_watch.argtypes = [ctypes.c_int, ctypes.c_int]
            self.libc.inotify_rm_watch.restype = ctypes.c_int
            fd = self.libc.inotify_init1(IN_NONBLOCK | IN_CLOEXEC)
        except (OSError, AttributeError):
            return False
        if fd < 0:
            return False
        self.fd = fd
        self.add_tree(self.vault_root)
        loop.add_reader(self.fd, self._on_readable)
        return True

    def stop(self, loop):
        if self.fd >= 0:
            loop.remove_reader(self.fd)
            os.close(self.fd)
            self.fd = -1
        self.wd_to_dir.clear()
        self.dir_to_wd.clear()

    def _rel_dir(self, directory):
        if directory == self.vault_root:
            return ""
        return directory.relative_to(self.vault_root).as_posix()

    def add_tree(self, root):
        if self.fd < 0 or not root.is_dir() or root.is_symlink():
            return
        stack = [root]
        while stack:
            cur = stack.pop()
            if cur.is_symlink():
                continue
            rel = self._rel_dir(cur)
            if rel and is_ignored_path(unicodedata.normalize("NFC", rel)):
                continue
            if cur not in self.dir_to_wd:
                wd = self.libc.inotify_add_watch(
                    self.fd,
                    os.fsencode(cur),
                    WATCH_MASK,
                )
                if wd >= 0:
                    self.wd_to_dir[wd] = cur
                    self.dir_to_wd[cur] = wd
            try:
                with os.scandir(cur) as entries:
                    for entry in entries:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(Path(entry.path))
            except OSError:
                continue

    def _remove_subtree(self, prefix_dir):
        to_drop = [
            d for d in list(self.dir_to_wd)
            if d == prefix_dir or prefix_dir in d.parents
        ]
        for directory in to_drop:
            wd = self.dir_to_wd.pop(directory, None)
            if wd is not None:
                self.wd_to_dir.pop(wd, None)
                if self.fd >= 0:
                    self.libc.inotify_rm_watch(self.fd, wd)

    def _on_readable(self):
        dirty_paths = set()
        need_rescan = False
        while True:
            try:
                buf = os.read(self.fd, 65536)
            except BlockingIOError:
                break
            except OSError as exc:
                if exc.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                    break
                need_rescan = True
                break
            if not buf:
                break
            offset = 0
            total = len(buf)
            while offset + INOTIFY_HEADER.size <= total:
                wd, mask, _cookie, length = INOTIFY_HEADER.unpack_from(
                    buf, offset
                )
                offset += INOTIFY_HEADER.size
                raw_name = buf[offset:offset + length].rstrip(b"\x00")
                offset += length

                if mask & IN_Q_OVERFLOW:
                    need_rescan = True
                    continue
                if mask & IN_IGNORED:
                    old = self.wd_to_dir.pop(wd, None)
                    if old is not None:
                        self.dir_to_wd.pop(old, None)
                    continue

                base_dir = self.wd_to_dir.get(wd)
                if base_dir is None:
                    continue
                if mask & (IN_DELETE_SELF | IN_MOVE_SELF):
                    self._remove_subtree(base_dir)
                    need_rescan = True
                    continue
                if not raw_name:
                    continue
                try:
                    name = os.fsdecode(raw_name)
                except UnicodeDecodeError:
                    continue
                full_path = base_dir / name
                rel_raw = full_path.relative_to(self.vault_root).as_posix()
                try:
                    rel_path = normalize_rel_path(rel_raw)
                except ValueError:
                    continue
                if is_ignored_path(rel_path):
                    continue

                if mask & IN_ISDIR:
                    if mask & (IN_CREATE | IN_MOVED_TO):
                        self.add_tree(full_path)
                        need_rescan = True
                    elif mask & (IN_DELETE | IN_MOVED_FROM):
                        self._remove_subtree(full_path)
                        need_rescan = True
                else:
                    dirty_paths.add(rel_path)

        if need_rescan:
            self.add_tree(self.vault_root)
            self.on_rescan()
        elif dirty_paths:
            self.on_paths(dirty_paths)


class VaultSyncServer:
    def __init__(
        self,
        vault_dir,
        state_dir,
        plugin_dir,
        max_file_mb,
        history_keep,
        sweep_seconds,
    ):
        self.vault_root = Path(vault_dir).resolve()
        self.vault_root.mkdir(parents=True, exist_ok=True)
        self.plugin_dir = Path(plugin_dir) if plugin_dir else None
        self.max_file_bytes = int(max_file_mb) * 1024 * 1024
        self.sweep_seconds = max(10, int(sweep_seconds))
        self.db = StateDB(state_dir, history_keep=history_keep)
        self.lock = asyncio.Lock()
        self.recent_writes = {}
        self.ws_clients = {}
        self.pending_paths = set()
        self.pending_rescan = False
        self.debounce_handle = None
        self.sweep_task = None
        self.watcher = InotifyWatcher(
            self.vault_root,
            self._schedule_paths,
            self._schedule_rescan,
        )

    def _mark_echo(self, rel_path, sha256_or_none):
        now = time.monotonic()
        self.recent_writes[rel_path] = (
            sha256_or_none,
            now + ECHO_TTL_SECONDS,
        )
        if len(self.recent_writes) > 2048:
            expired = [
                k for k, (_, exp) in self.recent_writes.items() if exp <= now
            ]
            for key in expired:
                self.recent_writes.pop(key, None)

    def _is_echo(self, rel_path, sha256_or_none):
        entry = self.recent_writes.get(rel_path)
        if entry is None:
            return False
        expected, exp = entry
        if time.monotonic() > exp:
            self.recent_writes.pop(rel_path, None)
            return False
        return expected == sha256_or_none

    def _schedule_paths(self, paths):
        self.pending_paths.update(paths)
        self._arm_debounce()

    def _schedule_rescan(self):
        self.pending_rescan = True
        self._arm_debounce()

    def _arm_debounce(self):
        loop = asyncio.get_running_loop()
        if self.debounce_handle is not None:
            self.debounce_handle.cancel()
        self.debounce_handle = loop.call_later(
            0.25,
            lambda: asyncio.create_task(self._flush_watch_events()),
        )

    async def _flush_watch_events(self):
        self.debounce_handle = None
        do_rescan = self.pending_rescan
        paths = list(self.pending_paths)
        self.pending_rescan = False
        self.pending_paths.clear()
        if do_rescan:
            events = await self.scan_vault()
        else:
            events = []
            async with self.lock:
                for rel_path in paths:
                    event = self._reconcile_path_locked(rel_path)
                    if event is not None:
                        events.append(event)
        for event in events:
            await self.broadcast_change(event, client_id="")

    def _reconcile_path_locked(self, rel_path):
        if is_ignored_path(rel_path):
            return None
        try:
            disk_path = safe_disk_path(self.vault_root, rel_path)
        except ValueError:
            return None
        row = self.db.get_file(rel_path)
        if not disk_path.exists():
            if self._is_echo(rel_path, None):
                if row is None or row["deleted"]:
                    return None
            if row is not None and not row["deleted"]:
                return self.db.record_delete(rel_path, "local")
            return None
        try:
            st = disk_path.lstat()
        except OSError:
            return None
        if not stat.S_ISREG(st.st_mode):
            return None
        if st.st_size > self.max_file_bytes:
            return None
        if (
            row is not None
            and not row["deleted"]
            and int(row["size"]) == st.st_size
            and int(row["mtime_ns"]) == st.st_mtime_ns
        ):
            return None
        try:
            sha256, size, mtime_ns = hash_file(disk_path)
        except (OSError, ValueError):
            return None
        if self._is_echo(rel_path, sha256):
            if (
                row is not None
                and not row["deleted"]
                and row["sha256"] == sha256
            ):
                return None
        if row is not None and not row["deleted"] and row["sha256"] == sha256:
            self.db.update_mtime_only(rel_path, mtime_ns)
            return None
        return self.db.record_upsert(rel_path, sha256, size, mtime_ns, "local")

    async def scan_vault(self):
        events = []
        async with self.lock:
            existing = self.db.all_files()
            seen = set()
            stack = [self.vault_root]
            while stack:
                cur_dir = stack.pop()
                try:
                    entries = list(os.scandir(cur_dir))
                except OSError:
                    continue
                for entry in entries:
                    if entry.is_symlink():
                        continue
                    if entry.name.startswith(".vault-sync-tmp-"):
                        if entry.is_file(follow_symlinks=False):
                            try:
                                st_tmp = entry.stat(follow_symlinks=False)
                                if time.time() - st_tmp.st_mtime > 3600:
                                    os.unlink(entry.path)
                            except OSError:
                                pass
                        continue
                    full_path = Path(entry.path)
                    rel_raw = full_path.relative_to(self.vault_root).as_posix()
                    try:
                        rel_path = normalize_rel_path(rel_raw)
                    except ValueError:
                        continue
                    if is_ignored_path(rel_path):
                        continue
                    if entry.is_dir(follow_symlinks=False):
                        stack.append(full_path)
                        continue
                    if not entry.is_file(follow_symlinks=False):
                        continue
                    seen.add(rel_path)
                    try:
                        st = entry.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    if st.st_size > self.max_file_bytes:
                        continue
                    row = existing.get(rel_path)
                    if (
                        row is not None
                        and not row["deleted"]
                        and int(row["size"]) == st.st_size
                        and int(row["mtime_ns"]) == st.st_mtime_ns
                    ):
                        continue
                    try:
                        sha256, size, mtime_ns = hash_file(full_path)
                    except (OSError, ValueError):
                        continue
                    if (
                        row is not None
                        and not row["deleted"]
                        and row["sha256"] == sha256
                    ):
                        self.db.update_mtime_only(rel_path, mtime_ns)
                        continue
                    ev = self.db.record_upsert(
                        rel_path, sha256, size, mtime_ns, "local"
                    )
                    events.append(ev)

            for rel_path, row in existing.items():
                if not row["deleted"] and rel_path not in seen:
                    ev = self.db.record_delete(rel_path, "local")
                    if ev is not None:
                        events.append(ev)
        return events

    async def _periodic_sweep(self):
        while True:
            await asyncio.sleep(self.sweep_seconds)
            try:
                events = await self.scan_vault()
                for event in events:
                    await self.broadcast_change(event, client_id="")
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                print(
                    f"vault-sync: sweep error: {exc}",
                    file=sys.stderr,
                    flush=True,
                )

    async def broadcast_change(self, event, client_id=""):
        if not self.ws_clients:
            return
        payload = json.dumps({
            "type": "change",
            "seq": event["seq"],
            "path": event["path"],
            "rev": event["rev"],
            "sha256": event["sha256"],
            "size": event["size"],
            "mtime_ms": event["mtime_ms"],
            "deleted": event["deleted"],
            "client_id": client_id,
        })
        dead = []
        revoked = []
        for ws, (dev, _cid) in list(self.ws_clients.items()):
            if not self.db.is_device_active(dev):
                revoked.append(ws)
                continue
            try:
                await ws.send_str(payload)
            except Exception:
                dead.append(ws)
        for ws in revoked:
            self.ws_clients.pop(ws, None)
            try:
                await ws.close(code=4001, message=b"token revoked")
            except Exception:
                pass
        for ws in dead:
            self.ws_clients.pop(ws, None)

    def _authenticate(self, request):
        auth = request.headers.get("Authorization", "")
        if not auth.startswith("Bearer "):
            return None
        token = auth[7:].strip()
        return self.db.verify_token(token)

    def _require_auth(self, request):
        device = self._authenticate(request)
        if device is None:
            raise web.HTTPUnauthorized(
                text=json.dumps({"error": "unauthorized"}),
                content_type="application/json",
            )
        return device

    def _parse_path_param(self, request):
        raw = request.query.get("path", "")
        try:
            rel_path = normalize_rel_path(raw)
        except ValueError as exc:
            raise web.HTTPBadRequest(
                text=json.dumps({"error": str(exc)}),
                content_type="application/json",
            )
        if is_ignored_path(rel_path):
            raise web.HTTPBadRequest(
                text=json.dumps({"error": "path is excluded from sync"}),
                content_type="application/json",
            )
        try:
            disk_path = safe_disk_path(self.vault_root, rel_path)
        except ValueError as exc:
            raise web.HTTPBadRequest(
                text=json.dumps({"error": str(exc)}),
                content_type="application/json",
            )
        return rel_path, disk_path

    async def handle_index(self, _request):
        has_plugin = bool(
            self.plugin_dir
            and (self.plugin_dir / "manifest.json").is_file()
        )
        plugin_block = ""
        if has_plugin:
            plugin_block = (
                "<h2>Obsidian Plugin</h2>"
                "<ul>"
                '<li><a href="/plugin/vault-sync-plugin.zip">'
                "vault-sync-plugin.zip</a></li>"
                '<li><a href="/plugin/manifest.json">manifest.json</a></li>'
                '<li><a href="/plugin/main.js">main.js</a></li>'
                '<li><a href="/plugin/styles.css">styles.css</a></li>'
                "</ul>"
            )
        html = (
            "<!doctype html><html><head><meta charset='utf-8'>"
            "<meta name='viewport' "
            "content='width=device-width,initial-scale=1'>"
            "<title>Vault Sync</title>"
            "<style>body{font-family:system-ui,sans-serif;max-width:40rem;"
            "margin:3rem auto;padding:0 1rem;background:#111;color:#e5e5e5}"
            "a{color:#7cc4fa}code{background:#222;padding:2px 6px;"
            "border-radius:4px}</style></head><body>"
            "<h1>Vault Sync</h1>"
            "<p>Status: running. API requires per-device bearer token.</p>"
            f"{plugin_block}"
            "</body></html>"
        )
        return web.Response(text=html, content_type="text/html")

    async def handle_health(self, _request):
        return web.json_response({"ok": True})

    async def handle_status(self, request):
        device = self._require_auth(request)
        try:
            vfs = os.statvfs(self.vault_root)
            disk_total = int(vfs.f_blocks * vfs.f_frsize)
            disk_free = int(vfs.f_bavail * vfs.f_frsize)
        except OSError:
            disk_total = 0
            disk_free = 0
        return web.json_response({
            "ok": True,
            "device": device,
            "vault_name": self.vault_root.name,
            "head_seq": self.db.head_seq(),
            "file_count": self.db.live_count(),
            "vault_bytes": self.db.live_bytes(),
            "history_bytes": self.db.history_bytes(),
            "disk_total_bytes": disk_total,
            "disk_free_bytes": disk_free,
        })

    async def handle_changes(self, request):
        self._require_auth(request)
        raw_since = request.query.get("since", "0")
        try:
            since = int(raw_since)
        except ValueError:
            raise web.HTTPBadRequest(
                text=json.dumps({"error": "invalid since cursor"}),
                content_type="application/json",
            )
        async with self.lock:
            head_seq, full, changes = self.db.get_changes_since(since)
        return web.json_response({
            "head_seq": head_seq,
            "full": full,
            "changes": changes,
        })

    async def handle_get_file(self, request):
        self._require_auth(request)
        rel_path, disk_path = self._parse_path_param(request)
        async with self.lock:
            self._reconcile_path_locked(rel_path)
            row = self.db.get_file(rel_path)
            if row is None or row["deleted"] or not disk_path.is_file():
                raise web.HTTPNotFound(
                    text=json.dumps({"error": "not found"}),
                    content_type="application/json",
                )
            flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
            try:
                fd = os.open(disk_path, flags)
            except OSError:
                raise web.HTTPNotFound(
                    text=json.dumps({"error": "not found"}),
                    content_type="application/json",
                )
            meta = dict(row)

        response = web.StreamResponse(
            status=200,
            headers={
                "Content-Type": "application/octet-stream",
                "ETag": f'"{meta["sha256"]}"',
                "X-Rev": str(meta["rev"]),
                "X-Sha256": meta["sha256"],
                "X-Mtime-Ms": str(meta["mtime_ms"]),
                "X-Size": str(meta["size"]),
                "Cache-Control": "no-store",
            },
        )
        await response.prepare(request)
        try:
            with os.fdopen(fd, "rb") as fh:
                while True:
                    chunk = fh.read(CHUNK_SIZE)
                    if not chunk:
                        break
                    await response.write(chunk)
            await response.write_eof()
        except ConnectionResetError:
            pass
        return response

    async def handle_put_file(self, request):
        device = self._require_auth(request)
        rel_path, disk_path = self._parse_path_param(request)
        if_match = request.headers.get("If-Match", "").strip().strip('"')
        client_id = request.headers.get("X-Client-Id", "").strip()[:64]
        raw_mtime = request.headers.get("X-Mtime-Ms", "").strip()

        try:
            disk_path.parent.mkdir(parents=True, exist_ok=True)
        except FileExistsError:
            raise web.HTTPConflict(
                text=json.dumps({"error": "parent path is a file"}),
                content_type="application/json",
            )
        tmp_name = f".vault-sync-tmp-{secrets.token_hex(8)}"
        tmp_path = disk_path.parent / tmp_name
        hasher = hashlib.sha256()
        total_size = 0

        try:
            tmp_fd = os.open(
                tmp_path,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL,
                0o600,
            )
            try:
                with os.fdopen(tmp_fd, "wb") as fh:
                    reader = request.content.iter_chunked(CHUNK_SIZE)
                    async for chunk in reader:
                        total_size += len(chunk)
                        if total_size > self.max_file_bytes:
                            raise web.HTTPRequestEntityTooLarge(
                                max_size=self.max_file_bytes,
                                actual_size=total_size,
                            )
                        hasher.update(chunk)
                        fh.write(chunk)
                    fh.flush()
                    os.fsync(fh.fileno())
            except Exception:
                tmp_path.unlink(missing_ok=True)
                raise

            new_sha256 = hasher.hexdigest()

            if raw_mtime:
                try:
                    req_ms = int(raw_mtime)
                    if 946_684_800_000 <= req_ms <= now_ms() + 86_400_000:
                        os.utime(tmp_path, ns=(req_ms * 1_000_000,) * 2)
                except ValueError:
                    pass

            async with self.lock:
                self._reconcile_path_locked(rel_path)
                if disk_path.is_dir():
                    raise web.HTTPConflict(
                        text=json.dumps({"error": "target is a directory"}),
                        content_type="application/json",
                    )
                cur = self.db.get_file(rel_path)
                cur_live = cur is not None and not cur["deleted"]

                if cur_live and cur["sha256"] == new_sha256:
                    tmp_path.unlink(missing_ok=True)
                    return web.json_response({
                        "seq": self.db.head_seq(),
                        "path": rel_path,
                        "rev": int(cur["rev"]),
                        "sha256": cur["sha256"],
                        "size": int(cur["size"]),
                        "mtime_ms": int(cur["mtime_ms"]),
                    })

                if if_match:
                    matched = False
                    if if_match in ("0", "none"):
                        matched = not cur_live
                    elif cur_live:
                        matched = (
                            if_match == str(cur["rev"])
                            or if_match == cur["sha256"]
                        )
                    if not matched:
                        tmp_path.unlink(missing_ok=True)
                        cur_info = {
                            "rev": int(cur["rev"]) if cur else 0,
                            "sha256": cur["sha256"] if cur_live else "",
                            "size": int(cur["size"]) if cur_live else 0,
                            "mtime_ms": (
                                int(cur["mtime_ms"]) if cur_live else 0
                            ),
                            "deleted": not cur_live,
                        }
                        return web.json_response(
                            {"error": "conflict", "current": cur_info},
                            status=409,
                        )

                if cur_live and disk_path.is_file():
                    self.db.snapshot_file(
                        rel_path,
                        int(cur["rev"]),
                        cur["sha256"],
                        int(cur["size"]),
                        disk_path,
                        device,
                    )

                self._mark_echo(rel_path, new_sha256)
                os.chmod(tmp_path, 0o600)
                os.replace(tmp_path, disk_path)
                self.watcher.add_tree(disk_path.parent)
                st = disk_path.stat()
                event = self.db.record_upsert(
                    rel_path, new_sha256, total_size, st.st_mtime_ns, device
                )

            await self.broadcast_change(event, client_id=client_id)
            return web.json_response(event)
        finally:
            if tmp_path.exists():
                tmp_path.unlink(missing_ok=True)

    async def handle_delete_file(self, request):
        device = self._require_auth(request)
        rel_path, disk_path = self._parse_path_param(request)
        if_match = request.headers.get("If-Match", "").strip().strip('"')
        client_id = request.headers.get("X-Client-Id", "").strip()[:64]

        async with self.lock:
            self._reconcile_path_locked(rel_path)
            cur = self.db.get_file(rel_path)
            cur_live = cur is not None and not cur["deleted"]

            if not cur_live:
                return web.json_response({
                    "seq": self.db.head_seq(),
                    "path": rel_path,
                    "rev": int(cur["rev"]) if cur else 0,
                    "deleted": True,
                })

            if if_match:
                matched = (
                    if_match == str(cur["rev"])
                    or if_match == cur["sha256"]
                )
                if not matched:
                    return web.json_response(
                        {
                            "error": "conflict",
                            "current": {
                                "rev": int(cur["rev"]),
                                "sha256": cur["sha256"],
                                "size": int(cur["size"]),
                                "mtime_ms": int(cur["mtime_ms"]),
                                "deleted": False,
                            },
                        },
                        status=409,
                    )

            if disk_path.is_file():
                self.db.snapshot_file(
                    rel_path,
                    int(cur["rev"]),
                    cur["sha256"],
                    int(cur["size"]),
                    disk_path,
                    device,
                )
                self._mark_echo(rel_path, None)
                disk_path.unlink(missing_ok=True)
                prune_empty_parents(self.vault_root, disk_path.parent)

            event = self.db.record_delete(rel_path, device)

        if event is not None:
            await self.broadcast_change(event, client_id=client_id)
            return web.json_response(event)
        return web.json_response({
            "seq": self.db.head_seq(),
            "path": rel_path,
            "rev": int(cur["rev"]),
            "deleted": True,
        })

    async def handle_rescan(self, request):
        self._require_auth(request)
        events = await self.scan_vault()
        for event in events:
            await self.broadcast_change(event, client_id="")
        return web.json_response({
            "head_seq": self.db.head_seq(),
            "updated": len(events),
        })

    async def handle_deleted(self, request):
        self._require_auth(request)
        items = self.db.list_deleted()
        return web.json_response({"deleted": items})

    async def handle_history(self, request):
        self._require_auth(request)
        raw_prefix = request.query.get("prefix", "")
        if raw_prefix:
            clean = raw_prefix.rstrip("/")
            try:
                norm = normalize_rel_path(clean)
            except ValueError as exc:
                raise web.HTTPBadRequest(
                    text=json.dumps({"error": str(exc)}),
                    content_type="application/json",
                )
            items = self.db.list_history_prefix(f"{norm}/")
            return web.json_response({"prefix": f"{norm}/", "history": items})
        rel_path, _ = self._parse_path_param(request)
        items = self.db.list_history(rel_path)
        return web.json_response({"path": rel_path, "history": items})

    async def handle_history_content(self, request):
        self._require_auth(request)
        rel_path, _ = self._parse_path_param(request)
        raw_id = request.query.get("id", "")
        try:
            history_id = int(raw_id)
        except ValueError:
            raise web.HTTPBadRequest(
                text=json.dumps({"error": "invalid history id"}),
                content_type="application/json",
            )
        entry = self.db.get_history_entry(rel_path, history_id)
        if entry is None:
            raise web.HTTPNotFound(
                text=json.dumps({"error": "snapshot not found"}),
                content_type="application/json",
            )
        blob = self.db.history_dir / entry["blob_name"]
        if not blob.is_file():
            raise web.HTTPNotFound(
                text=json.dumps({"error": "snapshot blob missing"}),
                content_type="application/json",
            )
        response = web.StreamResponse(
            status=200,
            headers={
                "Content-Type": "application/octet-stream",
                "X-Rev": str(entry["rev"]),
                "X-Sha256": entry["sha256"],
                "X-Ts-Ms": str(entry["ts_ms"]),
                "Cache-Control": "no-store",
            },
        )
        await response.prepare(request)
        try:
            with gzip.open(blob, "rb") as fh:
                while True:
                    chunk = fh.read(CHUNK_SIZE)
                    if not chunk:
                        break
                    await response.write(chunk)
            await response.write_eof()
        except ConnectionResetError:
            pass
        return response

    def _restore_entry_locked(self, rel_path, disk_path, entry, device):
        blob = self.db.history_dir / entry["blob_name"]
        if not blob.is_file():
            raise FileNotFoundError("snapshot blob missing")
        self._reconcile_path_locked(rel_path)
        if disk_path.is_dir():
            raise IsADirectoryError("target is a directory")
        cur = self.db.get_file(rel_path)
        if cur is not None and not cur["deleted"] and disk_path.is_file():
            self.db.snapshot_file(
                rel_path,
                int(cur["rev"]),
                cur["sha256"],
                int(cur["size"]),
                disk_path,
                device,
            )
        disk_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = disk_path.parent / f".vault-sync-tmp-{secrets.token_hex(8)}"
        hasher = hashlib.sha256()
        total_size = 0
        try:
            with gzip.open(blob, "rb") as src, open(tmp, "wb") as dst:
                while True:
                    chunk = src.read(CHUNK_SIZE)
                    if not chunk:
                        break
                    hasher.update(chunk)
                    total_size += len(chunk)
                    dst.write(chunk)
                dst.flush()
                os.fsync(dst.fileno())
            new_sha = hasher.hexdigest()
            self._mark_echo(rel_path, new_sha)
            os.chmod(tmp, 0o600)
            os.replace(tmp, disk_path)
            self.watcher.add_tree(disk_path.parent)
            st = disk_path.stat()
            return self.db.record_upsert(
                rel_path, new_sha, total_size, st.st_mtime_ns, device
            )
        finally:
            if tmp.exists():
                tmp.unlink(missing_ok=True)

    async def handle_restore(self, request):
        device = self._require_auth(request)
        client_id = request.headers.get("X-Client-Id", "").strip()[:64]
        try:
            payload = await request.json()
        except Exception:
            raise web.HTTPBadRequest(
                text=json.dumps({"error": "invalid json body"}),
                content_type="application/json",
            )
        raw_items = payload.get("items")
        if raw_items is None:
            raw_items = [payload]
        if not isinstance(raw_items, list) or not raw_items:
            raise web.HTTPBadRequest(
                text=json.dumps({"error": "items list required"}),
                content_type="application/json",
            )

        restored = []
        failed = []
        events = []
        async with self.lock:
            for item in raw_items:
                if not isinstance(item, dict):
                    failed.append({"path": "", "error": "invalid item"})
                    continue
                raw_path = str(item.get("path", ""))
                try:
                    rel_path = normalize_rel_path(raw_path)
                    if is_ignored_path(rel_path):
                        raise ValueError("path is excluded from sync")
                    disk_path = safe_disk_path(self.vault_root, rel_path)
                except ValueError as exc:
                    failed.append({"path": raw_path, "error": str(exc)})
                    continue

                raw_id = item.get("id")
                if raw_id is not None:
                    try:
                        entry = self.db.get_history_entry(
                            rel_path, int(raw_id)
                        )
                    except (TypeError, ValueError):
                        entry = None
                else:
                    entry = self.db.get_latest_history_entry(rel_path)

                if entry is None:
                    failed.append({
                        "path": rel_path,
                        "error": "snapshot not found",
                    })
                    continue

                try:
                    event = self._restore_entry_locked(
                        rel_path, disk_path, entry, device
                    )
                    restored.append(event)
                    events.append(event)
                except Exception as exc:
                    failed.append({"path": rel_path, "error": str(exc)})

        for event in events:
            await self.broadcast_change(event, client_id=client_id)
        return web.json_response({"restored": restored, "failed": failed})

    async def handle_ws(self, request):
        ws = web.WebSocketResponse(heartbeat=25.0, max_msg_size=65536)
        await ws.prepare(request)
        device = None
        client_id = ""
        try:
            first = await asyncio.wait_for(
                ws.receive(),
                timeout=AUTH_TIMEOUT_SECONDS,
            )
            if first.type != WSMsgType.TEXT:
                await ws.close(code=4001, message=b"auth required")
                return ws
            msg = json.loads(first.data)
            if msg.get("type") != "auth":
                await ws.close(code=4001, message=b"auth required")
                return ws
            device = self.db.verify_token(str(msg.get("token", "")))
            if device is None:
                await ws.close(code=4001, message=b"unauthorized")
                return ws
            client_id = str(msg.get("client_id", ""))[:64]
        except Exception:
            await ws.close(code=4001, message=b"auth failed")
            return ws

        self.ws_clients[ws] = (device, client_id)
        try:
            await ws.send_json({
                "type": "hello",
                "device": device,
                "head_seq": self.db.head_seq(),
            })
            async for msg in ws:
                if msg.type == WSMsgType.TEXT:
                    try:
                        data = json.loads(msg.data)
                    except json.JSONDecodeError:
                        continue
                    if data.get("type") == "ping":
                        if not self.db.is_device_active(device):
                            await ws.close(code=4001, message=b"token revoked")
                            break
                        await ws.send_json({
                            "type": "pong",
                            "head_seq": self.db.head_seq(),
                        })
                elif msg.type == WSMsgType.ERROR:
                    break
        finally:
            self.ws_clients.pop(ws, None)
        return ws

    async def handle_plugin_file(self, request):
        if self.plugin_dir is None:
            raise web.HTTPNotFound()
        name = request.match_info.get("name", "")
        if name == "vault-sync-plugin.zip":
            buf = io.BytesIO()
            with zipfile.ZipFile(
                buf, "w", compression=zipfile.ZIP_DEFLATED
            ) as zf:
                for fname in PLUGIN_FILES:
                    fpath = self.plugin_dir / fname
                    if not fpath.is_file():
                        raise web.HTTPNotFound()
                    zf.writestr(f"vault-sync/{fname}", fpath.read_bytes())
            return web.Response(
                body=buf.getvalue(),
                content_type="application/zip",
                headers={
                    "Content-Disposition": (
                        'attachment; filename="vault-sync-plugin.zip"'
                    ),
                    "Cache-Control": "no-cache",
                },
            )
        ctype = PLUGIN_FILES.get(name)
        if ctype is None:
            raise web.HTTPNotFound()
        fpath = self.plugin_dir / name
        if not fpath.is_file():
            raise web.HTTPNotFound()
        return web.Response(
            body=fpath.read_bytes(),
            headers={
                "Content-Type": ctype,
                "Cache-Control": "no-cache",
            },
        )

    def build_app(self):
        app = web.Application(
            client_max_size=self.max_file_bytes + 65536,
            middlewares=[cors_middleware],
        )
        app.router.add_get("/", self.handle_index)
        app.router.add_get("/v1/health", self.handle_health)
        app.router.add_get("/v1/status", self.handle_status)
        app.router.add_get("/v1/changes", self.handle_changes)
        app.router.add_get("/v1/file", self.handle_get_file)
        app.router.add_put("/v1/file", self.handle_put_file)
        app.router.add_delete("/v1/file", self.handle_delete_file)
        app.router.add_post("/v1/rescan", self.handle_rescan)
        app.router.add_get("/v1/deleted", self.handle_deleted)
        app.router.add_get("/v1/history", self.handle_history)
        app.router.add_get("/v1/history/content", self.handle_history_content)
        app.router.add_post("/v1/restore", self.handle_restore)
        app.router.add_get("/v1/events", self.handle_ws)
        app.router.add_get("/plugin/{name}", self.handle_plugin_file)
        app.on_startup.append(self._on_startup)
        app.on_cleanup.append(self._on_cleanup)
        return app

    async def _on_startup(self, _app):
        await self.scan_vault()
        loop = asyncio.get_running_loop()
        if not self.watcher.start(loop):
            print(
                "vault-sync: inotify unavailable, using periodic sweep",
                file=sys.stderr,
                flush=True,
            )
        self.sweep_task = asyncio.create_task(self._periodic_sweep())

    async def _on_cleanup(self, _app):
        if self.debounce_handle is not None:
            self.debounce_handle.cancel()
        if self.sweep_task is not None:
            self.sweep_task.cancel()
            try:
                await self.sweep_task
            except asyncio.CancelledError:
                pass
        self.watcher.stop(asyncio.get_running_loop())
        for ws in list(self.ws_clients):
            await ws.close(code=1001, message=b"server shutdown")
        self.ws_clients.clear()
        self.db.close()


def cmd_serve(args):
    server = VaultSyncServer(
        vault_dir=args.vault_dir,
        state_dir=args.state_dir,
        plugin_dir=args.plugin_dir,
        max_file_mb=args.max_file_mb,
        history_keep=args.history_keep,
        sweep_seconds=args.sweep_interval,
    )
    app = server.build_app()
    loop = asyncio.new_event_loop()
    asyncio.set_event_loop(loop)
    stop_event = asyncio.Event()
    for sig in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(sig, stop_event.set)

    async def runner():
        app_runner = web.AppRunner(app, access_log=None)
        await app_runner.setup()
        site = web.TCPSite(app_runner, args.host, args.port)
        await site.start()
        print(
            f"vault-sync: listening on {args.host}:{args.port} "
            f"(vault={server.vault_root})",
            flush=True,
        )
        await stop_event.wait()
        await app_runner.cleanup()

    try:
        loop.run_until_complete(runner())
    finally:
        loop.close()


def cmd_token(args):
    db = StateDB(args.state_dir)
    try:
        if args.token_cmd == "create":
            token = db.create_token(args.name, replace=args.replace)
            print(f"Device: {args.name}")
            print(f"Token:  {token}")
        elif args.token_cmd == "list":
            rows = db.list_tokens()
            if not rows:
                print("No tokens configured.")
                return
            for row in rows:
                state = "revoked" if row["revoked"] else "active"
                seen = (
                    time.strftime(
                        "%Y-%m-%d %H:%M:%S",
                        time.localtime(row["last_seen_ms"] / 1000),
                    )
                    if row["last_seen_ms"]
                    else "never"
                )
                print(f"{row['name']:<20} {state:<8} last_seen={seen}")
        elif args.token_cmd == "revoke":
            if db.revoke_token(args.name):
                print(f"Revoked token for '{args.name}'.")
            else:
                print(
                    f"No active token found for '{args.name}'.",
                    file=sys.stderr,
                )
                sys.exit(1)
    finally:
        db.close()


def cmd_status(args):
    db = StateDB(args.state_dir)
    try:
        print(f"Vault:     {Path(args.vault_dir).resolve()}")
        print(f"State:     {args.state_dir}")
        print(f"Head seq:  {db.head_seq()}")
        print(f"Files:     {db.live_count()}")
        active = [t["name"] for t in db.list_tokens() if not t["revoked"]]
        print(f"Devices:   {', '.join(active) if active else 'none'}")
    finally:
        db.close()


def cmd_history(args):
    rel_path = normalize_rel_path(args.path)
    db = StateDB(args.state_dir)
    try:
        items = db.list_history(rel_path)
        if not items:
            print(f"No history for {rel_path}")
            return
        for item in items:
            ts = time.strftime(
                "%Y-%m-%d %H:%M:%S",
                time.localtime(item["ts_ms"] / 1000),
            )
            print(
                f"id={item['id']} rev={item['rev']} size={item['size']} "
                f"by={item['device']} at={ts}"
            )
    finally:
        db.close()


def cmd_restore(args):
    rel_path = normalize_rel_path(args.path)
    vault_root = Path(args.vault_dir).resolve()
    target = safe_disk_path(vault_root, rel_path)
    db = StateDB(args.state_dir)
    try:
        entry = db.get_history_entry(rel_path, args.history_id)
        if entry is None:
            print("History snapshot not found.", file=sys.stderr)
            sys.exit(1)
        blob = Path(args.state_dir) / "history" / entry["blob_name"]
        if not blob.is_file():
            print("Snapshot blob missing on disk.", file=sys.stderr)
            sys.exit(1)
        target.parent.mkdir(parents=True, exist_ok=True)
        tmp = target.parent / f".vault-sync-tmp-{secrets.token_hex(8)}"
        try:
            with gzip.open(blob, "rb") as src, open(tmp, "wb") as dst:
                while True:
                    chunk = src.read(CHUNK_SIZE)
                    if not chunk:
                        break
                    dst.write(chunk)
                dst.flush()
                os.fsync(dst.fileno())
            os.chmod(tmp, 0o600)
            os.replace(tmp, target)
        finally:
            if tmp.exists():
                tmp.unlink(missing_ok=True)
        print(f"Restored {rel_path} from snapshot id={args.history_id}.")
    finally:
        db.close()


def build_parser():
    default_vault = os.environ.get(
        "VAULT_SYNC_DIR",
        str(Path.home() / "vaults" / "Obsidian"),
    )
    default_state = os.environ.get("VAULT_SYNC_STATE_DIR", DEFAULT_STATE_DIR)
    default_plugin = os.environ.get("VAULT_SYNC_PLUGIN_DIR", "")

    parser = argparse.ArgumentParser(prog="vault-sync")
    parser.add_argument("--vault-dir", default=default_vault)
    parser.add_argument("--state-dir", default=default_state)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_serve = sub.add_parser("serve")
    p_serve.add_argument("--host", default="127.0.0.1")
    p_serve.add_argument("--port", type=int, default=DEFAULT_PORT)
    p_serve.add_argument("--plugin-dir", default=default_plugin)
    p_serve.add_argument(
        "--max-file-mb", type=int, default=DEFAULT_MAX_FILE_MB
    )
    p_serve.add_argument(
        "--history-keep", type=int, default=DEFAULT_HISTORY_KEEP
    )
    p_serve.add_argument(
        "--sweep-interval", type=int, default=DEFAULT_SWEEP_SECONDS
    )
    p_serve.set_defaults(func=cmd_serve)

    p_token = sub.add_parser("token")
    token_sub = p_token.add_subparsers(dest="token_cmd", required=True)
    p_tc = token_sub.add_parser("create")
    p_tc.add_argument("name")
    p_tc.add_argument("--replace", action="store_true")
    p_tc.set_defaults(func=cmd_token)
    p_tl = token_sub.add_parser("list")
    p_tl.set_defaults(func=cmd_token)
    p_tr = token_sub.add_parser("revoke")
    p_tr.add_argument("name")
    p_tr.set_defaults(func=cmd_token)

    p_status = sub.add_parser("status")
    p_status.set_defaults(func=cmd_status)

    p_hist = sub.add_parser("history")
    p_hist.add_argument("path")
    p_hist.set_defaults(func=cmd_history)

    p_rest = sub.add_parser("restore")
    p_rest.add_argument("path")
    p_rest.add_argument("history_id", type=int)
    p_rest.set_defaults(func=cmd_restore)

    return parser


def main():
    parser = build_parser()
    args = parser.parse_args()
    try:
        args.func(args)
    except ValueError as exc:
        print(f"vault-sync: {exc}", file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()

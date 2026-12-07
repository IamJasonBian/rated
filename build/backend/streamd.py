#!/usr/bin/env python3
"""Torrent-to-HTTP host for one machine (coach).

Queenbridge stays the app API. This process does the heavy work: it fetches
one torrent file and serves it with range requests so AVPlayer can play the URL.

Binds the Tailscale address only, so it is reachable on the tailnet and not
published through the public Funnel in front of the Rated API.
"""

from __future__ import annotations

import json
import re
import struct
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import libtorrent as lt

HOST = "100.83.52.15"
PORT = 8021
ROOT = Path("/Users/jasonzb/work/rated-data/streams")
TRACKERS = [
    "udp://tracker.opentrackr.org:1337/announce",
    "udp://open.stealth.si:80/announce",
    "udp://tracker.torrent.eu.org:451/announce",
    "udp://exodus.desync.com:6969/announce",
]

# AVPlayer-ready containers (ISO BMFF).
PLAYABLE_SUFFIXES = {".mp4", ".m4v", ".mov"}
# Also download Matroska; remux to mp4 before marking ready.
TORRENT_VIDEO_SUFFIXES = PLAYABLE_SUFFIXES | {".mkv"}
VIDEO_SUFFIXES = PLAYABLE_SUFFIXES  # adopt/ready path still BMFF-only
HASH_RE = re.compile(r"^[0-9a-f]{40}$")
# Magnets that never get peers leave the UI on "Finding the file on coach…".
METADATA_TIMEOUT_SECS = 45
def _ffmpeg_bin() -> str:
    import os
    import shutil

    for candidate in (
        os.environ.get("FFMPEG"),
        "/opt/homebrew/bin/ffmpeg",
        "/usr/local/bin/ffmpeg",
        shutil.which("ffmpeg"),
    ):
        if candidate and Path(candidate).is_file():
            return candidate
    return "ffmpeg"


FFMPEG = _ffmpeg_bin()


def log(msg: str) -> None:
    print(msg, flush=True)


def _allocated_enough(path: Path) -> bool:
    try:
        st = path.stat()
    except OSError:
        return False
    if st.st_size <= 1024 * 1024:
        return False
    allocated = st.st_blocks * 512
    return allocated >= int(st.st_size * 0.98)


def _file_looks_complete(path: Path) -> bool:
    """Reject sparse / still-downloading BMFF files that libtorrent preallocated."""
    if not _allocated_enough(path):
        return False
    try:
        head = path.read_bytes()[:12]
    except OSError:
        return False
    # ISO BMFF: size(4) + 'ftyp'
    return len(head) >= 8 and head[4:8] == b"ftyp"


def _mkv_looks_complete(path: Path) -> bool:
    """Complete Matroska on disk (EBML header), still needs remux for AVPlayer."""
    if path.suffix.lower() != ".mkv" or not _allocated_enough(path):
        return False
    try:
        head = path.read_bytes()[:4]
    except OSError:
        return False
    return head == b"\x1a\x45\xdf\xa3"


def remux_mkv_to_mp4(path: Path) -> Path | None:
    """Remux Matroska to a sibling mp4 with moov at the front. None on failure."""
    out = path.with_suffix(".mp4")
    if out.is_file() and _file_looks_complete(out):
        return out
    # Must end in .mp4 so ffmpeg picks the mp4 muxer (".partial" breaks -movflags).
    tmp = out.with_name(out.stem + ".remux-tmp.mp4")
    attempts = (
        ["-map", "0:v:0", "-map", "0:a:0?", "-c", "copy", "-movflags", "+faststart"],
        # Some rips use audio codecs mp4 won't take; re-encode audio only.
        ["-map", "0:v:0", "-map", "0:a:0?", "-c:v", "copy", "-c:a", "aac", "-ac", "2", "-movflags", "+faststart"],
    )
    last_err = ""
    try:
        for extra in attempts:
            if tmp.exists():
                tmp.unlink()
            proc = subprocess.run(
                [FFMPEG, "-y", "-i", str(path), *extra, "-f", "mp4", str(tmp)],
                check=False,
                capture_output=True,
                timeout=60 * 60,
            )
            if proc.returncode == 0 and tmp.is_file() and tmp.stat().st_size > 1024 * 1024:
                tmp.replace(out)
                break
            last_err = (proc.stderr or b"").decode("utf-8", "replace")[-500:]
            log(f"remux attempt failed {path.name}: {last_err}")
        else:
            if tmp.exists():
                tmp.unlink()
            log(f"remux failed {path.name}: {last_err}")
            return None
    except (OSError, subprocess.SubprocessError) as exc:
        log(f"remux error {path}: {exc}")
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass
        return None
    if not _file_looks_complete(out):
        log(f"remux produced incomplete {out}")
        return None
    log(f"remuxed {path.name} -> {out.name}")
    return out


def _iter_atom_headers(path: Path):
    """Yield (pos, header, size, typ) by scanning atom headers only."""
    with path.open("rb") as fh:
        pos = 0
        file_size = path.stat().st_size
        while pos + 8 <= file_size:
            fh.seek(pos)
            head = fh.read(16)
            if len(head) < 8:
                break
            size, typ = struct.unpack(">I4s", head[:8])
            header = 8
            if size == 1:
                if len(head) < 16:
                    break
                size = struct.unpack(">Q", head[8:16])[0]
                header = 16
            elif size == 0:
                size = file_size - pos
            if size < header:
                break
            yield pos, header, size, typ
            pos += size


def _patch_moov_offsets(moov: bytearray, shift: int, start: int = 8, end: int | None = None) -> None:
    pos = start
    if end is None:
        end = len(moov)
    while pos + 8 <= end:
        size, typ = struct.unpack(">I4s", moov[pos : pos + 8])
        header = 8
        if size == 1:
            size = struct.unpack(">Q", moov[pos + 8 : pos + 16])[0]
            header = 16
        elif size == 0:
            size = end - pos
        if size < header or pos + size > end:
            break
        if typ in (b"stco", b"co64"):
            entry_size = 4 if typ == b"stco" else 8
            base = pos + header + 4
            count = struct.unpack(">I", moov[base : base + 4])[0]
            base += 4
            for i in range(count):
                off = base + i * entry_size
                if typ == b"stco":
                    val = struct.unpack(">I", moov[off : off + 4])[0] + shift
                    moov[off : off + 4] = struct.pack(">I", val)
                else:
                    val = struct.unpack(">Q", moov[off : off + 8])[0] + shift
                    moov[off : off + 8] = struct.pack(">Q", val)
        elif typ in (b"trak", b"mdia", b"minf", b"stbl", b"edts", b"udta"):
            _patch_moov_offsets(moov, shift, pos + header, pos + size)
        pos += size


def ensure_faststart(path: Path) -> Path:
    """Move moov before mdat so AVPlayer can start without scanning the whole file.

    Preserves every atom that already sits before mdat (ftyp/free/…) so chunk
    offsets only need a +moov_size shift.
    """
    atoms = list(_iter_atom_headers(path))
    order = [typ for *_, typ in atoms]
    if b"moov" not in order or b"mdat" not in order:
        return path
    if order.index(b"moov") < order.index(b"mdat"):
        return path

    mdat = next(a for a in atoms if a[3] == b"mdat")
    moov = next(a for a in atoms if a[3] == b"moov")
    leading = [a for a in atoms if a[0] < mdat[0] and a[3] != b"moov"]
    if not leading:
        return path

    with path.open("rb") as fh:
        fh.seek(moov[0])
        moov_bytes = bytearray(fh.read(moov[2]))
        lead_chunks = []
        for pos, _header, size, _typ in leading:
            fh.seek(pos)
            lead_chunks.append(fh.read(size))

    shift = moov[2]
    _patch_moov_offsets(moov_bytes, shift, start=moov[1])

    out = path.with_suffix(path.suffix + ".faststart")
    with path.open("rb") as src, out.open("wb") as dst:
        for chunk in lead_chunks:
            dst.write(chunk)
        dst.write(moov_bytes)
        src.seek(mdat[0])
        remaining = mdat[2]
        while remaining:
            chunk = src.read(min(8 * 1024 * 1024, remaining))
            if not chunk:
                break
            dst.write(chunk)
            remaining -= len(chunk)
    out.replace(path)
    log(f"faststart {path.name}")
    return path


class Job:
    def __init__(self, info_hash: str, file_idx: int | None):
        self.info_hash = info_hash
        self.file_idx = file_idx
        self.status = "starting"
        self.progress = 0.0
        self.name = ""
        self.error = ""
        self.path: Path | None = None
        self.handle = None
        self.started_at = time.time()
        self.trackers: list[str] = []


class Engine:
    def __init__(self) -> None:
        ROOT.mkdir(parents=True, exist_ok=True)
        settings = lt.default_settings()
        settings["listen_interfaces"] = "0.0.0.0:6881"
        settings["enable_dht"] = True
        params = lt.session_params()
        params.settings = settings
        self.session = lt.session(params)
        self.session.start_dht()
        self.session.add_dht_router("router.bittorrent.com", 6881)
        self.session.add_dht_router("router.utorrent.com", 6881)
        self.session.add_dht_router("dht.transmissionbt.com", 6881)
        self.jobs: dict[str, Job] = {}
        self.lock = threading.Lock()
        self.reindex()
        threading.Thread(target=self._pump, daemon=True).start()

    def reindex(self) -> None:
        """Rebuild the in-memory index from streams/{hash} dirs already on disk."""
        if not ROOT.is_dir():
            return
        adopted = 0
        for path in sorted(ROOT.iterdir()):
            if not path.is_dir() or not HASH_RE.match(path.name):
                continue
            info_hash = path.name.lower()
            with self.lock:
                if info_hash in self.jobs:
                    continue
                job = Job(info_hash, None)
                self.jobs[info_hash] = job
            if self._adopt_existing(job):
                adopted += 1
            else:
                with self.lock:
                    self.jobs.pop(info_hash, None)
        log(f"reindex adopted={adopted}")

    def prepare(
        self,
        info_hash: str,
        file_idx: int | None,
        trackers: list[str] | None = None,
    ) -> Job:
        info_hash = info_hash.lower()
        extra = [t.strip() for t in (trackers or []) if isinstance(t, str) and t.strip()]
        with self.lock:
            job = self.jobs.get(info_hash)
            if job is not None:
                if job.status == "ready" and job.path is not None and job.path.is_file():
                    return job
                if job.status == "ready":
                    # Disk was pruned under us — drop the stale index entry.
                    self._forget_locked(job)
                    job = None
                elif job.status == "failed":
                    self._forget_locked(job)
                    job = None
                elif job.status == "metadata" and extra and not job.trackers:
                    # Earlier attempt used only default trackers; retry with Torrentio's.
                    self._forget_locked(job)
                    job = None
                elif job.handle is not None or job.status in {"metadata", "downloading", "starting"}:
                    existing = job
                else:
                    existing = job
            else:
                existing = None
            if existing is not None:
                job = existing
            else:
                job = Job(info_hash, file_idx)
                self.jobs[info_hash] = job
        # Cache hit / heal: serve an existing video even if magnet metadata hangs.
        if self._adopt_existing(job):
            return job
        if job.handle is not None:
            return job
        seen: set[str] = set()
        magnet_trackers: list[str] = []
        for tracker in extra + TRACKERS:
            if tracker in seen:
                continue
            seen.add(tracker)
            magnet_trackers.append(tracker)
        job.trackers = list(extra)
        magnet = "magnet:?xt=urn:btih:" + info_hash
        for tracker in magnet_trackers:
            magnet += "&tr=" + tracker
        atp = lt.parse_magnet_uri(magnet)
        atp.save_path = str(ROOT / info_hash)
        (ROOT / info_hash).mkdir(parents=True, exist_ok=True)
        if hasattr(lt, "torrent_flags"):
            atp.flags |= lt.torrent_flags.sequential_download
        job.handle = self.session.add_torrent(atp)
        job.status = "metadata"
        job.started_at = time.time()
        if file_idx is not None:
            job.file_idx = file_idx
        log(f"added {info_hash} trackers={len(magnet_trackers)}")
        return job

    def forget(self, info_hash: str) -> bool:
        """Drop a hash from the index (after cleanup deletes its directory)."""
        info_hash = info_hash.lower()
        with self.lock:
            job = self.jobs.get(info_hash)
            if job is None:
                return False
            self._forget_locked(job)
            return True

    def _forget_locked(self, job: Job) -> None:
        handle = job.handle
        job.handle = None
        job.status = "failed"
        job.error = "forgotten"
        self.jobs.pop(job.info_hash, None)
        if handle is not None:
            try:
                self.session.remove_torrent(handle)
            except Exception as exc:
                log(f"remove_torrent {job.info_hash}: {exc}")
        log(f"forgot {job.info_hash}")

    def _adopt_existing(self, job: Job) -> bool:
        """If a complete playable file already sits under streams/{hash}, mark ready.

        Prefers an existing BMFF; otherwise remuxes a complete .mkv to .mp4.
        """
        root = ROOT / job.info_hash
        if not root.is_dir():
            return False
        playable = [
            p for p in root.rglob("*")
            if p.is_file()
            and p.suffix.lower() in PLAYABLE_SUFFIXES
            and _file_looks_complete(p)
            and ".partial" not in p.name
        ]
        if playable:
            path = max(playable, key=lambda p: p.stat().st_size)
            try:
                path = ensure_faststart(path)
            except Exception as exc:
                log(f"faststart failed {path}: {exc}")
            job.path = path.resolve()
            job.name = path.name
            job.progress = 1.0
            job.status = "ready"
            log(f"adopted {job.info_hash} {job.path}")
            return True
        mkvs = [
            p for p in root.rglob("*")
            if p.is_file() and _mkv_looks_complete(p)
        ]
        if not mkvs:
            return False
        source = max(mkvs, key=lambda p: p.stat().st_size)
        self._queue_remux(job, source)
        log(f"adopt queued remux {job.info_hash} {source.name}")
        return True

    def _queue_remux(self, job: Job, source: Path) -> None:
        """Mark processing and remux off the pump/request thread (can take minutes)."""
        if job.status == "processing":
            return
        job.path = source.resolve()
        job.name = source.name
        job.progress = 1.0
        job.status = "processing"

        def work() -> None:
            remuxed = remux_mkv_to_mp4(source)
            with self.lock:
                if job.info_hash not in self.jobs:
                    return
                if remuxed is None:
                    job.status = "failed"
                    job.error = "Downloaded, but couldn't convert for playback."
                    log(f"remux failed job {job.info_hash}")
                    return
                job.path = remuxed.resolve()
                job.name = remuxed.name
                job.progress = 1.0
                job.status = "ready"
                log(f"ready remux {job.info_hash} {job.path}")

        threading.Thread(target=work, daemon=True, name=f"remux-{job.info_hash[:8]}").start()

    def index(self) -> dict:
        with self.lock:
            jobs = list(self.jobs.values())
        return {
            "streams": [
                {
                    "id": j.info_hash,
                    "status": j.status,
                    "progress": round(j.progress, 4),
                    "name": j.name,
                }
                for j in jobs
            ]
        }

    def snapshot(self, info_hash: str) -> dict:
        info_hash = info_hash.lower()
        with self.lock:
            job = self.jobs.get(info_hash)
        if job is None:
            # Disk may still have it after a restart before reindex, or cleanup race.
            probe = Job(info_hash, None)
            if self._adopt_existing(probe):
                with self.lock:
                    self.jobs[info_hash] = probe
                job = probe
            else:
                return {"error": "unknown"}
        if job.status == "ready" and (job.path is None or not job.path.is_file()):
            with self.lock:
                if self.jobs.get(info_hash) is job:
                    self._forget_locked(job)
            return {"error": "unknown"}
        url = None
        if job.status == "ready" and job.path is not None:
            url = f"http://{HOST}:{PORT}/files/{job.info_hash}"
        return {
            "id": job.info_hash,
            "status": job.status,
            "progress": round(job.progress, 4),
            "name": job.name,
            "error": job.error,
            "url": url,
        }

    def file_for(self, info_hash: str) -> Path | None:
        with self.lock:
            job = self.jobs.get(info_hash.lower())
            if job is None or job.status != "ready":
                return None
            if job.path is None or not job.path.is_file():
                self._forget_locked(job)
                return None
            return job.path

    def _pump(self) -> None:
        while True:
            with self.lock:
                jobs = list(self.jobs.values())
            for job in jobs:
                self._tick(job)
            time.sleep(0.5)

    def _tick(self, job: Job) -> None:
        handle = job.handle
        # processing: remux thread owns the job until ready/failed.
        if job.status in {"ready", "failed", "processing"}:
            return
        if handle is None:
            self._adopt_existing(job)
            return
        st = handle.status()
        if not st.has_metadata:
            # Magnet metadata can hang; fall back to a file already on disk.
            if self._adopt_existing(job):
                return
            if time.time() - job.started_at >= METADATA_TIMEOUT_SECS:
                job.status = "failed"
                job.error = "Timed out finding peers for this torrent. Try another stream."
                log(f"metadata timeout {job.info_hash}")
                return
            job.status = "metadata"
            return
        if job.path is None:
            try:
                self._choose_file(job, handle)
            except Exception as exc:
                job.status = "failed"
                job.error = str(exc)
                log(f"choose failed {job.info_hash}: {exc}")
                return
        job.progress = float(st.progress)
        complete = (
            st.is_seeding
            or job.progress >= 1.0
            or (st.total_wanted_done >= st.total_wanted > 0)
        )
        if complete and job.path is not None:
            suffix = job.path.suffix.lower()
            if suffix in PLAYABLE_SUFFIXES and _file_looks_complete(job.path):
                try:
                    job.path = ensure_faststart(job.path)
                except Exception as exc:
                    log(f"faststart failed {job.path}: {exc}")
                job.progress = 1.0
                job.status = "ready"
                log(f"ready {job.info_hash} {job.path}")
                return
            if suffix == ".mkv" and _mkv_looks_complete(job.path):
                self._queue_remux(job, job.path)
                return
            # libtorrent may report done before the file is fully allocated.
            job.status = "downloading"
            return
        if job.status == "processing":
            return
        job.status = "downloading"

    def _choose_file(self, job: Job, handle) -> None:
        info = handle.torrent_file()
        files = info.files()
        count = files.num_files()
        entries = []
        for i in range(count):
            path = files.file_path(i)
            size = files.file_size(i)
            entries.append((i, path, size))
            log(f"file {i} {size} {path}")
        if job.file_idx is not None and 0 <= job.file_idx < count:
            chosen = entries[job.file_idx]
        else:
            videos = [e for e in entries if Path(e[1]).suffix.lower() in TORRENT_VIDEO_SUFFIXES]
            pool = videos or entries
            # Prefer the feature (largest), matching adopt — not samples/NFOs.
            chosen = max(pool, key=lambda e: e[2])
        index, rel, size = chosen
        priorities = [0] * count
        priorities[index] = 7
        if hasattr(handle, "prioritize_files"):
            handle.prioritize_files(priorities)
        else:
            for i, prio in enumerate(priorities):
                handle.file_priority(i, prio)
        job.name = Path(rel).name
        job.path = (ROOT / job.info_hash / rel).resolve()
        root = (ROOT / job.info_hash).resolve()
        if root not in job.path.parents and job.path != root:
            raise RuntimeError("torrent path escaped save directory")
        job.file_idx = index
        log(f"chosen {index} {size} {job.path}")


ENGINE = Engine()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args) -> None:
        log(fmt % args)

    def do_GET(self) -> None:
        path = self.path.split("?", 1)[0]
        if path == "/health":
            self._json({"ok": True})
            return
        if path == "/streams":
            self._json(ENGINE.index())
            return
        if path.startswith("/streams/"):
            snap = ENGINE.snapshot(path.rsplit("/", 1)[-1])
            self._json(snap, 404 if snap.get("error") == "unknown" else 200)
            return
        if path.startswith("/files/"):
            self._file(path.rsplit("/", 1)[-1])
            return
        self._json({"error": "not found"}, 404)

    def do_HEAD(self) -> None:
        self.do_GET()

    def do_DELETE(self) -> None:
        path = self.path.split("?", 1)[0]
        if not path.startswith("/streams/"):
            self._json({"error": "not found"}, 404)
            return
        info_hash = path.rsplit("/", 1)[-1].strip().lower()
        if not HASH_RE.match(info_hash):
            self._json({"error": "info_hash must be 40 hex chars"}, 400)
            return
        forgotten = ENGINE.forget(info_hash)
        self._json({"id": info_hash, "forgotten": forgotten})

    def do_POST(self) -> None:
        if self.path.split("?", 1)[0] != "/streams":
            self._json({"error": "not found"}, 404)
            return
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length) if length else b"{}"
        try:
            body = json.loads(raw)
        except json.JSONDecodeError:
            self._json({"error": "bad json"}, 400)
            return
        info_hash = str(body.get("info_hash", "")).strip().lower()
        if not HASH_RE.match(info_hash):
            self._json({"error": "info_hash must be 40 hex chars"}, 400)
            return
        file_idx = body.get("file_idx")
        if file_idx is not None:
            file_idx = int(file_idx)
        raw_trackers = body.get("trackers") or []
        trackers = [str(t) for t in raw_trackers] if isinstance(raw_trackers, list) else []
        ENGINE.prepare(info_hash, file_idx, trackers)
        self._json(ENGINE.snapshot(info_hash))

    def _json(self, payload: dict, status: int = 200) -> None:
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def _file(self, info_hash: str) -> None:
        path = ENGINE.file_for(info_hash)
        if path is None or not path.is_file():
            self._json({"error": "not ready"}, 409)
            return
        size = path.stat().st_size
        start, end = 0, size - 1
        status = 200
        range_h = self.headers.get("Range")
        if range_h and range_h.startswith("bytes="):
            spec = range_h.split("=", 1)[1].split(",", 1)[0].strip()
            left, _, right = spec.partition("-")
            if left:
                start = int(left)
            if right:
                end = int(right)
            if start >= size:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{size}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            end = min(end, size - 1)
            status = 206
        length = end - start + 1
        suffix = path.suffix.lower()
        ctype = "video/mp4" if suffix in {".mp4", ".m4v"} else "application/octet-stream"
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(length))
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        if self.command == "HEAD":
            return
        with path.open("rb") as fh:
            fh.seek(start)
            remaining = length
            while remaining:
                chunk = fh.read(min(256 * 1024, remaining))
                if not chunk:
                    break
                try:
                    self.wfile.write(chunk)
                except (BrokenPipeError, ConnectionResetError):
                    return
                remaining -= len(chunk)


def main() -> None:
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    log(f"streamd http://{HOST}:{PORT}")
    server.serve_forever()


if __name__ == "__main__":
    main()

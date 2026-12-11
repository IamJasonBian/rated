"""streamd finish path: what plays as is, what gets converted, and that conversion yields H.264/AAC mp4."""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
from pathlib import Path
from unittest.mock import MagicMock

import pytest

BACKEND_DIR = Path(__file__).resolve().parent.parent


@pytest.fixture(scope="module")
def streamd(tmp_path_factory):
    import os

    os.environ["RATED_STREAMS_ROOT"] = str(tmp_path_factory.mktemp("streams"))
    sys.modules["libtorrent"] = MagicMock()
    if str(BACKEND_DIR) not in sys.path:
        sys.path.insert(0, str(BACKEND_DIR))
    sys.modules.pop("streamd", None)
    import streamd as module

    yield module
    sys.modules.pop("streamd", None)
    sys.modules.pop("libtorrent", None)


def _make(path: Path, vcodec: str, acodec: str | None, seconds: int = 20) -> Path:
    cmd = ["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", f"testsrc2=size=640x352:rate=24:duration={seconds}"]
    if acodec:
        cmd += ["-f", "lavfi", "-i", f"sine=frequency=440:duration={seconds}", "-c:a", acodec]
    # High bitrate so the file clears streamd's 1 MiB "real file" floor.
    cmd += ["-c:v", vcodec, "-b:v", "3M", "-pix_fmt", "yuv420p", str(path)]
    subprocess.run(cmd, check=True)
    assert path.stat().st_size > 1024 * 1024
    return path


needs_ffmpeg = pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="ffmpeg not installed")


def test_conversion_args_copy_only_what_avplayer_decodes(streamd):
    assert streamd.conversion_args("h264", "aac") == ["-c:v", "copy", "-c:a", "copy"]
    assert streamd.conversion_args("hevc", "aac")[:4] == ["-c:v", "copy", "-tag:v", "hvc1"]
    xvid = streamd.conversion_args("mpeg4", "mp3")
    assert "libx264" in xvid and "aac" in xvid
    assert streamd.conversion_args("h264", "ac3")[:2] == ["-c:v", "copy"]
    assert "aac" in streamd.conversion_args("h264", "ac3")
    assert streamd.conversion_args("h264", None)[-1] == "-an"


def test_plays_as_is_needs_bmff_and_supported_codecs(streamd):
    assert streamd.plays_as_is(Path("a.mp4"), ("h264", "aac"))
    assert streamd.plays_as_is(Path("a.mp4"), ("h264", None))
    assert not streamd.plays_as_is(Path("a.mp4"), ("h264", "ac3"))
    assert not streamd.plays_as_is(Path("a.mp4"), ("mpeg4", "aac"))
    assert not streamd.plays_as_is(Path("a.mkv"), ("h264", "aac"))


@needs_ffmpeg
def test_xvid_avi_download_becomes_ready_h264_aac_mp4(streamd, tmp_path):
    info_hash = "a" * 40
    root = streamd.ROOT / info_hash
    root.mkdir(parents=True)
    _make(root / "Movie.XviD.avi", "mpeg4", "libmp3lame")

    job = streamd.Job(info_hash, None)
    streamd.ENGINE.jobs[info_hash] = job
    assert streamd.ENGINE._adopt_existing(job)
    assert job.status == "processing"

    for thread in list(streamd.threading.enumerate()):
        if thread.name.startswith("convert-"):
            thread.join(timeout=120)
    assert job.status == "ready", job.error
    assert job.path.suffix == ".mp4"
    assert streamd.probe_codecs(job.path) == ("h264", "aac")


@needs_ffmpeg
def test_mp4_with_ac3_audio_is_converted_not_served_silent(streamd):
    info_hash = "b" * 40
    root = streamd.ROOT / info_hash
    root.mkdir(parents=True)
    _make(root / "Movie.mp4", "libx264", "ac3")

    job = streamd.Job(info_hash, None)
    streamd.ENGINE.jobs[info_hash] = job
    assert streamd.ENGINE._adopt_existing(job)
    for thread in list(streamd.threading.enumerate()):
        if thread.name.startswith("convert-"):
            thread.join(timeout=120)
    assert job.status == "ready", job.error
    assert job.path.name == "Movie.play.mp4"
    assert streamd.probe_codecs(job.path) == ("h264", "aac")


@needs_ffmpeg
def test_h264_aac_mp4_is_ready_without_conversion(streamd):
    info_hash = "c" * 40
    root = streamd.ROOT / info_hash
    root.mkdir(parents=True)
    _make(root / "Movie.mp4", "libx264", "aac")

    job = streamd.Job(info_hash, None)
    streamd.ENGINE.jobs[info_hash] = job
    assert streamd.ENGINE._adopt_existing(job)
    assert job.status == "ready"
    assert job.path.name == "Movie.mp4"


@needs_ffmpeg
def test_finished_download_leaves_the_session_and_is_not_seeded(streamd):
    info_hash = "d" * 40
    root = streamd.ROOT / info_hash
    root.mkdir(parents=True)
    movie = _make(root / "Movie.mp4", "libx264", "aac")

    handle = MagicMock()
    handle.status.return_value = MagicMock(
        has_metadata=True, is_seeding=True, progress=1.0, total_wanted=1, total_wanted_done=1,
        total_payload_upload=0,
    )
    job = streamd.Job(info_hash, None)
    job.handle = handle
    job.path = movie
    streamd.ENGINE.jobs[info_hash] = job
    streamd.ENGINE.session.remove_torrent.reset_mock()

    streamd.ENGINE._tick(job)

    streamd.ENGINE.session.remove_torrent.assert_called_once_with(handle)
    assert job.handle is None
    assert job.status == "ready"
    assert movie.is_file()


def test_session_never_unchokes_and_index_reports_bytes_uploaded(streamd):
    settings = sys.modules["libtorrent"].default_settings.return_value
    settings.__setitem__.assert_any_call("unchoke_slots_limit", 0)
    settings.__setitem__.assert_any_call("allowed_fast_set_size", 0)
    streamd.ENGINE.session.set_peer_class_filter.assert_called_once()

    info_hash = "e" * 40
    handle = MagicMock()
    handle.status.return_value = MagicMock(has_metadata=False, total_payload_upload=4096)
    job = streamd.Job(info_hash, None)
    job.handle = handle
    streamd.ENGINE.jobs[info_hash] = job

    streamd.ENGINE._tick(job)

    entry = next(s for s in streamd.ENGINE.index()["streams"] if s["id"] == info_hash)
    assert entry["uploaded"] == 4096

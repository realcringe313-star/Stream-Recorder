import importlib.util
import pathlib

spec = importlib.util.spec_from_file_location(
    "filestream_links",
    pathlib.Path(__file__).parent.parent / "scripts/telegram/filestream_links.py",
)
fs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fs)


def test_parse_telegram_link():
    assert fs.parse_telegram_link("https://t.me/c/4304551882/75") == (-1004304551882, 75)
    assert fs.parse_telegram_link("") is None
    assert fs.parse_telegram_link("https://example.com/x") is None


def test_extract_prefers_stream_label_and_workers():
    texts = ["Download: https://example.com/file.mp4",
             ("▶ Stream", "https://muslim-lantern-stream.isthatdxture.workers.dev/watch/abc")]
    assert fs.extract_stream_url(texts).endswith("/watch/abc")
    assert fs.extract_stream_url(
        ["Stream: https://muslim-lantern-stream.isthatdxture.workers.dev/s/1"]
    ).endswith("/s/1")


def test_extract_ignores_tme_and_empty():
    assert fs.extract_stream_url(["https://t.me/c/4304551882/75"]) is None
    assert fs.extract_stream_url([]) is None
    assert fs.extract_stream_url([None, ""]) is None


def test_todo_idempotent_and_mapping():
    recs = [
        {"video_id": "a", "telegram_link": "https://t.me/c/4304551882/44"},
        {"video_id": "b", "telegram_link": "https://t.me/c/4304551882/45",
         "filestream_url": "https://x.workers.dev/b"},
        {"video_id": "c", "telegram_link": ""},
    ]
    assert [r["video_id"] for r in fs.todo_recordings(recs)] == ["a"]
    assert [r["video_id"] for r in fs.todo_recordings(recs, "b")] == []
    assert [r["video_id"] for r in fs.todo_recordings(recs, "a")] == ["a"]


class FakeResp:
    def __init__(self, status):
        self.status = status

    def read(self, n=-1):
        return b"x" * 16

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


def test_verify_range_requires_206():
    assert fs.verify_range("https://x/s", opener=lambda req, timeout: FakeResp(206))
    assert not fs.verify_range("https://x/s", opener=lambda req, timeout: FakeResp(200))

    def boom(req, timeout):
        raise OSError("down")

    assert not fs.verify_range("https://x/s", opener=boom)

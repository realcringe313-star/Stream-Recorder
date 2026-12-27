import hashlib, importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location(
    "filestream_links",
    pathlib.Path(__file__).parent.parent / "scripts/telegram/filestream_links.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
# hash formula exact
exp = hashlib.md5("a.mp4407video/mp412345".encode()).hexdigest()[:6]
assert m.filestream_hash("a.mp4", 407, "video/mp4", 12345) == exp
assert m.build_stream_url(77, "18122f") == \
    "https://muslim-lantern-stream.isthatdxture.workers.dev/stream/77?hash=18122f"
assert m.parse_telegram_link("https://t.me/c/4304551882/75") == (-1004304551882, 75)
assert m.decode_media_id("") is None and m.decode_media_id("not-a-file-id") is None
class Media: file_name="x.mp4"; file_size=10; mime_type="video/mp4"; file_id=""; file_unique_id="u"
class Msg: document=Media(); video=None; audio=None
meta=m.media_metadata(Msg()); assert meta["file_name"]=="x.mp4" and meta["media_id"] is None
recs=[{"video_id":"a","telegram_link":"https://t.me/c/4304551882/75"},
      {"video_id":"b","telegram_link":"https://t.me/c/4304551882/74","filestream_url":"u"}]
assert [r["video_id"] for r in m.todo_recordings(recs)]==["a"]
print("filestream-links-test PASS")

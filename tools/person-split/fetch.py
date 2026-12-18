"""Downloads samples.json's photos from Wikimedia Commons into samples/ (1600 px wide)."""
import json, pathlib, sys, time, urllib.parse, urllib.request
here = pathlib.Path(__file__).parent
(here / "samples").mkdir(exist_ok=True)
for s in json.loads((here / "samples.json").read_text()):
    out = here / "samples" / s["file"]
    if out.exists() and out.stat().st_size > 10000:
        continue
    url = "https://commons.wikimedia.org/wiki/Special:FilePath/" + urllib.parse.quote(s["commons"]) + "?width=1600"
    for attempt in range(5):
        try:
            data = urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "person-split-spike/0.1"})).read()
            out.write_bytes(data); print("got", s["file"], len(data)); break
        except Exception as e:
            print("retry", s["file"], e, file=sys.stderr); time.sleep(10 * (attempt + 1))
    time.sleep(4)

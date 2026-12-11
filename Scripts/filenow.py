"""ファイルなう (https://d.kuku.lu/) 非同期アップロードクライアント。

The IPA workflow puts each built IPA here and shows the link on the run:
    python3 Scripts/filenow.py YTPRO_x.ipa   # prints https://d.kuku.lu/...

使い方:
    async with FileNow() as fn:
        url = await fn.upload("a.png")                      # パス
        url = await fn.upload_bytes(data, "a.png")         # bytes (discord attachment.read() など)
        url = await fn.upload_many([("a.png", b1), ("b.txt", b2)])  # まとめページURL
"""
from __future__ import annotations

import mimetypes
import re
import secrets
import time
from pathlib import Path

import aiohttp

BASE = "https://d.kuku.lu"
UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/155.0.0.0 Safari/537.36")


class FileNowError(Exception):
    pass


class FileNow:
    def __init__(self, session: aiohttp.ClientSession | None = None):
        self._own = session is None
        self._session = session
        self.uuid: str | None = None
        self.csrf: str | None = None

    async def __aenter__(self):
        return self

    async def __aexit__(self, *exc):
        await self.close()

    async def close(self):
        if self._own and self._session:
            await self._session.close()
            self._session = None

    async def _init(self):
        if self._session is None:
            self._session = aiohttp.ClientSession(
                headers={"User-Agent": UA, "Referer": BASE + "/"},
                cookie_jar=aiohttp.CookieJar(),
            )
        # uuid/csrf はアップロード毎に取り直す (トークン期限切れ対策)
        self.uuid = secrets.token_hex(16)
        q = f"uuid={self.uuid}&iframe=1&t={int(time.time())}"
        async with self._session.get(f"{BASE}/upload.php?{q}") as r:
            r.raise_for_status()
        async with self._session.get(f"{BASE}/filenow_upload-s3.js.php?{q}") as r:
            js = await r.text()
        m = re.search(r"csrf_token_check=([0-9a-f]+)", js)
        if not m:
            raise FileNowError("csrf token not found")
        self.csrf = m.group(1)

    async def _post_json(self, url: str, data: dict) -> dict:
        async with self._session.post(url, data=data) as r:
            r.raise_for_status()
            return await r.json(content_type=None)

    async def _upload_one(self, data: bytes, filename: str) -> tuple[str, str]:
        import json
        res = await self._post_json(
            f"{BASE}/_server.php?csrf_token_check={self.csrf}",
            {"action": "getUploadURL",
             "upload_files": json.dumps({"0": {"filename": filename, "size": len(data)}})},
        )
        if res.get("result") != "OK" or not res.get("servers"):
            raise FileNowError(f"getUploadURL failed: {res}")
        srv = res["servers"]["0"] if isinstance(res["servers"], dict) else res["servers"][0]
        ctype = mimetypes.guess_type(filename)[0] or "application/octet-stream"

        if srv["method"] == "put":
            async with self._session.put(srv["url"], data=data) as r:
                if r.status >= 300:
                    raise FileNowError(f"PUT failed: {r.status} {await r.text()}")
            reg = await self._post_json(f"{BASE}/_server.php", {
                "action": "registerFileByUser", "csrf_token_check": self.csrf,
                "uuid": self.uuid, "file_key": srv["file_key"], "thumimg": "",
            })
            if reg.get("result") != "OK":
                raise FileNowError(f"register failed: {reg}")
            return reg["url"], reg["hash"]

        fd = aiohttp.FormData()
        fd.add_field("ajax", "1")
        fd.add_field("uuid", self.uuid)
        fd.add_field("country", "JP")
        fd.add_field("file_1", data, filename=filename, content_type=ctype)
        fd.add_field("file_1_name", filename)
        fd.add_field("file_1_type", ctype)
        fd.add_field("filecnt", "1")
        async with self._session.post(srv["url"], data=fd) as r:
            text = (await r.text()).strip()
        if not text.startswith("OK:"):
            raise FileNowError(f"upload failed: {text[:200]}")
        url = text[3:]
        return url, url.replace(BASE + "/", "")

    async def upload_bytes(self, data: bytes, filename: str) -> str:
        await self._init()
        return (await self._upload_one(data, filename))[0]

    async def upload(self, path: str | Path) -> str:
        p = Path(path)
        return await self.upload_bytes(p.read_bytes(), p.name)

    async def upload_many(self, files: list[tuple[str, bytes]]) -> str:
        """複数ファイルをまとめたリストページのURLを返す。"""
        if len(files) == 1:
            return await self.upload_bytes(files[0][1], files[0][0])
        await self._init()
        hashes = [(await self._upload_one(d, n))[1] for n, d in files]
        async with self._session.post(f"{BASE}/list.php", data={
            "action": "reglist", "csrf_token_check": self.csrf, "ajax": "1",
            "uuid": self.uuid, "link_hash": ",".join(hashes),
        }) as r:
            import json
            res = json.loads(await r.text())
        if res.get("result") != "OK" or not res.get("url"):
            raise FileNowError(f"reglist failed: {res}")
        return res["url"]


if __name__ == "__main__":
    import asyncio
    import sys

    async def main():
        async with FileNow() as fn:
            if len(sys.argv) > 2:
                print(await fn.upload_many([(Path(a).name, Path(a).read_bytes()) for a in sys.argv[1:]]))
            else:
                print(await fn.upload(sys.argv[1]))

    asyncio.run(main())

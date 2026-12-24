# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
"""Restore verified Windows x64 tools in a fresh checkout. Never access the signing folder."""
import hashlib
import io
from pathlib import Path
from urllib.request import urlopen
from zipfile import ZipFile

root = Path(__file__).resolve().parent
runtime = root / "runtime"
archive_name = "Skydive-zh-Hans-123-EmbeddedVPN-unsigned.ipa"
digest = "1e0c75790bac5d509ae602b10ec907178ab894fadde705801c4757e5539f5d65"


def fetch(url, expected):
    if not url.startswith(("https://www.python.org/", "https://files.pythonhosted.org/",
                           "https://github.com/indygreg/", "https://github.com/f1owerain/")):
        raise ValueError("Unexpected URL")
    with urlopen(url, timeout=100) as response:
        if not response.geturl().startswith("https://"):
            raise ValueError("Expected HTTPS")
        data = response.read(140 << 20)
    if hashlib.sha256(data).hexdigest() != expected:
        raise ValueError("Download checksum mismatch")
    return data


def assemble():
    if runtime.exists() or (root / archive_name).exists():
        raise SystemExit("请在不含 runtime 及 IPA 的新目录中执行，已有文件不会被覆盖。")
    runtime.mkdir()
    for line in (root / "DEPENDENCIES.txt").read_text().splitlines():
        sha, link = line.split()
        file = link.rsplit("/", 1)[-1]
        data = fetch(link, sha)
        if file.startswith("pip-"):
            (runtime / file).write_bytes(data)
            continue
        with ZipFile(io.BytesIO(data)) as package:
            if file.startswith("apple-codesign-"):
                for name in ("COPYING", "rcodesign.exe"):
                    target = root / "COPYING.txt" if name == "COPYING" else runtime / name
                    target.write_bytes(package.read(file[:-4] + "/" + name))
                continue
            for item in package.infolist():
                name = Path(item.filename)
                if name.is_absolute() or name.drive or ".." in name.parts:
                    raise ValueError("Unsafe archive entry")
            package.extractall(runtime)
    (runtime / "python314._pth").write_bytes(b"python314.zip\n.\n..\n")
    with (root / archive_name).open("xb") as out:
        out.write(fetch("https://github.com/f1owerain/iPhone-skydive/releases/download/v0.30.0-123/" + archive_name, digest))
    print("Windows 运行库、签名工具和未签名 IPA 已校验。请阅读 README.md。")


if __name__ == "__main__":
    assemble()

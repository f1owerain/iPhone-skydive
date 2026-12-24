# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
"""Install the optional USB helper into the local user's directory, never globally."""
from pathlib import Path
import hashlib
import os
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
LOCK = "c50623b1946f4624271aefc45d0c117a71ed70d5f01e38919c0c993d85bd6df1"
PIP = "fd7f4dfa8190e014013b9f08f3e973f4e4c26ffd179a204895533a7254813a70"
DIRECTORY = Path(os.environ["LOCALAPPDATA"]) / "SkydiveSigning"
TOOLS = DIRECTORY / ("usb-" + LOCK[:10])


def install():
    if (TOOLS / "pymobiledevice3" / "__main__.py").exists():
        print("USB 工具已就绪。")
        return
    pip = HERE / "runtime" / "pip-26.2.2-py3-none-any.whl"
    lock = HERE / "usb-lock.txt"
    if any(hashlib.sha256(p.read_bytes()).hexdigest() != expected for p, expected in [(pip,PIP),(lock,LOCK)]):
        raise SystemExit("USB 依赖校验未通过，请重新解压本版工具包。")
    DIRECTORY.mkdir(exist_ok=True,parents=True)
    offline = HERE / "usb-wheels"
    src = ["--no-index", "--find-links", str(offline)] if offline.is_dir() else ["--index-url", "https://pypi.org/simple"]
    with tempfile.TemporaryDirectory(dir=DIRECTORY) as d:
        target = Path(d) / "target"
        code = 'import runpy,sys;sys.path.insert(0,sys.argv.pop(1));runpy.run_module("pip",run_name="__main__")'
        cmd = [sys.executable, "-X", "utf8", "-B", "-c", code, str(pip), "--isolated",
               "--disable-pip-version-check", "--no-cache-dir", "install",
               "--no-compile", "--only-binary=:all:", "--require-hashes", "--no-deps",
               "--ignore-installed", "--target", str(target), "-r", str(lock), *src]
        if subprocess.call(cmd, cwd=d) != 0:
            raise SystemExit("USB 依赖安装失败，请检查网络后重试。不会修改已签名的 IPA。")
        target.rename(TOOLS)
    print("USB 安装工具准备完成。")


if __name__ == "__main__":
    install()

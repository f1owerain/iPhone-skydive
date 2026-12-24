# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
"""Optional USB installation. Run only by hand after local development signing."""
from pathlib import Path
import subprocess
import hashlib
import json
import os
import re
import sys
import zipfile
import plistlib

BASE = Path(os.environ["LOCALAPPDATA"]) / "SkydiveSigning"


def check(v, reason):
    if not v:
        raise SystemExit(reason)


def verified():
    summary = BASE / "signed-123.txt"
    check(summary.exists(), "请先完成第二步本机签名。")
    name, saved = summary.read_text(encoding="utf-8").splitlines()
    check(re.fullmatch(r"Skydive-123-Development-\d{8}-\d{6}\.ipa", name), "包名错误。")
    path = BASE / name
    check(path.exists() and hashlib.sha256(path.read_bytes()).hexdigest() == saved,
          "签名包不存在或已修改。请重新签名。")
    with zipfile.ZipFile(path) as package:
        ids = []
        for item in package.namelist():
            if item.endswith("/embedded.mobileprovision"):
                buf = package.read(item)
                start = buf.find(b"<?xml")
                end = buf.find(b"</plist>", start)
                check(0 < start < end, "描述文件格式异常。")
                p = plistlib.loads(buf[start:end+8])
                ids.append({v.lower() for v in p["ProvisionedDevices"]})
        check(len(ids) == 3, "请确认 IPA 包含两个扩展。")
    return path, set.intersection(*ids)


def install(run=subprocess.run):
    path, allowed = verified()
    tool = [sys.executable, "-X", "utf8", "-B", str(Path(__file__).resolve()), "--mobile"]
    env = dict(os.environ, NO_COLOR="1", PYTHONUTF8="1")
    r = run([*tool, "usbmux", "list", "--usb", "--simple"], env=env, capture_output=True, timeout=30)
    check(r.returncode == 0, "无法访问 USB。请安装 Apple Devices、解锁 iPhone 并信任这台电脑。")
    devices = json.loads(r.stdout)
    check(isinstance(devices, list) and len(devices) == 1, "请只用 USB 连接要安装的那台 iPhone。")
    identifier = devices[0]
    check(isinstance(identifier, str) and re.fullmatch(r"[a-fA-F0-9-]{20,48}", identifier)
          and identifier.lower() in allowed, "这台设备不在三份描述文件的共同授权列表内。")
    print("当前设备在三份授权列表中。将安装", path.name)
    check(input("确认在已连接的 iPhone 安装或更新 Skydive 请键入 YES  ").strip() == "YES", "已取消。")
    r = run([*tool, "apps", "install", "--developer", "--udid", identifier, str(path)], env=env, timeout=240)
    check(r.returncode == 0, "未完成。请检查开发者模式、Apple 证书、设备和网络扩展授权。")
    print("安装命令已返回成功。请在 iPhone 打开应用，继续进行 VPN 与配对验证。")


if __name__ == "__main__":
    if sys.argv[1:2] == ["--mobile"]:
        import site, runpy
        from setup_usb import TOOLS
        site.addsitedir(str(TOOLS))
        sys.argv = ["pymobiledevice3", *sys.argv[2:]]
        runpy.run_module("pymobiledevice3", run_name="__main__")
        sys.exit(0)
    try:
        install()
    except (ValueError, KeyError, OSError, subprocess.TimeoutExpired, zipfile.BadZipFile):
        raise SystemExit("无法完成设备或安装包检查，请确认驱动和签名包完整。")

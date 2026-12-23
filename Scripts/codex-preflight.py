#!/usr/bin/env python3
"""Read-only cloud readiness check. Never dispatches a build or contacts GitHub."""
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys

root = Path(__file__).resolve().parents[1]
subprocess.run([sys.executable, str(root / "Scripts" / "check-shadowrocket.py")], check=True, cwd=root)
print(f"系统 {platform.system()}，架构 {platform.machine()}")
if platform.system() != "Darwin":
    print("此环境可检查源码。生成 iOS 27 真机 IPA 需要安装 Xcode 27 的 Apple 芯片 Mac。")
    sys.exit(0)
if platform.machine() != "arm64" or not shutil.which("xcodebuild"):
    print("未检测到原生 arm64 和可用的 xcodebuild，请检查 Mac 与 Xcode 配置。")
    sys.exit(0)
result = subprocess.run(["xcodebuild", "-version"], capture_output=True, text=True)
print((result.stdout or result.stderr).strip())
if result.returncode or not re.match(r"Xcode 27(?:[.\s]|$)", result.stdout):
    print("请选用 Xcode 27。")
    sys.exit(0)
sdk = subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-version"], capture_output=True, text=True)
if sdk.returncode or not sdk.stdout.strip().startswith("27."):
    print("当前环境缺少可用的 iOS 27 真机 SDK。")
    sys.exit(0)
missing = [tool for tool in ("git", "python3", "xcodegen", "rg", "rustup", "cargo") if not shutil.which(tool)]
if missing:
    print("还需要安装 " + ", ".join(missing))
else:
    print("已检测到编译工具。可在仓库根目录运行 bash Scripts/build-macos.sh。此检查不会自动编译。")

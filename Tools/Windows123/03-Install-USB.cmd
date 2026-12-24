@echo off
chcp 65001 >nul
setlocal
cd /d "%~dp0"
echo 需要 Apple Devices 驱动及 USB 数据线。只有一台手机连接且授权匹配才可安装。
echo 首次会从 PyPI 下载约 75 MB 并校验安装工具，保存在本机个人目录中。已有 usb-wheels 目录时可离线准备。
echo 签名包只通过 USB 交给手机。若已安装，直接关闭窗口即可。
choice /C YN /N /M "继续准备 USB 安装工具？[Y/N] "
if errorlevel 2 goto end
"runtime\python.exe" -X utf8 -B setup_usb.py
if errorlevel 1 goto failed
"runtime\python.exe" -X utf8 -B install_usb.py
if errorlevel 1 goto failed
goto end
:failed
echo 未能完成安装。本机的签名文件将保留。
:end
pause

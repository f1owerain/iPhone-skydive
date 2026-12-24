@echo off
chcp 65001 >nul
setlocal
cd /d "%~dp0"
"runtime\python.exe" -X utf8 -B skydive_sign.py folder
pause

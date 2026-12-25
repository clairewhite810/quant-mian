@echo off
chcp 65001 >nul
cd /d "%~dp0\.."
echo 正在启动量化智能实盘交易系统 Web 终端本地服务（端口 8765）...
start "" python web\server.py
timeout /t 2 /nobreak >nul
start "" "http://localhost:8765/index.html"

@echo off
chcp 65001 >nul
cd /d "%~dp0\.."
echo 正在启动量化实盘模拟持续守护进程（统一北京时间：盘前15分钟准备 + A股/港股 + 美股冬令时夜盘）...
python scripts\live_sim_audit.py --daemon --interval 15
pause

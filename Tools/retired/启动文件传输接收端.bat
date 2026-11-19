@echo off
chcp 65001 >nul
cd /d "%~dp0"

REM ===== 配置区（按需修改）=====
REM 配对码必须与 Mac 侧启动 mwbmac 时用的完全一致
set KEY=sX6+rG6?kP6,bM5-
REM 接收目录，默认 桌面\MWB-Received；想改就填绝对路径，例如 D:\Inbox
set SAVE=
REM 端口，Mac 侧 MWB_FILE_PORT 要一致
set PORT=15110
REM ============================

echo.
echo   MWB 跨屏文件传输 - Windows 接收端
echo   ---------------------------------
echo   保存位置: %SAVE:~0,0%%SAVE%^(空=桌面\MWB-Received^)
echo   端口: %PORT%
echo.

if "%SAVE%"=="" (
    python mwb_file_agent.py --port %PORT% --key "%KEY%" --reveal
) else (
    python mwb_file_agent.py --port %PORT% --dir "%SAVE%" --key "%KEY%" --reveal
)

echo.
echo 接收端已停止。
pause

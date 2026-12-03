@echo off
setlocal
cd /d "%~dp0"
title DeskView HEVC 30fps
echo ================================================
echo   DeskView Desktop Stream (HEVC 30fps)
echo   Phone: http://%COMPUTERNAME%:8088/stream
echo   Keep this window open. Close it to stop.
echo ================================================
echo.
set "PY=python"
if exist "%LOCALAPPDATA%\Programs\Python\Python315\python.exe" set "PY=%LOCALAPPDATA%\Programs\Python\Python315\python.exe"
"%PY%" -X utf8 "%~dp0deskserver2.py" --port 8088 --fps 30 --bitrate 8M --encoder hevc
echo.
echo [server exited] press any key
pause

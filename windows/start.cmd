@echo off
rem Prepares what jjabkydive needs and starts it. Double-click me.
chcp 65001 >nul
cd /d "%~dp0.."
where uv >nul 2>nul || (echo uv가 없어. PowerShell에서 이걸 실행해줘: irm https://astral.sh/uv/install.ps1 ^| iex & pause & exit /b 1)
uv sync --project agent --frozen --quiet || (echo 준비하지 못했어. 위 오류를 확인해줘. & pause & exit /b 1)
start "" agent\.venv\Scripts\pythonw.exe windows\app.py

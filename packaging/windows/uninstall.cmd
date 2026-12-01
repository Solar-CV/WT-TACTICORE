@echo off
chcp 936 >nul
rem TACTICORE v2.3b - uninstall
rem 双击还原；游戏不在默认位置就把游戏文件夹拖到本文件上
set "ROOT=%~1"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0uninstall.ps1" -Root "%ROOT%"
exit /b %ERRORLEVEL%

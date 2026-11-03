@echo off
title Prazo Certo - ERP
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0server.ps1" -Abrir "prazo-certo/"
pause

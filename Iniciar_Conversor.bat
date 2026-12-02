@echo off
setlocal
set "APP_URL=http://127.0.0.1:8765/"
start "" /min powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0Servidor_Local.ps1"
for /L %%I in (1,1,30) do (
  powershell.exe -NoProfile -Command "try { (Invoke-WebRequest -UseBasicParsing '%APP_URL%health' -TimeoutSec 1).StatusCode -eq 200 } catch { $false }" 2>nul | findstr /i "True" >nul
  if not errorlevel 1 goto open
  timeout /t 1 /nobreak >nul
)
echo Nao foi possivel iniciar o conversor local. Feche outra copia e tente novamente.
pause
exit /b 1
:open
start "" "%APP_URL%"
endlocal

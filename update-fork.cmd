@echo off
rem Update the nx2apple fork to the latest upstream without losing local improvements.
rem Local improvements live in patches/ (see patches/series); bump moves the upstream pin
rem and re-applies the whole series on top of the new upstream commit.
setlocal
cd /d "%~dp0"
python tools\engine.py bump --to main
if errorlevel 1 goto :failed
python tools\engine.py sync
if errorlevel 1 goto :failed
python tools\engine.py check
if errorlevel 1 goto :failed
echo.
echo Done. Engine is synced to the new upstream pin with the fork patches applied.
exit /b 0
:failed
echo.
echo Update failed. See the messages above (a patch conflict can be resolved in the worktree mentioned by engine.py).
exit /b 1

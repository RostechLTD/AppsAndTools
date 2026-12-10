@echo off
rem SimpleOSD sample. Runs once as SYSTEM at the end of Windows setup, before the first sign-in.
rem Delete this file from \SimpleOSD on the USB if you don't need it.
echo SimpleOSD setup complete %date% %time% >> %SystemRoot%\Logs\SimpleOSD\setupcomplete.log
exit /b 0

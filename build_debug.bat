@echo off
REM 本地音乐播放器 - 调试版 APK 构建脚本
REM 用法：先按说明处理 360 安全卫士（临时退出防护，或把相关进程/目录加入白名单），
REM       然后双击本文件即可构建。产物在 build\app\outputs\flutter-apk\app-debug.apk
setlocal
set FLUTTER_ROOT=F:\flutter
set FLUTTER_SUPPRESS_ANALYTICS=true
F:\flutter\bin\cache\dart-sdk\bin\dart.exe ^
  --packages=F:\flutter\packages\flutter_tools\.dart_tool\package_config.json ^
  F:\flutter\bin\cache\flutter_tools.snapshot build apk --debug
echo.
echo 退出码=%errorlevel%
if %errorlevel%==0 (
  echo 构建成功！APK 位于 build\app\outputs\flutter-apk\app-debug.apk
) else (
  echo 构建失败，请检查上方日志。
)
pause
endlocal

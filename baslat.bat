@echo off
chcp 65001 >nul
title RP Tahmin - TikTok Repost Tahmin Oyunu
echo ==========================================================
echo   RP TAHMIN - TikTok Repost Tahmin Oyunu Baslatiliyor...
echo ==========================================================
echo.
start "" "http://localhost:3000"
dart run server.dart
pause


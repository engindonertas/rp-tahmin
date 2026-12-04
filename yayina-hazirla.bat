@echo off
chcp 65001 >nul
title RP Tahmin - Yayin Surumu Olusturucu
echo ==========================================================
echo   RP TAHMIN - Statik Yayin Paketi (dist/) Olusturuluyor
echo ==========================================================
echo.
dart run tool/build_static.dart
if %errorlevel% neq 0 (
    echo.
    echo [Bilgi] Secili arkadas sayisi yetersizse tum repostu olanlarla deneniyor...
    dart run tool/build_static.dart --all
)
echo.
echo Olusturulan "dist" klasorunu Netlify Drop, Vercel, Cloudflare Pages
echo veya GitHub Pages uzerine yukleyerek arkadaslarinizla paylasabilirsiniz.
echo.
pause

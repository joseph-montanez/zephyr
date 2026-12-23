$PSScriptDir = "C:\dev\zephyr\Engine\EngineAsBuilt"
$buildScript = "$env:TEMP\zephyr-app-build-$PID.cmd"
Set-Content -Path $buildScript -Encoding ASCII -Value @(
    "@echo off",
    "cd /d `"$PSScriptDir`"",
    "call `"C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvarsall.bat`" arm64 >nul 2>&1",
    "set SDL3_INCLUDE=C:/dev/SDL3/include",
    "set SDL3_LIB=C:/dev/SDL3/lib",
    "set SDL3_IMAGE_INCLUDE=C:/dev/SDL3/include",
    "set SDL3_IMAGE_LIB=C:/dev/SDL3/lib",
    "set SDL3_TTF_INCLUDE=C:/dev/SDL3/include",
    "set SDL3_TTF_LIB=C:/dev/SDL3/lib",
    "set DXFRW_INCLUDE=C:/dev/libdxfrw/src",
    "set DXFRW_LIB=C:/dev/libdxfrw/build/Release",
    "set DWG_INCLUDE=C:/dev/libredwg/include",
    "set DWG_LIB=C:/dev/libredwg/build",
    "set ZLIB_NG_INCLUDE=C:/dev/zlib-ng/include",
    "set ZLIB_NG_LIB=C:/dev/zlib-ng/lib",
    "set ICONV_INCLUDE=C:/dev/vcpkg/installed/arm64-windows/include",
    "set ICONV_LIB=C:/dev/vcpkg/installed/arm64-windows/lib",
    "swift build"
)
Write-Host "build wrapper: $buildScript"
cmd.exe /c "`"$buildScript`""
Write-Host "LASTEXITCODE=$LASTEXITCODE"
Remove-Item -Path $buildScript -Force -ErrorAction SilentlyContinue

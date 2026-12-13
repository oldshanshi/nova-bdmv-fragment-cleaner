# =====================================================================
#  nova-bdmv-cleaner  ·  build script (Windows / PowerShell 5+)
#
#  No Gradle needed: aapt2 + javac + d8 + zipalign + apksigner, straight
#  from the Android SDK build-tools.  Everything lands in dist\.
#
#  Usage:
#    .\build.ps1                       # auto detect the SDK
#    .\build.ps1 -SdkDir C:\Android\Sdk
#    .\build.ps1 -OutDir D:\release
# =====================================================================
param(
    [string]$SdkDir = "",
    [string]$OutDir = ""
)

$ErrorActionPreference = "Stop"

$Root      = Split-Path -Parent $MyInvocation.MyCommand.Path
$AppDir    = Join-Path $Root "app\src\main"
$BuildDir  = Join-Path $Root "build"
$DistDir   = if ($OutDir) { $OutDir } else { Join-Path $Root "dist" }
$ResDir    = Join-Path $AppDir "res"
$AssetsDir = Join-Path $AppDir "assets"
$JavaDir   = Join-Path $AppDir "java"
$Manifest  = Join-Path $AppDir "AndroidManifest.xml"
$Keystore  = Join-Path $Root "keystore\nova-bdmv-cleaner.jks"

$VersionName = "1.1.1"
$VersionCode = 111
$MinSdk      = 23
$TargetSdk   = 34
$KeyAlias    = "nova-bdmv-cleaner"
$StorePass   = "novabdmvcleaner"

function Step($msg) { Write-Host ""; Write-Host "== $msg" -ForegroundColor Cyan }

function Invoke-Tool($exe, [string[]]$arguments) {
    & $exe @arguments
    if ($LASTEXITCODE -ne 0) {
        throw "command failed ($LASTEXITCODE): $exe $($arguments -join ' ')"
    }
}

# ---------------------------------------------------------------- toolchain
if (-not $SdkDir) {
    $candidates = @(
        $env:ANDROID_SDK_ROOT,
        $env:ANDROID_HOME,
        (Join-Path $env:LOCALAPPDATA "Android\Sdk"),
        "C:\Program Files (x86)\Android\android-sdk",
        "C:\Program Files\Android\android-sdk",
        "C:\Android\Sdk"
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path (Join-Path $c "build-tools"))) { $SdkDir = $c; break }
    }
}
if (-not $SdkDir) {
    throw "Android SDK not found. Install the SDK command line tools, or pass -SdkDir <path>."
}

$BuildTools = Get-ChildItem (Join-Path $SdkDir "build-tools") -Directory |
    Where-Object { $_.Name -match '^\d+(\.\d+)+$' } |
    Sort-Object { [version]$_.Name } -Descending |
    Select-Object -First 1
if (-not $BuildTools) { throw "no build-tools found in $SdkDir\build-tools" }

$Platforms = Get-ChildItem (Join-Path $SdkDir "platforms") -Directory |
    Where-Object { $_.Name -match '^android-\d+$' -and (Test-Path (Join-Path $_.FullName "android.jar")) }
$Platform = $Platforms | Where-Object { $_.Name -eq "android-$TargetSdk" } | Select-Object -First 1
if (-not $Platform) {
    $Platform = $Platforms | Sort-Object { [int]($_.Name -replace 'android-', '') } -Descending | Select-Object -First 1
}
if (-not $Platform) { throw "no platform (android.jar) found in $SdkDir\platforms" }

$AndroidJar = Join-Path $Platform.FullName "android.jar"
$Aapt2      = Join-Path $BuildTools.FullName "aapt2.exe"
$D8         = Join-Path $BuildTools.FullName "d8.bat"
$ZipAlign   = Join-Path $BuildTools.FullName "zipalign.exe"
$ApkSigner  = Join-Path $BuildTools.FullName "apksigner.bat"

$JdkBin = if ($env:JAVA_HOME) { Join-Path $env:JAVA_HOME "bin" } else { "" }
$Javac  = if ($JdkBin -and (Test-Path (Join-Path $JdkBin "javac.exe"))) { Join-Path $JdkBin "javac.exe" } else { "javac" }
$Jar    = if ($JdkBin -and (Test-Path (Join-Path $JdkBin "jar.exe"))) { Join-Path $JdkBin "jar.exe" } else { "jar" }
$Keytool = if ($JdkBin -and (Test-Path (Join-Path $JdkBin "keytool.exe"))) { Join-Path $JdkBin "keytool.exe" } else { "keytool" }

Write-Host "SDK        : $SdkDir"
Write-Host "build-tools: $($BuildTools.Name)"
Write-Host "platform   : $($Platform.Name)"
Write-Host "java       : $Javac"

# ------------------------------------------------------------------- clean
Step "clean"
if (Test-Path $BuildDir) { Remove-Item -Recurse -Force $BuildDir }
New-Item -ItemType Directory -Force -Path $BuildDir, $DistDir | Out-Null

Step "aapt2 compile"
Invoke-Tool $Aapt2 @("compile", "--dir", $ResDir, "-o", (Join-Path $BuildDir "res.zip"))

Step "aapt2 link"
$Unsigned = Join-Path $BuildDir "app-unsigned.apk"
$GenDir   = Join-Path $BuildDir "gen"
New-Item -ItemType Directory -Force -Path $GenDir | Out-Null
Invoke-Tool $Aapt2 @(
    "link", "-o", $Unsigned,
    "-I", $AndroidJar,
    "--manifest", $Manifest,
    "-A", $AssetsDir,
    "-R", (Join-Path $BuildDir "res.zip"),
    "--java", $GenDir,
    "--min-sdk-version", "$MinSdk",
    "--target-sdk-version", "$TargetSdk",
    "--version-code", "$VersionCode",
    "--version-name", $VersionName,
    "--auto-add-overlay"
)

Step "javac"
$Classes = Join-Path $BuildDir "classes"
New-Item -ItemType Directory -Force -Path $Classes | Out-Null
$Sources = @(Get-ChildItem $JavaDir -Recurse -Filter *.java | ForEach-Object { $_.FullName })
$Sources += @(Get-ChildItem $GenDir -Recurse -Filter *.java | ForEach-Object { $_.FullName })
Invoke-Tool $Javac (@(
    "-source", "8", "-target", "8", "-nowarn", "-encoding", "UTF-8",
    "-bootclasspath", $AndroidJar,
    "-d", $Classes
) + $Sources)

Step "d8"
$DexDir = Join-Path $BuildDir "dex"
New-Item -ItemType Directory -Force -Path $DexDir | Out-Null
$ClassFiles = @(Get-ChildItem $Classes -Recurse -Filter *.class | ForEach-Object { $_.FullName })
Invoke-Tool $D8 (@("--min-api", "$MinSdk", "--lib", $AndroidJar, "--output", $DexDir) + $ClassFiles)

Step "package classes.dex"
Push-Location $DexDir
try {
    Invoke-Tool $Jar @("uf", $Unsigned, "classes.dex")
} finally {
    Pop-Location
}

Step "zipalign"
$Aligned = Join-Path $BuildDir "app-aligned.apk"
Invoke-Tool $ZipAlign @("-p", "-f", "4", $Unsigned, $Aligned)

# ---------------------------------------------------------------- signature
Step "sign"
if (-not (Test-Path $Keystore)) {
    New-Item -ItemType Directory -Force -Path (Split-Path $Keystore) | Out-Null
    Write-Host "creating $Keystore"
    Invoke-Tool $Keytool @(
        "-genkeypair", "-keystore", $Keystore, "-alias", $KeyAlias,
        "-storepass", $StorePass, "-keypass", $StorePass,
        "-keyalg", "RSA", "-keysize", "2048", "-validity", "10950",
        "-dname", "CN=Nova BDMV Cleaner, OU=oldshanshi, O=oldshanshi, C=CN"
    )
}

$ApkName = "nova-bdmv-cleaner-v$VersionName.apk"
$FinalApk = Join-Path $DistDir $ApkName
Invoke-Tool $ApkSigner @(
    "sign",
    "--ks", $Keystore,
    "--ks-key-alias", $KeyAlias,
    "--ks-pass", "pass:$StorePass",
    "--key-pass", "pass:$StorePass",
    "--out", $FinalApk,
    $Aligned
)
Invoke-Tool $ApkSigner @("verify", "--print-certs", $FinalApk)

Step "done"
$size = [math]::Round((Get-Item $FinalApk).Length / 1KB, 1)
Write-Host "$FinalApk ($size KB)" -ForegroundColor Green

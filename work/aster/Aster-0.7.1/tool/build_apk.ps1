# Builds the Aster APK with every writable directory redirected into the
# workspace, so the build stays self-contained and never writes to the user
# profile directories.
#
# Usage:  powershell -NoProfile -ExecutionPolicy Bypass -File tool\build_apk.ps1 -Mode debug
#         powershell -NoProfile -ExecutionPolicy Bypass -File tool\build_apk.ps1 -Mode release

param(
  [ValidateSet('debug', 'release')]
  [string]$Mode = 'debug'
)

$ErrorActionPreference = 'Stop'

$project = Split-Path -Parent $PSScriptRoot            # ...\aster_rp
$tools   = Join-Path (Split-Path -Parent $project) '.tools'
$flutter = Join-Path $tools 'flutter'
$jdk     = Join-Path $tools 'jdk21\jdk-21.0.13.1+2'
$log     = Join-Path $tools "build-apk-$Mode.log"

# Resolve the Android SDK before redirecting the profile directories below.
$sdk = if ($env:ANDROID_HOME) { $env:ANDROID_HOME }
       elseif ($env:ANDROID_SDK_ROOT) { $env:ANDROID_SDK_ROOT }
       else { Join-Path $env:LOCALAPPDATA 'Android\Sdk' }
if (-not (Test-Path $sdk)) {
  throw "Android SDK not found. Set ANDROID_HOME or ANDROID_SDK_ROOT, or install the SDK to $sdk."
}

# Fresh log (Start-Transcript would interleave with flutter's own output).
if (Test-Path $log) { Remove-Item $log -Force }

$env:APPDATA              = Join-Path $tools 'appdata'
$env:LOCALAPPDATA         = Join-Path $tools 'localappdata'
$env:HOME                 = $env:APPDATA
$env:USERPROFILE          = Join-Path $tools 'javahome'
$env:PUB_CACHE            = Join-Path $tools 'pubcache'
$env:TMP                  = Join-Path $tools 'tmp'
$env:TEMP                 = $env:TMP
$env:GRADLE_USER_HOME     = Join-Path $tools 'gradle-home'
$env:JAVA_HOME            = $jdk
$env:ANDROID_HOME         = $sdk
$env:ANDROID_SDK_ROOT     = $env:ANDROID_HOME
$env:ANDROID_USER_HOME    = Join-Path $tools 'android-home'
$env:FLUTTER_SUPPRESS_ANALYTICS = 'true'
$env:FLUTTER_STORAGE_BASE_URL   = 'https://storage.flutter-io.cn'
$env:PUB_HOSTED_URL             = 'https://pub.flutter-io.cn'

foreach ($d in @($env:APPDATA, $env:LOCALAPPDATA, $env:PUB_CACHE, $env:TMP, $env:GRADLE_USER_HOME, $env:ANDROID_USER_HOME, $env:USERPROFILE)) {
  if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# Only one Gradle may run at a time; a stale daemon also fails the includeBuild
# directory check. Kill leftover JVMs only — `dart` is deliberately spared, since
# the same machine may be running the fake OpenAI server (.tools/fake-openai)
# for on-device smoke tests.
Get-Process java -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 2
$gradleDir = Join-Path $project 'android\.gradle'
if (Test-Path $gradleDir) { Remove-Item $gradleDir -Recurse -Force -ErrorAction SilentlyContinue }

$flutterBat = Join-Path $flutter 'bin\flutter.bat'

Push-Location $project
# flutter writes progress to stderr; with ErrorActionPreference=Stop that would
# abort the script on the first warning. Relax it and trust $LASTEXITCODE.
$prevEap = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
  & $flutterBat build apk "--$Mode" --no-pub 2>&1 | Tee-Object -FilePath $log
  $code = $LASTEXITCODE
} finally {
  $ErrorActionPreference = $prevEap
  Pop-Location
}

$apkDir = Join-Path $project "build\app\outputs\flutter-apk"
$apk    = Join-Path $apkDir "app-$Mode.apk"
Write-Output "EXIT=$code"
if (Test-Path $apk) {
  $f = Get-Item $apk
  Write-Output "APK=$($f.FullName)"
  Write-Output "BYTES=$($f.Length)"
  Write-Output "UTC=$($f.LastWriteTimeUtc.ToString('s'))Z"
} else {
  Write-Output "APK=MISSING"
}
exit $code

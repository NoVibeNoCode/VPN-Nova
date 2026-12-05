# Native Windows x64 release build. Requires .NET 10, Go 1.27.1, Git and Inno Setup 6.
param(
    [string]$Dotnet = "dotnet.exe",
    [string]$Go = "go.exe",
    [string]$InnoCompiler = "ISCC.exe",
    [switch]$SkipInstaller
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$version = (Get-Content (Join-Path $root "App/VERSION") -Raw).Trim()
$serviceVersion = (Get-Content (Join-Path $root "Windows/SERVICE_VERSION") -Raw).Trim()
$coreVersion = "1.14.2-nova.1"
$coreTag = "v1.14.2"
$coreCommit = "af6e64c3b69e6132ebaee0e1a3d24e93903f6709"
$vendor = Join-Path $root "vendor"
$build = Join-Path $root "build/windows"
$package = Join-Path $build "VPN Nova"
$licenses = Join-Path $package "Licenses"
$ruleSets = Join-Path $package "rule-sets"
$tests = Join-Path $package "Tests"

function Invoke-Checked($Exe, [string[]]$Arguments) {
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Exe failed with exit code $LASTEXITCODE" }
}

if ($version -notmatch '^\d+\.\d+\.\d+$') { throw "Invalid release version: $version" }
$dotnetPath = (Get-Command $Dotnet -CommandType Application | Select-Object -First 1).Source
$goPath = (Get-Command $Go -CommandType Application | Select-Object -First 1).Source
if (-not $SkipInstaller) {
    $innoPath = (Get-Command $InnoCompiler -CommandType Application | Select-Object -First 1).Source
}
$goVersion = Invoke-Checked $goPath @("version")
if ($goVersion -notmatch '\bgo1\.27\.1\b') { throw "Go 1.27.1 is required. Found: $goVersion" }

New-Item -ItemType Directory -Force -Path $vendor, $build, $licenses, $ruleSets, $tests | Out-Null
$source = Join-Path $vendor "sing-box-src"
if (-not (Test-Path (Join-Path $source ".git"))) {
    Invoke-Checked "git.exe" @("clone", "-c", "core.autocrlf=false", "--depth", "1", "--branch", $coreTag, "https://github.com/SagerNet/sing-box.git", $source)
}
if ((Invoke-Checked "git.exe" @("-C", $source, "rev-parse", "HEAD")) -ne $coreCommit) {
    throw "Expected sing-box $coreTag ($coreCommit) in $source"
}
$patch = Join-Path $vendor "sing-box-reality-mlkem.patch"
$patchText = [IO.File]::ReadAllText((Join-Path $root "App/Patches/sing-box-reality-mlkem.patch"))
[IO.File]::WriteAllText($patch, $patchText.Replace("`r`n", "`n"))
& git.exe -C $source apply --reverse --check $patch 2>$null
if ($LASTEXITCODE -ne 0) { Invoke-Checked "git.exe" @("-C", $source, "apply", $patch) }
$changedFiles = @(Invoke-Checked "git.exe" @("-C", $source, "status", "--porcelain"))
if ($changedFiles.Count -ne 1 -or $changedFiles[0] -ne " M common/tls/reality_client.go") {
    throw "Unexpected changes in $source"
}

$env:GOTOOLCHAIN = "local"
$env:GOPATH = Join-Path $vendor "gopath"
$env:GOCACHE = Join-Path $vendor "gocache"
$env:GOOS = "windows"
$env:GOARCH = "amd64"
$env:CGO_ENABLED = "0"
$env:DOTNET_CLI_TELEMETRY_OPTOUT = "1"
$env:DOTNET_GENERATE_ASPNET_CERTIFICATE = "false"
$env:DOTNET_NOLOGO = "1"
Push-Location $source
try {
    $tags = "with_gvisor,with_quic,with_dhcp,with_wireguard,with_utls,with_acme,with_clash_api"
    Invoke-Checked $goPath @("build", "-trimpath", "-tags", $tags,
        "-ldflags", "-s -w -X github.com/sagernet/sing-box/constant.Version=$coreVersion",
        "-o", (Join-Path $package "sing-box.exe"), "./cmd/sing-box")
} finally { Pop-Location }

$tags = @(
    "geosite-youtube", "geosite-google", "geosite-telegram", "geosite-openai", "geosite-anthropic",
    "geosite-instagram", "geosite-facebook", "geosite-twitter", "geosite-discord", "geosite-netflix",
    "geosite-spotify", "geosite-github", "geosite-cn", "geoip-cn", "geoip-ru"
)
foreach ($tag in $tags) {
    $ruleRepo = if ($tag.StartsWith("geoip-")) { "sing-geoip" } else { "sing-geosite" }
    Invoke-WebRequest -UseBasicParsing -TimeoutSec 45 `
        -Uri "https://raw.githubusercontent.com/SagerNet/$ruleRepo/rule-set/$tag.srs" `
        -OutFile (Join-Path $ruleSets "$tag.srs")
}

# Wrap the checked-in 256 x 256 PNG as a one-image Windows icon.
$png = [IO.File]::ReadAllBytes((Join-Path $root "Windows/Nova.App/Assets/Nova.png"))
[byte[]]$icoHeader = @(0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 1, 0, 32, 0)
[IO.File]::WriteAllBytes((Join-Path $build "Nova.ico"),
    [byte[]]($icoHeader + [BitConverter]::GetBytes([uint32]$png.Length) + @(22, 0, 0, 0) + $png))

$properties = @(
    "-p:NovaVersion=$version", "-p:NovaServiceVersion=$serviceVersion", "-p:NovaSingBoxVersion=$coreVersion",
    "-p:Version=$version", "-p:FileVersion=$version.0",
    "-p:PublishSingleFile=true", "-p:IncludeNativeLibrariesForSelfExtract=true",
    "-p:EnableCompressionInSingleFile=true", "-p:DebugType=none"
)
foreach ($project in @("Nova.App", "Nova.Service", "Nova.SelfTest")) {
    $publish = Join-Path $build "publish/$project"
    Invoke-Checked $dotnetPath (@("publish", (Join-Path $root "Windows/$project"), "-c", "Release",
        "-r", "win-x64", "--self-contained", "-o", $publish) + $properties)
    $name = if ($project -eq "Nova.App") { "Nova.exe" } else { "$project.exe" }
    $destination = if ($project -eq "Nova.SelfTest") { $tests } else { $package }
    Copy-Item (Join-Path $publish $name) $destination -Force
}
Copy-Item (Join-Path $root "Windows/Tests/*.ps1") $tests -Force
Copy-Item (Join-Path $root "Windows/Nova.App/Assets/Fonts/OFL-*.txt") $licenses -Force
Copy-Item (Join-Path $root "LICENSE") (Join-Path $licenses "VPN-Nova-GPL-3.0.txt") -Force
Copy-Item (Join-Path $source "LICENSE") (Join-Path $licenses "sing-box-GPL-3.0.txt") -Force
Set-Content (Join-Path $package "VERSION.txt") $version -Encoding ascii

$zip = Join-Path $build "VPN-Nova-$version-win-x64.zip"
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip }
Add-Type -AssemblyName System.IO.Compression.FileSystem
[IO.Compression.ZipFile]::CreateFromDirectory($package, $zip, "Optimal", $true)
$artifacts = @($zip)
if (-not $SkipInstaller) {
    Invoke-Checked $innoPath @("/O$build", "/DVersion=$version", "/DSrc=$package",
        (Join-Path $root "Windows/Installer/nova.iss"))
    $artifacts += Join-Path $build "VPN-Nova-$version-setup.exe"
}
foreach ($artifact in $artifacts) {
    $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $artifact).Hash.ToLowerInvariant()
    Set-Content "${artifact}.sha256" "$hash  $([IO.Path]::GetFileName($artifact))" -Encoding ascii
    Write-Host "$artifact ${hash}"
}

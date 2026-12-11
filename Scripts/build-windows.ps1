#requires -Version 7.4
[CmdletBinding()]
param(
    [ValidateRange(1, 32)]
    [int]$Jobs = 4,
    [switch]$VerifyCuda,
    [string]$ReuseDirectory
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-StrictMode -Version Latest

if (-not $IsWindows -or [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -ne 'X64') {
    throw 'Run this script in x64 Developer PowerShell for Visual Studio on Windows.'
}

$repo = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$build = Join-Path $repo '.build\windows'
$cache = Join-Path $build 'cache'
$work = Join-Path $build ([Guid]::NewGuid().ToString('N').Substring(0, 8))
$stage = Join-Path $work 'stage'
$dist = Join-Path $repo 'dist'
$appPath = Join-Path $repo 'Sources\Windows\App\MFCMiner.csproj'
$version = ([xml](Get-Content -LiteralPath $appPath -Raw)).Project.PropertyGroup.Version
$name = "MFC-Miner-$version-windows-x64"
$upstream = 'https://github.com/PavelMuntyan/mfcoin-2.git'
$nodeRevision = 'fe62999030d7a2316e1bbd1b63d524fa2955ba4e'
$cudaRevision = '3375c2fe488b58ddf182bae7a3a461c165049d88'
$cudaSha = '18727d311fb548b9789dbb14af0b372f86a66d07fd12ed13836daf88aa71f1f2'
$pythonRelease = '20261208'
$pythonName = "cpython-3.13.18+$pythonRelease-x86_64-pc-windows-msvc-install_only_stripped.tar.gz"
$pythonUrl = "https://github.com/astral-sh/python-build-standalone/releases/download/$pythonRelease/$($pythonName.Replace('+', '%2B'))"
$pythonSha = '6d098792842b513c60c6e96f087257553cc705b9e06e8d7a200e10021eaf1c05'
$protocUrl = 'https://github.com/protocolbuffers/protobuf/releases/download/v32.0/protoc-32.0-win64.zip'
$protocSha = '89c178e9f878cb6dd561f677688e1eb2e757cb9ac84ae30b64436bac19646996'
$target = 'x86_64-pc-windows-msvc'
$rust = "1.93.0-$target"
$sdk = '10.0.403'

function Find-Tool([string]$Tool, [string]$Hint) {
    $application = Get-Command $Tool -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $application) {
        throw "$Tool is required. $Hint"
    }
    return $application.Source
}

function Get-Digest([string]$File) {
    return (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-VerifiedDownload([string]$Url, [string]$Destination, [string]$Expected) {
    if (-not (Test-Path -LiteralPath $Destination -PathType Leaf)) {
        $download = Join-Path $work ([IO.Path]::GetFileName($Destination) + '.download')
        Invoke-WebRequest -Uri $Url -OutFile $download
        if ((Get-Digest $download) -ne $Expected) {
            throw "SHA-256 mismatch for $Url"
        }
        Move-Item -LiteralPath $download -Destination $Destination
    }
    if ((Get-Digest $Destination) -ne $Expected) {
        throw "SHA-256 mismatch for $Destination"
    }
}

$dotnet = Find-Tool 'dotnet.exe' "Install .NET SDK $sdk."
if ($env:DOTNET_ROOT) {
    $dotnetHome = Join-Path $env:DOTNET_ROOT 'dotnet.exe'
    if (Test-Path -LiteralPath $dotnetHome -PathType Leaf) { $dotnet = $dotnetHome }
}

New-Item -ItemType Directory -Force -Path $work, $cache, $dist, $stage | Out-Null
@{ sdk = @{ version = $sdk; rollForward = 'disable' } } |
    ConvertTo-Json | Set-Content -LiteralPath (Join-Path $work 'global.json') -Encoding utf8NoBOM
Push-Location -LiteralPath $work
try {
    if ((& $dotnet --version).Trim() -ne $sdk) { throw "Install .NET SDK $sdk before building." }
} finally {
    Pop-Location
}

$helpers = Join-Path $stage 'Helpers'
$resources = Join-Path $stage 'Resources'
$sessionDirectory = Join-Path $resources 'Session'
New-Item -ItemType Directory -Path $helpers, $sessionDirectory -Force | Out-Null

$node = Join-Path $helpers 'mfc-node.exe'
$cudaExe = Join-Path $helpers 'MFCCudaMiner.exe'
$nodePatch = Join-Path $repo 'ThirdParty\mfcoin-2.patch'
$cudaPatch = Join-Path $repo 'ThirdParty\mfcoin-cuda-windows.patch'

$reuse = $false
if ($ReuseDirectory) {
    $previous = 'MFC-Miner-1.10.0-preview-windows-x64'
    $previousZip = Join-Path $ReuseDirectory "$previous.zip"
    $previousReport = Join-Path $ReuseDirectory "$previous-build.txt"
    $previousZipSha = 'd7ed1a4d5f055e9a3179c6bd19346c882c6cb4670dbc972946c488cefca5f846'
    $previousReportSha = 'a2629a54a528084c8e9b44d94c3924d3bb11d92bad65218a32badd9c91afc09d'
    if ((Test-Path -LiteralPath $previousZip -PathType Leaf) -and
        (Test-Path -LiteralPath $previousReport -PathType Leaf) -and
        (Get-Digest $previousZip) -eq $previousZipSha -and
        (Get-Digest $previousReport) -eq $previousReportSha) {
        $inputs = @(
            "Target: $target"
            "MFCoin node commit: $nodeRevision"
            "CUDA source commit: $cudaRevision"
            "$(Get-Digest $nodePatch)  ThirdParty/mfcoin-2.patch"
            "$cudaSha  mining/cuda-sha256.cu (upstream)"
            "$(Get-Digest $cudaPatch)  ThirdParty/mfcoin-cuda-windows.patch"
            "$pythonSha  $pythonName"
            "$protocSha  protoc-32.0-win64.zip"
        )
        $record = Get-Content -LiteralPath $previousReport
        $reuse = @($inputs | Where-Object { $_ -cnotin $record }).Count -eq 0
    }
    if (-not $reuse) { Write-Host 'The verified reusable preview is unavailable or uses different inputs. Building native inputs.' }
}

if ($reuse) {
    $unpacked = Join-Path $work 'previous-preview'
    Expand-Archive -LiteralPath $previousZip -DestinationPath $unpacked
    Move-Item -LiteralPath (Join-Path $unpacked 'Python') -Destination (Join-Path $stage 'Python')
    Copy-Item -LiteralPath (Join-Path $unpacked 'Helpers\mfc-node.exe') -Destination $node
    Copy-Item -LiteralPath (Join-Path $unpacked 'Helpers\MFCCudaMiner.exe') -Destination $cudaExe
    $nativeRecord = @(
        "Native binaries and Python reused from $previous"
        "Reused preview ZIP SHA-256: $previousZipSha"
        "Reused build record SHA-256: $previousReportSha"
        ''
        $record
    )
    Write-Host 'Verified and reused the Windows node, CUDA helper and Python from 1.10.0-preview.'
} else {
    $git = Find-Tool 'git.exe' 'Install Git for Windows.'
    $cargo = Find-Tool 'cargo.exe' 'Install Rustup and the pinned x64 MSVC toolchain.'
    $rustc = Find-Tool 'rustc.exe' 'Install Rustup and the pinned x64 MSVC toolchain.'
    $compiler = Find-Tool 'cl.exe' 'Use x64 Developer PowerShell for Visual Studio 2022 with Desktop development with C++.'
    $linker = Find-Tool 'link.exe' 'Use x64 Developer PowerShell for Visual Studio 2022.'
    $nvcc = Find-Tool 'nvcc.exe' 'Install the CUDA Toolkit and add its bin directory to PATH.'
    $tar = Find-Tool 'tar.exe' 'Use the tar tool included in Windows.'
    if (-not $env:VCToolsVersion -or -not $env:WindowsSDKVersion) {
        throw 'Visual C++ and Windows SDK variables are missing. Use x64 Developer PowerShell for Visual Studio 2022.'
    }
    if (-not $env:LIBCLANG_PATH) {
        $env:LIBCLANG_PATH = Join-Path $env:ProgramFiles 'LLVM\bin'
    }
    $libclang = Join-Path $env:LIBCLANG_PATH 'libclang.dll'
    if (-not (Test-Path -LiteralPath $libclang -PathType Leaf)) {
        throw 'Install x64 LLVM and set LIBCLANG_PATH to the directory containing libclang.dll.'
    }

    $pythonArchive = Join-Path $cache $pythonName
    Get-VerifiedDownload $pythonUrl $pythonArchive $pythonSha
    $pythonExtraction = Join-Path $work 'python-extraction'
    New-Item -ItemType Directory -Path $pythonExtraction | Out-Null
    & $tar -xzf $pythonArchive -C $pythonExtraction
    Move-Item -LiteralPath (Join-Path $pythonExtraction 'python') -Destination (Join-Path $stage 'Python')

    $protocArchive = Join-Path $cache 'protoc-32.0-win64.zip'
    Get-VerifiedDownload $protocUrl $protocArchive $protocSha
    Expand-Archive -LiteralPath $protocArchive -DestinationPath (Join-Path $work 'protobuf')
    $env:PROTOC = Join-Path $work 'protobuf\bin\protoc.exe'

    $cudaRoot = Join-Path $work 'cuda-source'
    $cudaSource = Join-Path $cudaRoot 'mining\cuda-sha256.cu'
    & $git init --quiet $cudaRoot
    & $git -C $cudaRoot config core.autocrlf false
    New-Item -ItemType Directory -Path (Split-Path -Parent $cudaSource) | Out-Null
    $cudaUrl = "https://raw.githubusercontent.com/PavelMuntyan/mfcoin-2/$cudaRevision/mining/cuda-sha256.cu"
    Get-VerifiedDownload $cudaUrl $cudaSource $cudaSha
    & $git -C $cudaRoot apply --check $cudaPatch
    & $git -C $cudaRoot apply $cudaPatch
    $cudaArguments = @(
        '-O3', '-std=c++14', '--cudart=static',
        '-gencode', 'arch=compute_89,code=sm_89',
        '-gencode', 'arch=compute_89,code=compute_89',
        '-Xcompiler', '/MT,/Brepro,/utf-8',
        '-Xlinker', '/Brepro',
        $cudaSource, '-o', $cudaExe, 'ws2_32.lib', 'bcrypt.lib'
    )
    & $nvcc @cudaArguments

    $nodeSource = Join-Path $work 'node-source'
    & $git init --quiet $nodeSource
    & $git -C $nodeSource config core.autocrlf false
    & $git -C $nodeSource fetch --no-tags --depth=1 $upstream $nodeRevision
    & $git -C $nodeSource -c advice.detachedHead=false checkout --quiet --detach FETCH_HEAD
    if ((& $git -C $nodeSource rev-parse HEAD).Trim() -ne $nodeRevision) {
        throw 'Unexpected node source revision.'
    }
    & $git -C $nodeSource apply --check $nodePatch
    & $git -C $nodeSource apply $nodePatch

    $cargoDirectory = if ($env:CARGO_HOME) { [IO.Path]::GetFullPath($env:CARGO_HOME) } else { Join-Path $build 'cargo-home' }
    New-Item -ItemType Directory -Force -Path $cargoDirectory | Out-Null
    $env:CARGO_HOME = (Resolve-Path -LiteralPath $cargoDirectory).Path
    $env:CARGO_TARGET_DIR = Join-Path $build 'node-target'
    $env:CARGO_INCREMENTAL = '0'
    $env:SKIP_WASM_BUILD = '1'
    $env:SOURCE_DATE_EPOCH = (& $git -C $nodeSource show -s --format=%ct HEAD).Trim()
    $env:CARGO_ENCODED_RUSTFLAGS = @(
        '-Cdebuginfo=0'
        '-Clink-arg=/Brepro'
        '-Ctarget-feature=+crt-static'
        "--remap-path-prefix=$build=/build/mfcminer"
        "--remap-path-prefix=$nodeSource=/mfcoin-2"
        "--remap-path-prefix=$env:CARGO_HOME=/cargo"
    ) -join [char]31

    Push-Location -LiteralPath $nodeSource
    try {
        & $cargo "+$rust" build --locked --release --jobs $Jobs --target $target --package solochain-template-node
    } finally {
        Pop-Location
    }
    Copy-Item -LiteralPath (Join-Path $env:CARGO_TARGET_DIR "$target\release\solochain-template-node.exe") -Destination $node

    $nativeRecord = @(
        "Windows SDK: $($env:WindowsSDKVersion.TrimEnd([char]92))"
        "MSVC toolset: $env:VCToolsVersion"
        "cl.exe: $((Get-Item -LiteralPath $compiler).VersionInfo.FileVersion)"
        "link.exe: $((Get-Item -LiteralPath $linker).VersionInfo.FileVersion)"
        "libclang: $((Get-Item -LiteralPath $libclang).VersionInfo.FileVersion)"
        (& $rustc "+$rust" --version --verbose)
        (& $cargo "+$rust" --version)
        (& $nvcc --version)
        (& $env:PROTOC --version)
        "MFCoin node commit: $nodeRevision"
        "CUDA source commit: $cudaRevision"
        "SOURCE_DATE_EPOCH: $env:SOURCE_DATE_EPOCH"
        ''
        'SHA-256 of build inputs'
        "$(Get-Digest (Join-Path $nodeSource 'Cargo.lock'))  Cargo.lock"
        "$(Get-Digest $nodePatch)  ThirdParty/mfcoin-2.patch"
        "$cudaSha  mining/cuda-sha256.cu (upstream)"
        "$(Get-Digest $cudaPatch)  ThirdParty/mfcoin-cuda-windows.patch"
        "$pythonSha  $pythonName"
        "$protocSha  protoc-32.0-win64.zip"
    )
}

& $node --version
& $cudaExe --host-self-test
if ($VerifyCuda) {
    & $cudaExe --validate-only
}

$publishArguments = @(
    'publish', $appPath, '-c', 'Release', '-r', 'win-x64', '--self-contained', 'true',
    '-p:ContinuousIntegrationBuild=true', '-o', $stage
)
Push-Location -LiteralPath $work
try {
    & $dotnet @publishArguments
} finally {
    Pop-Location
}
Copy-Item -LiteralPath (Join-Path $repo 'Resources\chain-spec.raw.json') -Destination $resources
Copy-Item -LiteralPath (Join-Path $repo 'Sources\Session\miner_session.py') -Destination $sessionDirectory
Copy-Item -LiteralPath (Join-Path $repo 'Sources\Windows\Session\windows_process.py') -Destination $sessionDirectory
Copy-Item -LiteralPath (Join-Path $repo 'LICENSE') -Destination (Join-Path $stage 'LICENSE.txt')
Copy-Item -LiteralPath (Join-Path $repo 'ThirdParty\mfcoin-2.LICENSE') -Destination (Join-Path $stage 'MFCoin-LICENSE.txt')

$python = Join-Path $stage 'Python\python.exe'
$walletCheck = Join-Path $work 'wallet-check'
$session = Join-Path $sessionDirectory 'miner_session.py'
$created = & $python -I -B -u $session $walletCheck --create-wallet | ConvertFrom-Json
if ($created.state -ne 'wallet' -or ($created.recoveryPhrase -split ' ').Count -ne 12) {
    throw 'The packaged node could not generate a wallet.'
}
$checked = & $python -I -B -u $session $walletCheck --check-wallet $created.address | ConvertFrom-Json
if ($checked.state -ne 'wallet' -or $checked.address -cne $created.address -or
    @(Get-ChildItem -LiteralPath $walletCheck -Force).Count -ne 0) {
    throw 'The packaged public wallet check failed.'
}
Remove-Variable created, checked
Write-Host 'Offline wallet generation and public payout address verified.'

& $python -I -B -u (Join-Path $repo 'Scripts\test-session-output.py') $session

$provenance = Join-Path $work "$name-build.txt"
@(
    "Version: $version"
    "Target: $target"
    ".NET SDK: $sdk"
    "CUDA device self-test requested: $VerifyCuda"
    ''
    $nativeRecord
) | Set-Content -LiteralPath $provenance -Encoding utf8NoBOM

$manifest = Join-Path $work "$name-components.txt"
Get-ChildItem -LiteralPath $stage -File -Recurse |
    Sort-Object -Property FullName |
    ForEach-Object {
        $relative = [IO.Path]::GetRelativePath($stage, $_.FullName).Replace('\', '/')
        "$(Get-Digest $_.FullName)  $relative"
    } | Set-Content -LiteralPath $manifest -Encoding utf8NoBOM

$archive = Join-Path $work "$name.zip"
[IO.Compression.ZipFile]::CreateFromDirectory($stage, $archive, [IO.Compression.CompressionLevel]::Optimal, $false)
$unsignedNode = Join-Path $work "$name-mfc-node.exe"
Copy-Item -LiteralPath $node -Destination $unsignedNode
$sums = Join-Path $work "$name-SHA256SUMS.txt"
$outputs = @($archive, $unsignedNode, $manifest, $provenance)
$outputs | ForEach-Object {
    "$(Get-Digest $_)  $([IO.Path]::GetFileName($_))"
} | Set-Content -LiteralPath $sums -Encoding utf8NoBOM
Copy-Item -LiteralPath ($outputs + $sums) -Destination $dist -Force
Write-Host "Application: $stage"
Write-Host "Package: $(Join-Path $dist ([IO.Path]::GetFileName($archive)))"

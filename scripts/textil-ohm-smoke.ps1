param(
    [Parameter(Mandatory)][string] $Kache,
    [Parameter(Mandatory)][ValidateSet('before-early-metadata-fix', 'upstream-source-closure', 'fork')][string] $Mode,
    [string] $OhmRoot,
    [switch] $NamedDependency
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$case = if ($NamedDependency) { 'named' } else { 'extern' }
$fixture = Join-Path $env:RUNNER_TEMP "textil-ohm-$Mode-$case"
$tag = 'ohm-1.100.0-18-textil-d685af4c224c'
New-Item -ItemType Directory -Path $fixture | Out-Null
if (!$OhmRoot) {
    $archiveName = "$tag-x86_64-pc-windows-msvc.tar.gz"
    $archive = Join-Path $fixture $archiveName
    curl.exe --fail --location --silent --show-error --output $archive "https://github.com/yonenki/ohm/releases/download/$tag/$archiveName"
    if ($LASTEXITCODE -or (Get-FileHash -Algorithm SHA256 $archive).Hash -ne '03e5b7a2849fa3d544b73c379d73a49582859f361e4f5decd96a0b568261bc29') {
        throw 'Pinned Ohm archive download/identity failed'
    }
    tar.exe -xf $archive -C $fixture
    if ($LASTEXITCODE) { throw 'Ohm extraction failed' }
    $OhmRoot = Join-Path $fixture $tag
}
$rustc = Join-Path $OhmRoot 'bin/rustc.exe'
& $rustc -Vv
if ($LASTEXITCODE) { throw 'Ohm cannot run' }

$env:KACHE_CACHE_DIR = Join-Path $fixture 'store'
$env:KACHE_RUNTIME_DIR = Join-Path $fixture 'runtime'
$env:KACHE_CONFIG = Join-Path $fixture 'kache.toml'
$env:KACHE_HOST_CONFIG = ''
$env:KACHE_DEFERRED_DISCOVERY = '1'
$env:KACHE_INPUT_PREDICTIONS = '0'
$env:KACHE_NATIVE_RUNTIME_WARMUP = '0'
$env:RUSTC_BOOTSTRAP = '1'
@'
[cache]
local_only = true
scheduler = true
adaptive_incremental = false
seed_new_targets = false
'@ | Set-Content $env:KACHE_CONFIG

$project = Join-Path $fixture 'project'
$src = Join-Path $project 'src'
$externDir = Join-Path $fixture 'extern'
New-Item -ItemType Directory -Path $src, $externDir | Out-Null
Set-Content (Join-Path $project 'Cargo.toml') @'
[package]
name = "ohm_probe"
version = "0.0.0"
edition = "2024"
'@
Set-Content (Join-Path $externDir 'dep.rs') 'pub const OFFSET: u32 = 10;'
$import = if ($NamedDependency) { "extern crate dep;`n" } else { '' }
Set-Content (Join-Path $src 'lib.rs') "${import}mod value;`npub const ANSWER: u32 = value::VALUE + dep::OFFSET;"
$value = Join-Path $src 'value.rs'
Set-Content $value 'pub const VALUE: u32 = 1;'
[IO.File]::SetLastWriteTimeUtc($value, [datetime] '2025-01-01T00:00:00Z')
# Ohm defers dep-info when an imported crate exposes a public API hash.
$depEmit = if ($NamedDependency) { '--emit=metadata,link' } else { '--emit=metadata' }
& $rustc --crate-name dep --crate-type rlib $depEmit -Zpublic-api-hash -Cextra-filename=-de01 --out-dir $externDir (Join-Path $externDir 'dep.rs')
if ($LASTEXITCODE) { throw 'Cannot compile an Ohm dependency' }
$lib = Join-Path $externDir 'libdep-de01.rmeta'
if (!(Test-Path $lib)) { throw 'Ohm dependency metadata is missing' }
$flags = @('--crate-name', 'ohm_probe', '--crate-type', 'lib', '--edition=2024', 'src/lib.rs', '--emit=dep-info,metadata', '--error-format=json', '--json=artifacts', '-Cmetadata=1a2b3c4d', '-Cextra-filename=-1a2b3c4d', '-Zchecksum-hash-algorithm=blake3')
$flags += if ($NamedDependency) { @("-Lcrate=$externDir", '-Zohm_early_metadata=yes') } else { @('--extern', "dep=$lib", '-Zohm-early-metadata') }

function Invoke-Probe([string] $phase, [bool] $rawCompiler = $false) {
    $env:CARGO_TARGET_DIR = Join-Path $fixture "$phase/target"
    $out = Join-Path $env:CARGO_TARGET_DIR 'debug/deps'
    New-Item -ItemType Directory -Path $out | Out-Null
    if ($rawCompiler) {
        $messages = & $rustc @flags --out-dir $out 2>&1
    } else {
        $messages = & $Kache $rustc @flags --out-dir $out 2>&1
    }
    $exitCode = $LASTEXITCODE
    $artifact = Join-Path $out 'libohm_probe-1a2b3c4d.rmeta'
    $hash = if (Test-Path $artifact) { (Get-FileHash $artifact).Hash }
    [pscustomobject] @{ ExitCode = $exitCode; Messages = ($messages -join "`n"); Hash = $hash }
}

function Last-ProbeEvent {
    Get-Content (Join-Path $env:KACHE_RUNTIME_DIR 'events.jsonl') |
        ForEach-Object { $_ | ConvertFrom-Json } |
        Where-Object { $_.crate_name -eq 'ohm_probe' } |
        Select-Object -Last 1
}

function Assert-Probe([string] $phase, $result, [string] $expected, [int] $compiles) {
    if ($result.ExitCode -ne 0 -or !$result.Hash) { throw "$phase failed: $($result.Messages)" }
    $event = Last-ProbeEvent
    if ($event.result -ne $expected -or $event.compiler_runs -ne $compiles) {
        throw "${phase}: expected $expected and $compiles compiler runs; got $($event | ConvertTo-Json -Compress)"
    }
    Write-Host "$phase result=$($event.result) compiler_runs=$($event.compiler_runs) dep_info_runs=$($event.dep_info_runs)"
}

Push-Location $project
try {
    $env:CARGO_MANIFEST_DIR = $project
    $raw = Invoke-Probe raw $true
    if ($raw.ExitCode -ne 0 -or $raw.Messages -notmatch '(?s)"emit":"metadata".*"emit":"dep-info"') {
        throw "Expected real Ohm metadata before dep-info for a crate with a dependency: $($raw.Messages)"
    }
    Write-Host "Real Ohm artifact order ($case): metadata, then dep-info"
    if ($Mode -eq 'upstream-source-closure') {
        # Isolate the cache key bug from the earlier notification.
        $flags = $flags | Where-Object { $_ -notmatch '^-Zohm[-_]early[-_]metadata' }
    }
    & $Kache daemon start
    if ($LASTEXITCODE) { throw 'Cannot start isolated Kache daemon' }
    $cold = Invoke-Probe cold
    Assert-Probe cold $cold miss 1
    if ($Mode -eq 'upstream-source-closure') {
        Set-Content $value 'pub const VALUE: u32 = 2;'
        [IO.File]::SetLastWriteTimeUtc($value, [datetime] '2025-01-02T00:00:00Z')
        $changed = Invoke-Probe changed
        if ($changed.ExitCode -ne 0 -or $cold.Hash -ne $changed.Hash -or (Last-ProbeEvent).result -ne 'local_hit') {
            throw "Expected upstream to restore old metadata after editing a non-root input: $($changed.Messages)"
        }
        Write-Host 'Reproduced stale restored metadata after a same-size edit to a non-root input'
        return
    }
    $warm = Invoke-Probe warm
    if ($Mode -eq 'before-early-metadata-fix') {
        if ($warm.ExitCode -eq 0 -or $warm.Messages -notmatch 'cannot stop rustc after metadata delivery was attempted') {
            throw "Expected the upstream safety error on a warm candidate: $($warm.Messages)"
        }
        Write-Host 'Reproduced the metadata-delivery safety error from Textil #10891'
        return
    }
    Assert-Probe warm $warm local_hit 0
    if ($cold.Hash -ne $warm.Hash) { throw 'Warm restore returned different metadata' }

    Set-Content $value 'pub const VALUE: u32 = 2;'
    [IO.File]::SetLastWriteTimeUtc($value, [datetime] '2025-01-02T00:00:00Z')
    $changed = Invoke-Probe changed
    Assert-Probe changed $changed miss 1
    if ($cold.Hash -eq $changed.Hash) { throw 'Same-size edit to non-root input did not change metadata' }

    $env:KACHE_DISABLED = '1'
    $uncached = Invoke-Probe uncached
    if ($uncached.ExitCode -ne 0 -or !$uncached.Hash) { throw "Uncached compile failed: $($uncached.Messages)" }
    Write-Host 'Uncached Ohm compile completed and produced metadata'
} finally {
    Remove-Item Env:KACHE_DISABLED -ErrorAction SilentlyContinue
    & $Kache daemon stop
    Pop-Location
}

#Requires -Version 5.1
<#
.SYNOPSIS
Installs fastsh for this Intake checkout and registers it with Codex.
.EXAMPLE
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\install-fastsh.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$version = '1.4.3'
$root = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $root 'app/modules/mcp/tools.py') -PathType Leaf)) {
    throw 'Run the script from the scripts folder of an Intake checkout.'
}

# Pin both release assets to the build tested on Intake.
$architecture = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture
switch ($architecture.ToString()) {
    'X64' {
        $asset = 'fastsh-windows-x86_64.exe'
        $sha256 = '895a10763ae2c32b0e36aaf9a476a0842c38165e005158137a44ec35ace7c2f3'
    }
    'Arm64' {
        $asset = 'fastsh-windows-arm64.exe'
        $sha256 = '0505c8fed3089c28a013a449e535b628c9e7eb208e21ffc75803cbc8c208ca82'
    }
    default { throw "Unsupported Windows architecture: $architecture" }
}

$installDir = Join-Path $env:LOCALAPPDATA 'fastsh'
$exe = Join-Path $installDir 'fastsh.exe'
$metricsDir = Join-Path $installDir 'intake-pilot'
$configDir = Join-Path $root '.codex'
$config = Join-Path $configDir 'config.toml'

function Test-BinaryHash([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    $hasher = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = [BitConverter]::ToString($hasher.ComputeHash($stream)).Replace('-', '')
        return $hash -eq $sha256
    }
    finally {
        $hasher.Dispose()
        $stream.Dispose()
    }
}

function Install-Fastsh([string]$Path) {
    if (Test-Path -LiteralPath $Path) {
        if (-not (Test-BinaryHash $Path)) { throw "Unexpected SHA-256 for $Path. Existing file preserved." }
        return
    }

    $directory = Split-Path -Parent $Path
    [void][IO.Directory]::CreateDirectory($directory)
    $download = Join-Path $directory ([IO.Path]::GetRandomFileName())
    $ProgressPreference = 'SilentlyContinue'
    $previousTls = [Net.ServicePointManager]::SecurityProtocol
    try {
        if ($PSVersionTable.PSVersion.Major -eq 5) {
            [Net.ServicePointManager]::SecurityProtocol = $previousTls -bor [Net.SecurityProtocolType]::Tls12
        }
        Write-Host "Downloading fastsh v$version ($asset)..."
        $url = "https://github.com/QwinkleTee/fastsh/releases/download/v$version/$asset"
        Invoke-WebRequest -Uri $url -UseBasicParsing -OutFile $download -TimeoutSec 120
        if (-not (Test-BinaryHash $download)) { throw "SHA-256 verification failed for $asset." }
        [IO.File]::Move($download, $Path)
    }
    finally {
        [Net.ServicePointManager]::SecurityProtocol = $previousTls
        [IO.File]::Delete($download)
    }
}

function Format-TomlPath([string]$Path) {
    # A TOML basic string can represent Windows paths containing apostrophes.
    return '"' + $Path.Replace('\', '\\').Replace('"', '\"') + '"'
}

function Set-IntakeMcp([string]$Executable) {
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $exists = [IO.File]::Exists($config)
    $original = ''
    if ($exists) { $original = $utf8.GetString([IO.File]::ReadAllBytes($config)) }
    $newline = if ($original.Contains([char]13)) { [Environment]::NewLine } else { [string][char]10 }
    $block = @(
        '# fastsh pilot for this local Intake checkout.'
        '[mcp_servers.fastsh]'
        "command = $(Format-TomlPath $Executable)"
        "args = ['mcp', '--root', $(Format-TomlPath $root)]"
        "cwd = $(Format-TomlPath $root)"
        "enabled_tools = ['run', 'run_batch']"
        '[mcp_servers.fastsh.env]'
        "FASTSH_METRICS_PATH = $(Format-TomlPath (Join-Path $metricsDir 'usage.jsonl'))"
        "FASTSH_NO_METRICS = '0'"
    ) -join $newline

    # Update only the known pilot block, including the original single-quoted paths.
    $pilot = '(?m)(?:^|(?<=\uFEFF))# fastsh pilot for this local Intake checkout\.\r?\n' +
        '\[mcp_servers\.fastsh\]\r?\ncommand = [^\r\n]+\r?\n' +
        "args = \['mcp', '--root', [^\r\n]+\]\r?\n" +
        "cwd = [^\r\n]+\r?\nenabled_tools = \['run', 'run_batch'\]\r?\n" +
        '\[mcp_servers\.fastsh\.env\]\r?\nFASTSH_METRICS_PATH = [^\r\n]+\r?\n' +
        "FASTSH_NO_METRICS = '0'(?=\r?$)"
    $blocks = [regex]::Matches($original, $pilot)
    if ($blocks.Count -gt 1) { throw "Duplicate fastsh pilot blocks in $config." }
    if ($blocks.Count -eq 1) {
        $old = $blocks[0]
        $updated = $original.Remove($old.Index, $old.Length).Insert($old.Index, $block)
    }
    elseif ($original -match '(?m)^(?![ \t]*#)[^\r\n]*\bfastsh\b') {
        throw "Existing fastsh settings in $config need a manual merge. No settings were overwritten."
    }
    else {
        $updated = $original
        if ($updated.Length -gt 0 -and -not $updated.EndsWith([string][char]10)) { $updated += $newline }
        $updated += $block + $newline
    }
    if ($updated -ceq $original) { return }

    [void][IO.Directory]::CreateDirectory($configDir)
    $temp = Join-Path $configDir ([IO.Path]::GetRandomFileName())
    try {
        [IO.File]::WriteAllText($temp, $updated, $utf8)
        if ($exists) {
            if ($utf8.GetString([IO.File]::ReadAllBytes($config)) -cne $original) {
                throw "Config changed during installation. Run the script again."
            }
            [IO.File]::Replace($temp, $config, [System.Management.Automation.Language.NullString]::Value)
        }
        else {
            [IO.File]::Move($temp, $config)
        }
    }
    finally {
        [IO.File]::Delete($temp)
    }
}

if ((Test-Path -LiteralPath $exe) -and -not (Test-BinaryHash $exe)) {
    $exe = Join-Path $installDir "v$version\fastsh.exe"
}
Install-Fastsh $exe
[void][IO.Directory]::CreateDirectory($metricsDir)
Set-IntakeMcp $exe
Write-Host "fastsh v$version verified at $exe"
Write-Host "Intake MCP configured in $config"
Write-Host 'Open a new Codex chat in the trusted Intake project to use fastsh.run_batch.'

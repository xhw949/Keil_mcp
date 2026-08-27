[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$toolRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$serverPath = Join-Path $toolRoot 'bin\KeilUvscMcp.exe'

if (-not (Test-Path -LiteralPath $serverPath)) {
    & (Join-Path $toolRoot 'build.ps1') 1>&2
}

& $serverPath
exit $LASTEXITCODE

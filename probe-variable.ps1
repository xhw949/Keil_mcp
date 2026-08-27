[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectFile,

    [Parameter(Mandatory = $true)]
    [string]$Variable,

    [ValidateSet('auto', 'attach')]
    [string]$ConnectionMode = 'auto',

    [ValidateRange(1, 65535)]
    [int]$Port = 4823,

    [ValidateRange(10, 600)]
    [int]$TimeoutSeconds = 180,

    [switch]$WaitForRunning,

    [switch]$ExitAfterRead
)

$ErrorActionPreference = 'Stop'
$toolRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$serverPath = Join-Path $toolRoot 'bin\KeilUvscMcp.exe'

if (-not (Test-Path -LiteralPath $serverPath)) {
    throw "MCP server not found: $serverPath"
}

$resolvedProject = (Resolve-Path -LiteralPath $ProjectFile).Path
$logPath = Join-Path $toolRoot 'uvsc-probe.log'
$startInfo = New-Object System.Diagnostics.ProcessStartInfo
$startInfo.FileName = $serverPath
$startInfo.UseShellExecute = $false
$startInfo.RedirectStandardInput = $true
$startInfo.RedirectStandardOutput = $true
$startInfo.RedirectStandardError = $true
$startInfo.CreateNoWindow = $true

$process = New-Object System.Diagnostics.Process
$process.StartInfo = $startInfo
$previousLogPath = [Environment]::GetEnvironmentVariable('KEIL_UVSC_LOG_FILE', 'Process')
try {
    [Environment]::SetEnvironmentVariable('KEIL_UVSC_LOG_FILE', $logPath, 'Process')
    $processStarted = $process.Start()
}
finally {
    [Environment]::SetEnvironmentVariable('KEIL_UVSC_LOG_FILE', $previousLogPath, 'Process')
}
if (-not $processStarted) {
    throw 'Failed to start the MCP server.'
}

$nextId = 1

function Send-Request {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Method,

        [Parameter(Mandatory = $true)]
        [hashtable]$Params
    )

    $script:nextId++
    $requestId = $script:nextId
    $request = [ordered]@{
        jsonrpc = '2.0'
        id = $requestId
        method = $Method
        params = $Params
    } | ConvertTo-Json -Compress -Depth 12

    $process.StandardInput.WriteLine($request)
    $process.StandardInput.Flush()
    $line = $process.StandardOutput.ReadLine()
    if ($null -eq $line) {
        $stderr = $process.StandardError.ReadToEnd()
        throw "MCP server closed unexpectedly. $stderr"
    }

    return ($line | ConvertFrom-Json)
}

function Send-Notification {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Method
    )

    $notification = [ordered]@{
        jsonrpc = '2.0'
        method = $Method
    } | ConvertTo-Json -Compress
    $process.StandardInput.WriteLine($notification)
    $process.StandardInput.Flush()
}

try {
    $initialize = Send-Request -Method 'initialize' -Params @{
        protocolVersion = '2025-06-18'
        capabilities = @{}
        clientInfo = @{ name = 'keil-uvsc-probe'; version = '1' }
    }
    Send-Notification -Method 'notifications/initialized'

    $connectArguments = @{ mode = $ConnectionMode }
    if ($ConnectionMode -eq 'auto') {
        $connectArguments.project_file = $resolvedProject
    }
    else {
        $connectArguments.port = $Port
    }

    $connect = Send-Request -Method 'tools/call' -Params @{
        name = 'keil_connect'
        arguments = $connectArguments
    }
    if ($connect.result.isError) {
        throw "keil_connect failed: $($connect.result.content[0].text)"
    }

    Write-Output "PROBE_READY server=$($initialize.result.serverInfo.version) mode=$ConnectionMode port=$Port project=$resolvedProject variable=$Variable log=$logPath"
    if ($WaitForRunning) {
        Write-Output 'WAITING_FOR_RUNNING Enter Debug manually, dismiss any SysViewer dialog, then press Run.'
    }
    else {
        Write-Output 'WAITING_FOR_DEBUG Enter Debug manually in Keil when the target is safe.'
    }

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $debugDetected = $false
    while ([DateTime]::UtcNow -lt $deadline) {
        $status = Send-Request -Method 'tools/call' -Params @{
            name = 'keil_get_status'
            arguments = @{}
        }
        if (-not $status.result.isError) {
            $executionState = $status.result.structuredContent.execution_state
            if ((-not $WaitForRunning) -or ($executionState -eq 'running')) {
                $debugDetected = $true
                break
            }
        }
        Start-Sleep -Milliseconds 500
    }

    if (-not $debugDetected) {
        $waitDescription = if ($WaitForRunning) { 'the target to enter Running state' } else { 'Debug mode' }
        throw "Timed out after $TimeoutSeconds seconds waiting for $waitDescription."
    }

    Write-Output "TARGET_STATE_DETECTED state=$executionState Reading one validated variable path."
    $read = Send-Request -Method 'tools/call' -Params @{
        name = 'keil_read_variable'
        arguments = @{ variable = $Variable }
    }
    Write-Output ('READ_RESULT ' + ($read.result | ConvertTo-Json -Compress -Depth 12))
    if ($ExitAfterRead) {
        Write-Output 'READ_COMPLETE Closing the temporary read-only probe.'
        return
    }
    Write-Output 'WAITING_FOR_DEBUG_EXIT Exit Debug manually in Keil; the probe will then close.'

    $exitDeadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $exitDeadline) {
        $status = Send-Request -Method 'tools/call' -Params @{
            name = 'keil_get_status'
            arguments = @{}
        }
        if ($status.result.isError) {
            Write-Output 'DEBUG_EXIT_CONFIRMED'
            break
        }
        Start-Sleep -Milliseconds 500
    }
}
finally {
    try {
        $process.StandardInput.Close()
    }
    catch {
    }
    if (-not $process.WaitForExit(3000)) {
        $process.Kill()
    }
    $process.Dispose()
}

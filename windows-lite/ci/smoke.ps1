#Requires -Version 7.4
param([Parameter(Mandatory=$true)][string]$Executable)
$ErrorActionPreference = 'Stop'
Add-Type -Path "$PSScriptRoot/WinSmoke.cs"
Add-Type -AssemblyName System.Windows.Forms
. "$PSScriptRoot/receipt-diagnostics.ps1"
function Wait-For($Condition, $Description) {
    $script:stage = $Description
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        if ($proc -and $proc.HasExited) {throw "Client exited: $($proc.ExitCode) while waiting for $Description"}
        $result = & $Condition
        if ($result) { return $result }
        Start-Sleep -Milliseconds 150
    } until ($watch.Elapsed.TotalSeconds -gt 25)
    throw "Timeout: stage=$Description elapsed_ms=$($watch.ElapsedMilliseconds)"
}
function Click-Button($Parent, $Label, $StageName) {
    $b = Wait-For {
        foreach ($child in [WinSmoke]::Children($Parent,'Button')) {
            if ([WinSmoke]::IsWindowEnabled($child) -and [WinSmoke]::Read($child) -eq $Label) {return $child}
        }
    } $StageName
    $null = [WinSmoke]::Number($b,0xF5)
}
function Visible-Window($Title) {
    $w=[WinSmoke]::ByTitle($Title,$proc.Id)
    if ($w -ne [IntPtr]::Zero -and [WinSmoke]::IsWindowVisible($w)) {return $w}
}
# Files are private to this loopback test; stale records must never satisfy an assertion.
$env:SHIFR_FIXTURE_DIR = Join-Path $env:RUNNER_TEMP ("shifr-smoke-" + [Guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory $env:SHIFR_FIXTURE_DIR
$clientStderr = Join-Path $env:SHIFR_FIXTURE_DIR 'client.stderr'
$log = Join-Path $env:SHIFR_FIXTURE_DIR 'receipts.jsonl'
function Receipt-Ids {
    if (Test-Path $log) { foreach ($line in Get-Content $log) { (ConvertFrom-Json $line).ids } }
}
function Assert-Ids([int[]]$expected) {
    $actual = @(Receipt-Ids)
    if (($actual -join ',') -ne ($expected -join ',')) {throw "Expected reads [$expected], received [$actual]"}
}
# Refresh a strictly scalar sample on failure, not the contents of any control.
function Get-BodyProbe { [WinSmoke]::Probe($probeTop,$probeEdit,$proc.Id,$probeText) }
function Wait-BodyReceipt($id) {
    $null=Wait-For { (Get-BodyProbe).ready } "body_${id}_foreground_geometry"
    $null=Wait-For {
        # Once armed, a later return to readiness cannot legitimize a receipt.
        if (!(Get-BodyProbe).ready) { throw "body_${id}_receipt_readiness_lost" }
        $received = @(Receipt-Ids) -contains $id
        if (!(Get-BodyProbe).ready) { throw "body_${id}_receipt_readiness_lost" }
        return $received
    } "body_${id}_receipt"
}
function Focus-Window($w) {
    $null=[WinSmoke]::ShowWindow($w,9) # SW_RESTORE
    [WinSmoke]::FitWindow($w)
    $null=[WinSmoke]::SetForegroundWindow($w)
    $null=Wait-For { [WinSmoke]::GetForegroundWindow() -eq $w -and ![WinSmoke]::IsIconic($w) } 'real foreground window on an interactive desktop'
}
$fixture = Start-Process python -ArgumentList 'ci/fixture.py' -PassThru -NoNewWindow -Environment @{ SHIFR_QA_RECEIPTS=$null }
$proc = $null
$probeEdit = [IntPtr]::Zero
$stage = 'fixture_start'
$failed = $false
try {
    $portPath = Join-Path $env:SHIFR_FIXTURE_DIR 'shifr-test-port'
    $port = Wait-For { if (Test-Path $portPath) { Get-Content $portPath } } 'loopback TLS fixture'
    # Isolate preferences from the runner profile. No certificate is installed globally.
    $env:LOCALAPPDATA = Join-Path $env:RUNNER_TEMP 'shifr-client-profile'
    $pref = Join-Path $env:LOCALAPPDATA 'ShifrSvyazLite'
    New-Item -Force -ItemType Directory $pref | Out-Null
    @{address="127.0.0.1:$port";nickname='qa_user';ca_file=(Join-Path $env:SHIFR_FIXTURE_DIR 'shifr-test-ca.crt')} |
        ConvertTo-Json | Set-Content -Encoding utf8NoBOM (Join-Path $pref 'connection.json')
    $proc = Start-Process $Executable -PassThru -NoNewWindow -Environment @{ SHIFR_QA_RECEIPTS='1' } -RedirectStandardError $clientStderr
    $login = Wait-For { Visible-Window 'Шифр-связь — Вход' } 'login window'
    $password = Wait-For {
        foreach ($edit in [WinSmoke]::Children($login,'Edit')) {
            if ([WinSmoke]::Number($edit,0xD2) -ne [IntPtr]::Zero) {return $edit}
        }
    } 'native password field'
    [WinSmoke]::Text($password,'fixture-password')
    Click-Button $login 'Войти' 'login_submit'
    $chat = Wait-For { Visible-Window 'Шифр-связь — qa_user' } 'authenticated chat window'
    function Find-Text($text, $parent = $chat) {
        foreach ($edit in [WinSmoke]::Children($parent,'Edit')) {
            if ([WinSmoke]::Read($edit).Contains($text)) {return $edit}
        }
    }
    $null=[WinSmoke]::ShowWindow($chat,6) # Minimize before the fixture releases the HTTP page.
    $null=Wait-For { [WinSmoke]::IsIconic($chat) } 'minimized chat'
    $null=New-Item -ItemType File (Join-Path $env:SHIFR_FIXTURE_DIR 'release-history')
    $history=Wait-For { Find-Text 'Test history' } 'authenticated HTTPS history in minimized EDIT'
    Start-Sleep -Milliseconds 1500
    Assert-Ids @()
    Focus-Window $chat
    $probeTop=$chat; $probeEdit=$history; $probeText='Test history 🙂 visible body'
    $stage='covered_body_42'
    [WinSmoke]::WithCover($history, [Action]{
        [WinSmoke]::ShowBody($history,$probeText)
        $covered=Get-BodyProbe
        if (!($covered.foreground -and $covered.restored -and $covered.full -and $covered.onMonitor)) {
            throw "covered_body_geometry $covered"
        }
        $hold=[Diagnostics.Stopwatch]::StartNew()
        do {
            [System.Windows.Forms.Application]::DoEvents() # Pump the actual cover owner's queue.
            if ([WinSmoke]::GetForegroundWindow() -ne $chat) {throw 'cover_lost_foreground'}
            Start-Sleep -Milliseconds 25
        } while ($hold.ElapsedMilliseconds -lt 1500)
        Assert-Ids @()
    })
    Wait-BodyReceipt 42
    Assert-Ids @(42) # Old body #1 is above the viewport; intervening messages are our own.
    if (![WinSmoke]::SelectMessage($chat,'#1 ·')) {throw 'Cannot select offscreen message in the picker'}
    Start-Sleep -Milliseconds 1200
    Assert-Ids @(42) # A picker label is not a displayed message body.
    Click-Button $chat 'Сведения…' 'inspector_open'
    $panel=Wait-For { Visible-Window 'Сведения о сообщении' } 'inspector'
    Focus-Window $panel
    $probeTop=$panel; $probeEdit=[IntPtr]::Zero; $probeText='Offscreen inspector-only 🦀'
    $probeEdit=Wait-For { Find-Text $probeText $panel } 'inspector_body_edit'
    Wait-BodyReceipt 1
    $probeEdit=[IntPtr]::Zero
    Assert-Ids @(42,1)
    Click-Button $panel 'Закрыть' 'inspector_close'
    $compose = Wait-For {
        foreach ($edit in [WinSmoke]::Children($chat,'Edit')) {
            # The composer enforces the server's 350-byte text limit again before sending.
            if ([WinSmoke]::Number($edit,0xD5).ToInt64() -eq 350 -and [WinSmoke]::IsWindowEnabled($edit)) {return $edit}
        }
    } 'composer enabled after WSS join'
    [WinSmoke]::Text($compose,'Rust smoke echo')
    Click-Button $chat 'Отправить' 'message_send'
    $null = Wait-For { Find-Text 'Rust smoke echo' } 'WSS server echo'
    $null = Wait-For { [WinSmoke]::Read($compose) -eq '' } 'draft cleared after confirmation'
    $proc.Refresh()
    Write-Host ("CHAT_WORKING_SET_BYTES=" + $proc.WorkingSet64)
    Write-Host ("CHAT_PRIVATE_BYTES=" + $proc.PrivateMemorySize64)
    Click-Button $chat 'Выйти' 'logout_submit'
    $null = Wait-For { Visible-Window 'Шифр-связь — Вход' } 'logout'
    Assert-Ids @(42,1)
    Write-Host 'PASS: TLS/WSS, selective focused transcript and inspector receipts, minimized and non-activating cover suppressed, send/confirmation, logout'
} catch {
    $failed = $true
    Write-Host "SMOKE stage=$stage cover_destroyed=$([WinSmoke]::CoverDestroyed)"
    if ($probeEdit -ne [IntPtr]::Zero -and $proc -and !$proc.HasExited) {
        try { Write-Host "SMOKE $(Get-BodyProbe)" } catch { Write-Host 'SMOKE probe_failed=1' }
    }
    throw
} finally {
    if ($proc) {
        if (!$proc.HasExited) { Stop-Process -Id $proc.Id }
        $proc.WaitForExit() # Flush redirected stderr before selecting complete records.
    }
    if (!$fixture.HasExited) { Stop-Process -Id $fixture.Id }
    if ($failed -and (Test-Path -LiteralPath $clientStderr)) {
        Select-ReceiptDiagnostics @(Get-Content -LiteralPath $clientStderr -Tail 256) | ForEach-Object { Write-Host $_ }
    }
}

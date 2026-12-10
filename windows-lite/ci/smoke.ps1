#Requires -Version 7.4
param([Parameter(Mandatory=$true)][string]$Executable)
$ErrorActionPreference = 'Stop'
Add-Type -Path "$PSScriptRoot/WinSmoke.cs"
Add-Type -AssemblyName System.Windows.Forms
. "$PSScriptRoot/receipt-diagnostics.ps1"
. "$PSScriptRoot/workspace-smoke.ps1"
. "$PSScriptRoot/native-form.ps1"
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
function Click-Button($Parent, $Label, $StageName, [scriptblock]$BeforeClick) {
    $b = Wait-For {
        foreach ($child in [WinSmoke]::Children($Parent,'Button')) {
            if ([WinSmoke]::IsWindowVisible($child) -and [WinSmoke]::IsWindowEnabled($child) -and [WinSmoke]::Read($child) -eq $Label) {return $child}
        }
    } $StageName
    if($BeforeClick){ & $BeforeClick }
    $null = [WinSmoke]::Number($b,0xF5)
}
function Visible-Window($Title) {
    $w=[WinSmoke]::ByTitle($Title,$proc.Id)
    if ($w -ne [IntPtr]::Zero -and [WinSmoke]::IsWindowVisible($w)) {return $w}
}
# Use the normal login controls for every fresh session, even when the process stays open.
function Submit-SmokeLogin($name,$password) {
    $login = Wait-For { Visible-Window 'Шифр-связь — Вход' } 'login_window'
    $fields = Wait-FormControls 'login' $login ([IntPtr]::Zero) 'login_controls'
    $nick=[IntPtr]([long]$fields.handles[0]); $secret=[IntPtr]([long]$fields.handles[1])
    [WinSmoke]::SetFormText($login,$nick,$proc.Id,24,$false,$name)
    [WinSmoke]::SetFormText($login,$secret,$proc.Id,128,$true,$password)
    Click-Button $login 'Войти' 'login_submit'
    return $login
}
function Connect-SmokeAccount($name,$password='fixture-password') {
    $null=Submit-SmokeLogin $name $password
    Wait-For { Visible-Window "Шифр-связь — $name" } 'authenticated_chat_window'
}
function Static-Contains($window,$value) {
    foreach($h in [WinSmoke]::VisibleOrder($window,'Static')) {
        if([WinSmoke]::Read($h).Contains($value)){ return $true }
    }
}
# Files are private to this loopback test; stale records must never satisfy an assertion.
function Edit-FromPeer($action) {
    & python "$PSScriptRoot/session_peer.py" $action
    if ($LASTEXITCODE -ne 0) { throw "fixture_peer_$action" }
}
function Start-FirstDevice($mode='hold') {
    foreach($name in 'peer-ready','release-peer') {
        $marker = Join-Path $env:SHIFR_FIXTURE_DIR $name
        if(Test-Path -LiteralPath $marker){Remove-Item -LiteralPath $marker}
    }
    $script:peer=Start-Process python -ArgumentList 'ci/session_peer.py',$mode -PassThru -NoNewWindow
    $null=Wait-For { if($peer.HasExited){throw 'first_device_exited'}; Test-Path (Join-Path $env:SHIFR_FIXTURE_DIR 'peer-ready') } 'first_device_wss'
}
function Stop-FirstDevice {
    $null=New-Item -ItemType File (Join-Path $env:SHIFR_FIXTURE_DIR 'release-peer')
    $null=Wait-For { $peer.HasExited } 'first_device_finished'
    if($peer.ExitCode -ne 0){throw 'first_device_not_usable_after_second_login'}
}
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
$peer = $null
$participant = $null
$probeEdit = [IntPtr]::Zero
$stage = 'fixture_start'
$failed = $false
try {
    $portPath = Join-Path $env:SHIFR_FIXTURE_DIR 'shifr-test-port'
    $port = Wait-For { if (Test-Path $portPath) { Get-Content $portPath } } 'loopback TLS fixture'
    Edit-FromPeer 'publish-example' # Independent admin, normal publication, no GUI test hooks.
    # Isolate preferences from the runner profile. No certificate is installed globally.
    $env:LOCALAPPDATA = Join-Path $env:SHIFR_FIXTURE_DIR 'client-profile'
    $pref = Join-Path $env:LOCALAPPDATA 'ShifrSvyazLite'
    New-Item -Force -ItemType Directory $pref | Out-Null
    @{address="127.0.0.1:$port";nickname='qa_member';ca_file=(Join-Path $env:SHIFR_FIXTURE_DIR 'shifr-test-ca.crt')} |
        ConvertTo-Json | Set-Content -Encoding utf8NoBOM (Join-Path $pref 'connection.json')
    $proc = Start-Process $Executable -PassThru -NoNewWindow -Environment @{ SHIFR_QA_RECEIPTS='1' } -RedirectStandardError $clientStderr
    $chat = Connect-SmokeAccount 'qa_member'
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
    $stage='inspector_picker_select'
    $offscreenBody='Offscreen inspector-only 🦀'
    $pickerLabel="#1 · colleague: $offscreenBody"
    [int]$wideMisses=0
    $picker=[WinSmoke]::SelectMessage($chat,$proc.Id,$pickerLabel,[ref]$wideMisses)
    Write-Host "SMOKE inspector picker_selected=1 widened_misses=$wideMisses"
    Start-Sleep -Milliseconds 1200
    Assert-Ids @(42) # A picker label is not a displayed message body.
    Click-Button $chat 'Сведения…' 'inspector_open' {
        # After the dwell and button discovery, verify without resetting the selection.
        if(![WinSmoke]::MessageSelected($chat,$picker,$proc.Id,$pickerLabel)){throw 'inspector_picker_changed'}
    }
    $panel=Wait-For { Visible-Window 'Сведения о сообщении' } 'inspector'
    Focus-Window $panel
    $probeTop=$panel; $probeEdit=[IntPtr]::Zero; $probeText=$offscreenBody
    $inspectorSample=@{edits=0; nonempty=0; previous_body=$false}
    $probeEdit=Wait-For {
        $inspectorSample.edits=0; $inspectorSample.nonempty=0; $inspectorSample.previous_body=$false
        $matched=[IntPtr]::Zero
        foreach($edit in [WinSmoke]::Children($panel,'Edit')) {
            if(![WinSmoke]::Owned($edit,$proc.Id) -or ![WinSmoke]::IsWindowVisible($edit)){continue}
            $inspectorSample.edits++
            $value=[WinSmoke]::Read($edit)
            if($value.Length){$inspectorSample.nonempty++}
            if([WinSmoke]::InspectorBody($value,'Test history 🙂 visible body')){$inspectorSample.previous_body=$true}
            if([WinSmoke]::InspectorBody($value,$probeText)){
                if($matched -ne [IntPtr]::Zero){throw 'inspector_body_ambiguous'}
                $matched=$edit
            }
        }
        if($matched -ne [IntPtr]::Zero){return $matched}
    } 'inspector_body_edit'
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
    Assert-Ids @(42,1)
    $dm=Wait-For { foreach($h in [WinSmoke]::VisibleOrder($chat,'Button')){if([WinSmoke]::Read($h) -ceq 'Написать лично'){return $h}} } 'participant_action'
    if([WinSmoke]::IsWindowEnabled($dm)){throw 'offline_directory_contact_offered_as_online'}
    $participant=Start-Process python -ArgumentList 'ci/session_peer.py','participant' -PassThru -NoNewWindow
    $null=Wait-For { if($participant.HasExited){throw 'employee_peer_exited'}; [WinSmoke]::Pick($chat,'ComboBox','colleague') } 'ordinary_member_online_participant'
    Click-Button $chat 'Написать лично' 'open_online_participant_dm'
    $null=Wait-For { foreach($h in [WinSmoke]::VisibleOrder($chat,'Static')){if([WinSmoke]::Read($h) -ceq 'colleague'){return $true}} } 'ordinary_member_dm_title'
    [WinSmoke]::Text($compose,'Member to online colleague')
    Click-Button $chat 'Отправить' 'send_member_dm_to_joined_peer'
    $null=Wait-For { $participant.HasExited -and (Find-Text 'Member to online colleague' $chat) -and [WinSmoke]::Read($compose) -ceq '' } 'member_dm_echo_and_peer_exit'
    if($participant.ExitCode -ne 0){throw 'selected_employee_did_not_receive_dm'}
    [WinSmoke]::Text($compose,'unsent private member draft')
    Click-Button $chat 'Выйти' 'member_logout'
    $null=Wait-For { Visible-Window 'Шифр-связь — Вход' } 'member_logged_out'
    if([WinSmoke]::Read($compose) -cne '' -or [WinSmoke]::Read($history) -cne ''){throw 'member_logout_retained_private_text'}
    Start-FirstDevice
    $chat = Connect-SmokeAccount 'qa_member'
    $null=Wait-For { Static-Contains $chat 'другом устройстве' } 'second_device_verified_https_only'
    if([WinSmoke]::IsWindowEnabled($compose)){throw 'chat_enabled_without_wss'}
    if([WinSmoke]::Read($compose) -cne '' -or [WinSmoke]::Read($history) -cne ''){throw 'private_dm_reappeared_without_wss'}
    Click-Button $chat 'Разделы…' 'offline_member_workspace'
    $desk=Wait-For {Visible-Window 'Рабочее пространство'} 'member_desk'
    $null=Wait-For {[WinSmoke]::Pick($desk,'ListBox','Папка: Справочник')} 'ordinary_member_https_library'
    if([WinSmoke]::Pick($desk,'ListBox','Папка: Только для смены')){throw 'member_saw_other_department'}
    foreach($b in [WinSmoke]::VisibleOrder($desk,'Button')) {
        if([WinSmoke]::Read($b) -in 'Сотрудники','Аудит','Отделы','Создать комнату','Новая папка','Изменить','Удалить','Новый материал'){throw 'member_saw_admin_control'}
    }
    $null=Wait-For {[WinSmoke]::Pick($desk,'ListBox','    Файл для сотрудников')} 'member_opens_public_file'
    $null=Wait-For {Find-Text 'employee.bin' $desk} 'member_readable_file_details'
    $memberFile=Join-Path $env:SHIFR_FIXTURE_DIR 'member-download.bin'
    DocDialog $desk 'Скачать файл…' 'Сохранить employee.bin' $memberFile
    $expectedBytes=[byte[]]([Text.Encoding]::ASCII.GetBytes('employee-file') + @(0,255))
    $null=Wait-For { (Test-Path -LiteralPath $memberFile) -and ([Convert]::ToBase64String([IO.File]::ReadAllBytes($memberFile)) -ceq [Convert]::ToBase64String($expectedBytes)) } 'authenticated_https_only_employee_file_bytes'
    Click-Button $chat 'Выйти' 'second_device_logout'
    $null=Wait-For { Visible-Window 'Шифр-связь — Вход' } 'second_device_logged_out'
    Stop-FirstDevice
    # A different user actually revokes the HTTPS-only member. No WSS close
    # reaches this GUI; opening or refreshing its desk must no longer work.
    Start-FirstDevice 'hold-until-revoked'
    $chat=Connect-SmokeAccount 'qa_member'
    $null=Wait-For { Static-Contains $chat 'другом устройстве' } 'second_login_without_wss'
    Click-Button $chat 'Разделы…' 'verified_workspace_without_wss'
    $desk=Wait-For { Visible-Window 'Рабочее пространство' } 'workspace_before_offline_revocation'
    $null=Wait-For {[WinSmoke]::Pick($desk,'ListBox','    Файл для сотрудников')} 'library_before_offline_revocation'
    $null=Wait-For {Find-Text 'employee.bin' $desk} 'private_controls_populated_before_revocation'
    if($peer.HasExited){throw 'first_device_lost_wss_before_revocation'}
    Edit-FromPeer 'grant'
    $null=Wait-For { $peer.HasExited } 'first_device_observed_revocation'
    if($peer.ExitCode -ne 0){throw 'first_device_did_not_observe_revocation'}
    $null=Wait-For {
        if(Visible-Window 'Шифр-связь — Вход'){return $true} # Periodic identity probe won the race.
        foreach($h in [WinSmoke]::VisibleOrder($desk,'Button')) {
            if([WinSmoke]::Read($h) -ceq 'Обновить' -and [WinSmoke]::IsWindowEnabled($h)) {
                [WinSmoke]::AsyncClick($h);return $true
            }
        }
    } 'observe_revoked_https_session'
    $null=Wait-For { Visible-Window 'Шифр-связь — Вход' } 'offline_revocation_login'
    if([WinSmoke]::IsWindowVisible($chat) -or [WinSmoke]::IsWindowVisible($desk) -or [WinSmoke]::Read($history) -ne '' -or [WinSmoke]::Read($compose) -ne ''){throw 'offline_revocation_left_private_view'}
    $previousList=[WinSmoke]::Children($desk,'ListBox')[0]
    if([WinSmoke]::Number($previousList,0x18B).ToInt64() -ne 0){throw 'revoked_member_library_rows_remain'}
    foreach($e in [WinSmoke]::Children($desk,'Edit')){if([WinSmoke]::Read($e) -cne ''){throw 'revoked_member_library_metadata_remains'}}
    $chat=Connect-SmokeAccount 'qa_member'
    $null=Wait-For { (Find-Text 'Test history' $chat) -and [WinSmoke]::IsWindowEnabled($compose) } 'clean_member_login_after_revocation'
    if([WinSmoke]::Read($compose) -ne ''){throw 'previous_member_draft_reappeared'}
    $null=Wait-For {[WinSmoke]::Pick($chat,'ListBox','  colleague')} 'reopen_prior_dm_after_login'
    $null=Wait-For {foreach($h in [WinSmoke]::VisibleOrder($chat,'Static')){if([WinSmoke]::Read($h) -ceq 'colleague'){return $true}}} 'fresh_login_dm_title'
    if([WinSmoke]::Read($compose) -cne ''){throw 'private_dm_draft_survived_new_session'}
    Click-Button $chat 'Разделы…' 'member_reopens_workspace_with_new_grant'
    $desk=Wait-For {Visible-Window 'Рабочее пространство'} 'renewed_member_workspace'
    $null=Wait-For {[WinSmoke]::Pick($desk,'ListBox','Папка: Только для смены — Смена')} 'new_login_has_newly_granted_department'
    Click-Button $chat 'Выйти' 'fresh_member_logout'
    $chat = Connect-SmokeAccount 'qa_user'
    $replacement=[Guid]::NewGuid().ToString('N') # In memory only, never a command-line argument or log.
    Test-NativeWorkspace $replacement
    Click-Button $chat 'Выйти' 'logout_submit'
    $login=Submit-SmokeLogin 'qa_member' 'fixture-password'
    $null=Wait-For { [WinSmoke]::IsWindowVisible($login) -and (Static-Contains $login 'Неверный ник или пароль.') } 'old_member_password_rejected'
    $chat=Connect-SmokeAccount 'qa_member' $replacement
    $null=Wait-For { (Find-Text 'Test history' $chat) -and [WinSmoke]::IsWindowEnabled($compose) } 'new_member_password_https_and_wss'
    Click-Button $chat 'Разделы…' 'member_workspace_after_password_only_edit'
    $desk=Wait-For {Visible-Window 'Рабочее пространство'} 'renewed_member_workspace_after_password'
    $null=Wait-For {[WinSmoke]::Pick($desk,'ListBox','Папка: Только для смены — Смена')} 'password_edit_preserved_department'
    foreach($b in [WinSmoke]::VisibleOrder($desk,'Button')) {
        if([WinSmoke]::Read($b) -in 'Сотрудники','Аудит','Отделы','Новый материал'){throw 'password_edit_changed_member_role'}
    }
    Click-Button $chat 'Выйти' 'renewed_member_logout'
    $null=Wait-For { Visible-Window 'Шифр-связь — Вход' } 'logout'
    Write-Host 'PASS: member chat, receipts and DM, HTTPS-only file bytes, session revocation, old password rejected and new password opens the same employee workspace'
} catch {
    $failed = $true
    Write-Host "SMOKE stage=$stage cover_destroyed=$([WinSmoke]::CoverDestroyed)"
    if ($stage -ceq 'inspector_body_edit' -and $inspectorSample) {
        Write-Host "SMOKE inspector edits=$($inspectorSample.edits) nonempty=$($inspectorSample.nonempty) previous_body=$($inspectorSample.previous_body)"
    }
    if ($probeEdit -ne [IntPtr]::Zero -and $proc -and !$proc.HasExited) {
        try { Write-Host "SMOKE $(Get-BodyProbe)" } catch { Write-Host 'SMOKE probe_failed=1' }
    }
    throw
} finally {
    if ($participant -and !$participant.HasExited) { Stop-Process -Id $participant.Id }
    if ($peer -and !$peer.HasExited) { Stop-Process -Id $peer.Id }
    if ($proc) {
        if (!$proc.HasExited) { Stop-Process -Id $proc.Id }
        $proc.WaitForExit() # Flush redirected stderr before selecting complete records.
    }
    if (!$fixture.HasExited) { Stop-Process -Id $fixture.Id }
    if ($failed -and (Test-Path -LiteralPath $clientStderr)) {
        Select-ReceiptDiagnostics @(Get-Content -LiteralPath $clientStderr -Tail 256) | ForEach-Object { Write-Host $_ }
    }
}

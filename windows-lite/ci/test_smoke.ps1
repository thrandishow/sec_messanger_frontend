# Native-independent checks. Run with pwsh -NoProfile -File ci/test_smoke.ps1.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/receipt-diagnostics.ps1"
Add-Type -Path "$PSScriptRoot/WinSmoke.cs"

function Check($ok, $case) { if (!$ok) { throw "Failed: $case" } }
$valid = 'SHIFR_QA_RECEIPTS Ui Foreground'
$last = 'SHIFR_QA_RECEIPTS Worker Submitted'
$noise = @('other text', "$valid extra", " $valid", $valid.ToLowerInvariant(),
    'SHIFR_QA_RECEIPTS Ui NotAllowlisted', 'SHIFR_QA_RECEIPTS Unknown Dwell', "$valid`e[0m")
$filtered = @(Select-ReceiptDiagnostics (@($valid) + $noise + @($last)))
Check (($filtered -join '|') -ceq "$valid|$last") 'only complete allowlisted records'
$filtered = @(Select-ReceiptDiagnostics (@($valid) * 90 + @($last)))
Check ($filtered.Count -eq 24 -and $filtered[-1] -ceq $last) 'bounded tail retains final gate'

# Every emitted Rust enum remains observable without automatically trusting new tokens.
$rust = Get-Content -Raw "$PSScriptRoot/../src/qa_receipts.rs"
foreach ($enum in 'Code','Stage') {
    Check ($rust -cmatch "(?s)pub enum $enum\s*\{([^}]+)\}") "Rust $enum schema"
    $schema = $Matches[1] -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    foreach ($value in $schema) {
        $line = if ($enum -eq 'Code') { "SHIFR_QA_RECEIPTS Ui $value" } else { "SHIFR_QA_RECEIPTS $value Tick" }
        Check ((Select-ReceiptDiagnostics @($line)) -ceq $line) "missing allowlist entry: $value"
    }
}

# All coordinates are relative to the EDIT; the bottom edge is exclusive.
$fmt = [WinSmoke+Rect]::new(1,2,100,60)
function Body($x,$y,$endX,$endY,$nextY) { [WinSmoke]::FullBody($fmt,$x,$y,$endX,$endY,$nextY) }
Check (Body 1 2 80 40 60) 'complete wrapped body on lower boundary'
Check (!(Body 0 2 80 40 60)) 'left clipping'
Check (!(Body 1 1 80 40 60)) 'upper clipping'
Check (!(Body 1 2 100 40 60)) 'right clipping'
Check (!(Body 1 2 80 40 61)) 'partially visible last line'
Check (!(Body 1 2 80 40 40)) 'no positive line height'
$work = [WinSmoke+Rect]::new(-900,-20,-100,580)
$fitted = [WinSmoke]::Fit([WinSmoke+Rect]::new(-950,100,150,650), $work)
Check ($fitted.l -eq -900 -and $fitted.t -eq 30 -and $fitted.r -eq -100 -and $fitted.b -eq 580) 'clamp window to offset work area'
Write-Output 'PASS: receipt stderr filter, output budget, body geometry and work area'

# CB_ERR can look nonnegative in a pointer-sized result. Matching two errors
# is not a successful pick, and a valid index alone does not identify the row.
Check (![WinSmoke]::ValidPickerIndex(-1,42)) 'signed CB_ERR'
Check (![WinSmoke]::ValidPickerIndex(4294967295L,42)) 'widened CB_ERR'
Check (![WinSmoke]::ValidPickerIndex(42,42)) 'past last item'
Check (![WinSmoke]::ValidPickerIndex(0,0)) 'empty combo'
Check ([WinSmoke]::ValidPickerIndex(0,1)) 'first item is not failure'
Check ([WinSmoke]::ValidPickerIndex(41,42)) 'last valid item'
Check ([WinSmoke]::PickerReadback(41,41,'row','row')) 'same index and label'
Check (![WinSmoke]::PickerReadback(41,40,'row','row')) 'selection changed'
Check (![WinSmoke]::PickerReadback(41,41,'ROW','row')) 'index reused for another label'
Check (![WinSmoke]::PickerReadback(-1,-1,'row','row')) 'two errors cannot certify selection'
Check ([WinSmoke]::InspectorBody("header`r`n🦀`r`n`r`n",'🦀')) 'complete fixture body'
foreach ($bad in "header`r`nprefix 🦀`r`n`r`n", "header`r`n🦀 extra`r`n`r`n", "header`r`n🦀`r`n`r`nother`r`n`r`n", "🦀`r`n`r`n") {
    Check (![WinSmoke]::InspectorBody($bad,'🦀')) 'reject a substring, label or multiple bodies'
}

# Load the actual polling functions without starting the Windows client or fixture.
$smoke = [System.Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/smoke.ps1", [ref]$null, [ref]$null)
foreach ($name in 'Wait-For','Wait-BodyReceipt') {
    $fn = $smoke.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -ceq $name }
    . ([scriptblock]::Create($fn.Extent.Text))
}

function Invoke-ReceiptScenario($scenario) {
    $proc = $null
    $state = @{ ready = $true; sleeps = 0 }
    function Get-BodyProbe { [pscustomobject]@{ ready = $state.ready } }
    function Start-Sleep($Milliseconds) {
        $state.sleeps++
        if ($state.sleeps -gt 2) { throw 'unexpected extra poll' }
        if ($scenario -eq 'between') { $state.ready = $state.sleeps -ne 1 }
    }
    function Receipt-Ids {
        if ($state.sleeps -eq 0) { return }
        if ($scenario -eq 'between' -and $state.sleeps -eq 1) { return }
        if ($scenario -eq 'during') { $state.ready = $false }
        42
    }
    try { Wait-BodyReceipt 42; return 'accepted' } catch { return $_.Exception.Message }
}
$stable = Invoke-ReceiptScenario 'stable'
$between = Invoke-ReceiptScenario 'between'
$during = Invoke-ReceiptScenario 'during'
$lost = 'body_42_receipt_readiness_lost'
Check ($stable -ceq 'accepted' -and $between -ceq $lost -and $during -ceq $lost) "delayed receipt: stable=$stable between=$between during=$during"
Write-Output 'PASS: delayed receipt accepted only while ready; rejected loss between polls and during the ID read'

# The hosted smoke may click Yes only for the exact text the user would see.
. "$PSScriptRoot/workspace-smoke.ps1"
Check (Confirmed-Text @('Загрузить файл «памятка.bin»? Папка и аудитория: Книги — Проектный отдел (#project).') 'Загрузить файл «памятка.bin»? Папка и аудитория: Книги — Проектный отдел (#project).') 'exact upload audience'
Check (!(Confirmed-Text @('Папка и аудитория: Книги — Вся организация.') 'Папка и аудитория: Книги — Проектный отдел (#project).')) 'reject a different audience'
Check (!(Confirmed-Text @('Удалить «Памятка»?') 'Удалить «Книги»?')) 'reject a different delete target'
Write-Output 'PASS: native confirmation oracle rejects wrong audiences and targets'

# Earlier authenticated fixture clients can have their own legitimate writes.
# An operation already present before the admin scenario is not GUI evidence.
Check ((Operation-Delta @('user.update','draft.stage') @('user.update','draft.stage') 'draft.stage') -eq 0) 'old draft is not a new upload'
Check ((Operation-Delta @('user.update','draft.stage','items.create','draft.stage') @('user.update','draft.stage') 'draft.stage') -eq 1) 'count only new operations by name'
try { $null=Operation-Delta @('draft.stage') @('user.update','draft.stage') 'user.update'; throw 'truncated_log_accepted' }
catch { Check ($_.Exception.Message -ceq 'workspace_operation_log_replaced') 'reject a truncated or replaced operation log' }
Write-Output 'PASS: admin actions require a new server-observed operation after the employee scenario'

# A missing/replaced HWND must not count as an empty private control or picker.
foreach ($method in 'Read','Number') {
    try {
        if($method -ceq 'Read'){ $null=[WinSmoke]::Read([IntPtr]::Zero) }
        else { $null=[WinSmoke]::Number([IntPtr]::Zero,0x18B) }
        throw 'missing_handle_accepted'
    } catch { Check ($_.Exception.GetBaseException().Message -ceq 'unreadable_native_control') "fail_closed_$method" }
}
# Exercise the real bounded poll, not just the selector on a single complete frame.
. "$PSScriptRoot/native-form.ps1"
function Test-FormPolling($readyAfter) {
    $proc=$null
    $frames=@{ count=0; sleeps=0 }
    function Get-FormSample($kind,$root,$owner,$useAutomation) {
        $frames.count++
        $found=@()
        if($frames.count -eq $readyAfter){$found=@(12,13)}
        [pscustomobject]@{handles=$found; diagnostic="frame_$($frames.count)"; uia='not_used'}
    }
    function Start-Sleep($Milliseconds) {
        $frames.sleeps++
        if($frames.sleeps -ge 3){throw 'probe_budget'}
    }
    try {
        $sample=Wait-FormControls 'login' ([IntPtr]1) ([IntPtr]::Zero) 'login_controls' 6>$null
        return "$($frames.count):$($sample.handles -join ',')"
    } catch {return $_.Exception.Message}
}
Check ((Test-FormPolling 1) -ceq '1:12,13') 'complete first frame'
Check ((Test-FormPolling 3) -ceq '3:12,13') 'incomplete form is retried before any input'
Check ((Test-FormPolling 0) -ceq 'probe_budget') 'no controls cannot authorize input'

& python -B "$PSScriptRoot/test_native_form.py"
if($LASTEXITCODE -ne 0){throw 'native_form_controls_failed'}
foreach ($file in 'smoke.ps1','workspace-smoke.ps1','native-form.ps1') {
    $issues=$null
    $null=[System.Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/$file", [ref]$null, [ref]$issues)
    Check ($issues.Count -eq 0) "parse_$file"
}
Write-Output 'PASS: missing native controls cannot certify an empty view; both desktop scripts parse'

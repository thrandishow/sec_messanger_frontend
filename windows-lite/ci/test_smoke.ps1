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

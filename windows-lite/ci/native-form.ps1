# Read-only automation metadata; never inspect Name, Value or the focused edit.
function Get-FilenameAutomation($dialog,$clientPid) {
    $result=@{ hwnd=0L; status='unavailable' }
    $phase='assembly'
    try {
        Add-Type -AssemblyName UIAutomationClient
        $phase='root'
        $ae=[System.Windows.Automation.AutomationElement]
        $scope=[System.Windows.Automation.TreeScope]::Descendants
        $root=$ae::FromHandle($dialog)
        if($root.Current.ProcessId -ne $clientPid){$result.status='wrong_process'; return $result}
        $hostProperty=[System.Windows.Automation.PropertyCondition]::new($ae::AutomationIdProperty,'FileNameControlHost')
        $phase='host'
        $hosts=$root.FindAll($scope,$hostProperty)
        $result.status="hosts_$($hosts.Count)"
        if($hosts.Count -ne 1){return $result}
        if($hosts[0].Current.ProcessId -ne $clientPid){$result.status='foreign_host'; return $result}
        $editProperty=[System.Windows.Automation.PropertyCondition]::new($ae::ControlTypeProperty,[System.Windows.Automation.ControlType]::Edit)
        $phase='edit'
        $edits=$hosts[0].FindAll([System.Windows.Automation.TreeScope]::Subtree,$editProperty)
        $result.status="edits_$($edits.Count)"
        if($edits.Count -ne 1){return $result}
        $edit=$edits[0].Current
        if($edit.ProcessId -ne $clientPid -or $edit.IsOffscreen -or !$edit.IsEnabled){$result.status='edit_not_actionable'; return $result}
        $result.hwnd=[long]$edit.NativeWindowHandle
        $result.status=if($result.hwnd){'named_edit'}else{'no_edit_hwnd'}
    } catch { $result.status="${phase}_unavailable" }
    return $result
}

function Get-FormSample($kind,[IntPtr]$root,[IntPtr]$owner,$useAutomation) {
    $semantic=0L; $uia='not_used'
    if($kind -cne 'login' -and ![WinSmoke]::Owned($owner,$proc.Id)){throw 'document_owner_changed'}
    $controls=[WinSmoke]::FormControls($root,$proc.Id,$kind -ceq 'login')
    if($kind -ceq 'picker' -and $useAutomation -and $controls[0].owned -and
       $controls[0].cls -eq '#32770' -and $controls[0].parent -eq $owner.ToInt64()) {
        $a=Get-FilenameAutomation $root $proc.Id
        $semantic=$a.hwnd; $uia=$a.status
    }
    $json=ConvertTo-Json -Compress -InputObject ($controls.ToArray())
    $raw=$json | & python -B "$PSScriptRoot/native_form.py" $kind ($owner.ToInt64()) $semantic
    if($LASTEXITCODE -ne 0){throw 'native_form_probe_failed'}
    $sample=$raw | ConvertFrom-Json
    $sample | Add-Member -NotePropertyName uia -NotePropertyValue $uia
    return $sample
}

function Wait-FormControls($kind,[IntPtr]$root,[IntPtr]$owner,$description) {
    $state=@{ n=0; ready=$false; first='none'; last='none'; uia='not_used' }
    try {
        Wait-For {
            $sample=Get-FormSample $kind $root $owner ($state.n -gt 0)
            $state.uia=$sample.uia
            if($state.n -eq 0){$state.first=$sample.diagnostic}
            $state.n++; $state.last=$sample.diagnostic
            if($sample.handles.Count -gt 0){$state.ready=$true; return $sample}
        } $description
    } finally {
        # First failed sample diagnoses a delayed form even if it eventually succeeds.
        if($state.n -gt 1){Write-Host "SMOKE form=$kind first $($state.first)"}
        Write-Host "SMOKE form=$kind samples=$($state.n) ready=$($state.ready) uia=$($state.uia)"
        if(!$state.ready){Write-Host "SMOKE form=$kind last $($state.last)"}
    }
}
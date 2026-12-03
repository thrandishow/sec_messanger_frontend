param([Parameter(Mandatory=$true)][string]$Executable)
$ErrorActionPreference = 'Stop'
Add-Type @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class WinSmoke {
    [DllImport("user32", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32", CharSet=CharSet.Unicode)] static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string cls, string title);
    [DllImport("user32")] public static extern bool ShowWindow(IntPtr w,int how);
    [DllImport("user32")] public static extern bool SetForegroundWindow(IntPtr w);
    [DllImport("user32")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32")] public static extern bool IsIconic(IntPtr w);
    [StructLayout(LayoutKind.Sequential)] struct Rect { public int l,t,r,b; }
    [DllImport("user32")] static extern bool GetWindowRect(IntPtr w,out Rect r);
    [DllImport("user32", CharSet=CharSet.Unicode)] static extern IntPtr CreateWindowEx(int ex,string cls,string title,uint style,int x,int y,int width,int height,IntPtr parent,IntPtr menu,IntPtr instance,IntPtr param);
    [DllImport("user32")] public static extern bool DestroyWindow(IntPtr w);
    public static IntPtr Cover(IntPtr edit) {
        Rect r; if (!GetWindowRect(edit,out r)) throw new Exception("Missing edit rectangle");
        // A narrow topmost window between the five hit-test points; does not take focus.
        IntPtr w=CreateWindowEx(0x08000008,"STATIC","",0x90000004u,r.l+(r.r-r.l)/3,r.t+15,7,23,IntPtr.Zero,IntPtr.Zero,IntPtr.Zero,IntPtr.Zero);
        if(w==IntPtr.Zero) throw new Exception("Cannot create non-activating cover"); return w;
    }
    public static void ShowBody(IntPtr edit,string text) {
        int offset=Read(edit).IndexOf(text,StringComparison.Ordinal); if(offset<0) throw new Exception("Missing body");
        IntPtr line,r; if(Msg(edit,0xC9,(IntPtr)offset,IntPtr.Zero,2,1500,out line)==IntPtr.Zero) throw new Exception("No native body line");
        int delta=line.ToInt32()-2-Number(edit,0xCE).ToInt32();
        if(Msg(edit,0xB6,IntPtr.Zero,(IntPtr)delta,2,1500,out r)==IntPtr.Zero)throw new Exception("Cannot scroll to body");
    }
    public static bool SelectMessage(IntPtr parent,string prefix) {
        foreach(var c in Children(parent,"ComboBox")) {
            IntPtr i,chosen; if(Set(c,0x14C,(IntPtr)(-1),prefix,2,1500,out i)==IntPtr.Zero || i.ToInt64()<0) continue;
            if(Msg(c,0x14E,i,IntPtr.Zero,2,1500,out chosen)!=IntPtr.Zero && chosen==i)return true;
        } return false;
    }
    [DllImport("user32")] public static extern bool IsWindowEnabled(IntPtr w);
    [DllImport("user32")] public static extern bool IsWindowVisible(IntPtr w);
    [DllImport("user32", CharSet=CharSet.Unicode, EntryPoint="SendMessageTimeoutW")] static extern IntPtr Msg(IntPtr w, uint m, IntPtr wp, IntPtr lp, uint flags, uint timeout, out IntPtr result);
    [DllImport("user32", CharSet=CharSet.Unicode, EntryPoint="SendMessageTimeoutW")] static extern IntPtr Get(IntPtr w, uint m, IntPtr wp, StringBuilder text, uint flags, uint timeout, out IntPtr result);
    [DllImport("user32", CharSet=CharSet.Unicode, EntryPoint="SendMessageTimeoutW")] static extern IntPtr Set(IntPtr w, uint m, IntPtr wp, string text, uint flags, uint timeout, out IntPtr result);
    public static IntPtr ByTitle(string title) {return FindWindow(null,title);}
    public static List<IntPtr> Children(IntPtr parent, string cls) {
        var list = new List<IntPtr>(); IntPtr w = IntPtr.Zero;
        while ((w = FindWindowEx(parent,w,cls,null)) != IntPtr.Zero) list.Add(w);
        return list;
    }
    public static IntPtr Number(IntPtr w, uint msg) {
        IntPtr result; Msg(w,msg,IntPtr.Zero,IntPtr.Zero,2,1500,out result); return result;
    }
    public static void Text(IntPtr w, string text) {
        IntPtr r; if (Set(w,12,IntPtr.Zero,text,2,1500,out r)==IntPtr.Zero) throw new Exception("WM_SETTEXT timed out");
    }
    public static string Read(IntPtr w) {
        var buf=new StringBuilder(8192); IntPtr r; Get(w,13,(IntPtr)buf.Capacity,buf,2,1500,out r); return buf.ToString();
    }
}
'@
function Wait-For($Condition, $Description) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        if ($proc -and $proc.HasExited) {throw "Client exited: $($proc.ExitCode) while waiting for $Description"}
        $result = & $Condition
        if ($result) { return $result }
        Start-Sleep -Milliseconds 150
    } until ($watch.Elapsed.TotalSeconds -gt 25)
    foreach ($title in @('Шифр-связь — Вход','Шифр-связь — qa_user')) {
        $w=[WinSmoke]::ByTitle($title)
        if ($w -ne [IntPtr]::Zero) {
            foreach ($label in [WinSmoke]::Children($w,'Static')) {Write-Host ([WinSmoke]::Read($label))}
        }
    }
    throw "Timeout: $Description"
}
function Click-Button($Parent, $Label) {
    $b = Wait-For {
        foreach ($child in [WinSmoke]::Children($Parent,'Button')) {
            if ([WinSmoke]::IsWindowEnabled($child) -and [WinSmoke]::Read($child) -eq $Label) {return $child}
        }
    } "button $Label"
    $null = [WinSmoke]::Number($b,0xF5)
}
function Visible-Window($Title) {
    $w=[WinSmoke]::ByTitle($Title)
    if ($w -ne [IntPtr]::Zero -and [WinSmoke]::IsWindowVisible($w)) {return $w}
}
# Files are private to this loopback test; stale records must never satisfy an assertion.
$env:SHIFR_FIXTURE_DIR = Join-Path $env:RUNNER_TEMP ("shifr-smoke-" + [Guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory $env:SHIFR_FIXTURE_DIR
$log = Join-Path $env:SHIFR_FIXTURE_DIR 'receipts.jsonl'
function Receipt-Ids {
    if (Test-Path $log) { foreach ($line in Get-Content $log) { (ConvertFrom-Json $line).ids } }
}
function Assert-Ids([int[]]$expected) {
    $actual = @(Receipt-Ids)
    if (($actual -join ',') -ne ($expected -join ',')) {throw "Expected reads [$expected], received [$actual]"}
}
function Focus-Window($w) {
    $null=[WinSmoke]::ShowWindow($w,9) # SW_RESTORE
    $null=[WinSmoke]::SetForegroundWindow($w)
    $null=Wait-For { [WinSmoke]::GetForegroundWindow() -eq $w -and ![WinSmoke]::IsIconic($w) } 'real foreground window on an interactive desktop'
}
$fixture = Start-Process python -ArgumentList 'ci/fixture.py' -PassThru -NoNewWindow
$proc = $null
try {
    $portPath = Join-Path $env:SHIFR_FIXTURE_DIR 'shifr-test-port'
    $port = Wait-For { if (Test-Path $portPath) { Get-Content $portPath } } 'loopback TLS fixture'
    # Isolate preferences from the runner profile. No certificate is installed globally.
    $env:LOCALAPPDATA = Join-Path $env:RUNNER_TEMP 'shifr-client-profile'
    $pref = Join-Path $env:LOCALAPPDATA 'ShifrSvyazLite'
    New-Item -Force -ItemType Directory $pref | Out-Null
    @{address="127.0.0.1:$port";nickname='qa_user';ca_file=(Join-Path $env:SHIFR_FIXTURE_DIR 'shifr-test-ca.crt')} |
        ConvertTo-Json | Set-Content -Encoding utf8NoBOM (Join-Path $pref 'connection.json')
    $proc = Start-Process $Executable -PassThru
    $login = Wait-For { Visible-Window 'Шифр-связь — Вход' } 'login window'
    $password = Wait-For {
        foreach ($edit in [WinSmoke]::Children($login,'Edit')) {
            if ([WinSmoke]::Number($edit,0xD2) -ne [IntPtr]::Zero) {return $edit}
        }
    } 'native password field'
    [WinSmoke]::Text($password,'fixture-password')
    Click-Button $login 'Войти'
    $chat = Wait-For { Visible-Window 'Шифр-связь — qa_user' } 'authenticated chat window'
    function Find-Text($text) {
        foreach ($edit in [WinSmoke]::Children($chat,'Edit')) {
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
    $cover=[WinSmoke]::Cover($history)
    try {
        [WinSmoke]::ShowBody($history,'Test history')
        if ([WinSmoke]::GetForegroundWindow() -ne $chat) {throw 'Overlay unexpectedly took foreground'}
        Start-Sleep -Milliseconds 1500
        Assert-Ids @()
    } finally { $null=[WinSmoke]::DestroyWindow($cover) }
    $null=Wait-For { @(Receipt-Ids) -contains 42 } 'automatic read of visible bottom body'
    Assert-Ids @(42) # Old body #1 is above the viewport; intervening messages are our own.
    if (![WinSmoke]::SelectMessage($chat,'#1 ·')) {throw 'Cannot select offscreen message in the picker'}
    Start-Sleep -Milliseconds 1200
    Assert-Ids @(42) # A picker label is not a displayed message body.
    Click-Button $chat 'Сведения…'
    $panel=Wait-For { Visible-Window 'Сведения о сообщении' } 'inspector'
    Focus-Window $panel
    $null=Wait-For { @(Receipt-Ids) -contains 1 } 'automatic read of the inspector body'
    Assert-Ids @(42,1)
    Click-Button $panel 'Закрыть'
    $compose = Wait-For {
        foreach ($edit in [WinSmoke]::Children($chat,'Edit')) {
            # The composer enforces the server's 350-byte text limit again before sending.
            if ([WinSmoke]::Number($edit,0xD5).ToInt64() -eq 350 -and [WinSmoke]::IsWindowEnabled($edit)) {return $edit}
        }
    } 'composer enabled after WSS join'
    [WinSmoke]::Text($compose,'Rust smoke echo')
    Click-Button $chat 'Отправить'
    $null = Wait-For { Find-Text 'Rust smoke echo' } 'WSS server echo'
    $null = Wait-For { [WinSmoke]::Read($compose) -eq '' } 'draft cleared after confirmation'
    $proc.Refresh()
    Write-Host ("CHAT_WORKING_SET_BYTES=" + $proc.WorkingSet64)
    Write-Host ("CHAT_PRIVATE_BYTES=" + $proc.PrivateMemorySize64)
    Click-Button $chat 'Выйти'
    $null = Wait-For { Visible-Window 'Шифр-связь — Вход' } 'logout'
    Assert-Ids @(42,1)
    Write-Host 'PASS: TLS/WSS, selective focused transcript and inspector receipts, minimized and non-activating cover suppressed, send/confirmation, logout'
} finally {
    if ($proc -and !$proc.HasExited) { Stop-Process -Id $proc.Id }
    if (!$fixture.HasExited) { Stop-Process -Id $fixture.Id }
}

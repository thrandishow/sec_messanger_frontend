# The Rust producer emits two enums, never arbitrary values. Fail closed on new
# codes until reviewed here; a prefix or an identifier-shaped payload is not enough.
function Select-ReceiptDiagnostics([string[]]$Lines) {
    $stages = 'Setup','Clock','Ui','Worker'
    $codes = -split @'
Handle Watch TimerHook SessionHook PowerHook TimerStart Ready Tick PowerUnknown PowerNotOn
Scope Directory Borrowed QueueBusy Map MapText Panel Foreground Parent Visibility Enabled Cloak Process
DesktopQuery DesktopInput SessionQuery SessionInactive GuiQuery GuiActive GuiCapture GuiMode Paint
EditStyle FormatReply EditBounds TopBounds Monitor TopCover ChildCover Dpi PhysicalHit LogicalHit
NoCandidates TextLimit TextLength VisibleRange BodyRange CharPosition LineBounds CharHit LineProof
FrameChanged ViewChanged Dwell Dispatch DispatchFailed Offline LeaseStale LeaseMismatch Delivered Submit SubmitFailed Submitted
'@
    $Lines | Where-Object {
        $_ -cmatch '\ASHIFR_QA_RECEIPTS ([A-Za-z]+) ([A-Za-z]+)\z' -and
            $stages -ccontains $Matches[1] -and $codes -ccontains $Matches[2]
    } | Select-Object -Last 24
}

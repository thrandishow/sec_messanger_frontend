//! QA-only stderr. No dynamic payloads, global history or receipt data are accepted.
use std::{
    collections::BTreeMap,
    ffi::OsStr,
    io::Write,
    sync::{Mutex, OnceLock},
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Stage {
    Setup,
    Clock,
    Ui,
    Worker,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Code {
    Handle,
    Watch,
    TimerHook,
    SessionHook,
    PowerHook,
    TimerStart,
    Ready,
    Tick,
    PowerUnknown,
    PowerNotOn,
    Scope,
    Directory,
    Borrowed,
    QueueBusy,
    Map,
    MapText,
    Panel,
    Foreground,
    Parent,
    Visibility,
    Enabled,
    Cloak,
    Process,
    DesktopQuery,
    DesktopInput,
    SessionQuery,
    SessionInactive,
    GuiQuery,
    GuiActive,
    GuiCapture,
    GuiMode,
    Paint,
    EditStyle,
    FormatReply,
    EditBounds,
    TopBounds,
    Monitor,
    TopCover,
    ChildCover,
    Dpi,
    PhysicalHit,
    LogicalHit,
    NoCandidates,
    TextLimit,
    TextLength,
    VisibleRange,
    BodyRange,
    CharPosition,
    LineBounds,
    CharHit,
    LineProof,
    FrameChanged,
    ViewChanged,
    Dwell,
    Dispatch,
    DispatchFailed,
    Offline,
    LeaseStale,
    LeaseMismatch,
    Delivered,
    Submit,
    SubmitFailed,
    Submitted,
}

#[derive(Default)]
struct State {
    last: BTreeMap<Stage, Code>,
    counts: BTreeMap<(Stage, Code), u8>,
}
struct Trace(Option<Mutex<State>>);
impl Trace {
    fn new(flag: Option<&OsStr>) -> Self {
        Self((flag == Some(OsStr::new("1"))).then(Mutex::default))
    }
    fn record(&self, stage: Stage, code: Code, mut out: impl Write) {
        let Some(state) = &self.0 else { return };
        let Ok(mut state) = state.lock() else { return };
        if state.last.insert(stage, code) == Some(code) {
            return;
        }
        // A flapping early gate cannot consume the budget for a later gate.
        let count = state.counts.entry((stage, code)).or_default();
        if *count < 4 {
            *count += 1;
            let _ = writeln!(out, "SHIFR_QA_RECEIPTS {stage:?} {code:?}");
        }
    }
}
pub fn record(stage: Stage, code: Code) {
    static QA: OnceLock<Trace> = OnceLock::new();
    let qa = QA.get_or_init(|| Trace::new(std::env::var_os("SHIFR_QA_RECEIPTS").as_deref()));
    if qa.0.is_some() {
        qa.record(stage, code, std::io::stderr());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trace_requires_exact_opt_in_and_bounds_each_stage_reason() {
        for value in [None, Some("0"), Some("true"), Some(" 1"), Some("1")] {
            let mut out = Vec::new();
            let trace = Trace::new(value.map(std::ffi::OsStr::new));
            for _ in 0..100 {
                trace.record(Stage::Ui, Code::Foreground, &mut out);
                trace.record(Stage::Ui, Code::Foreground, &mut out);
                trace.record(Stage::Worker, Code::Foreground, &mut out);
                trace.record(Stage::Ui, Code::Dwell, &mut out);
            }
            trace.record(Stage::Worker, Code::Submitted, &mut out);
            if value != Some("1") {
                assert!(out.is_empty());
                continue;
            }
            let lines = String::from_utf8(out).unwrap();
            let prefix = "SHIFR_QA_RECEIPTS ";
            assert_eq!(lines.lines().count(), 10);
            for (code, count) in [
                ("Ui Foreground", 4),
                ("Ui Dwell", 4),
                ("Worker Foreground", 1),
                ("Worker Submitted", 1),
            ] {
                assert_eq!(
                    lines
                        .lines()
                        .filter(|l| l.strip_prefix(prefix) == Some(code))
                        .count(),
                    count
                );
            }
        }
    }
}

use crate::model::Letter;

pub const MAX_ID: i64 = 9_007_199_254_740_991;
pub const BATCH: usize = 8;
pub fn valid_batch(ids: &[i64]) -> bool {
    !ids.is_empty()
        && ids.len() <= BATCH
        && ids
            .iter()
            .enumerate()
            .all(|(i, id)| (1..=MAX_ID).contains(id) && !ids[..i].contains(id))
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Body {
    pub id: i64,
    pub start: usize,
    pub end: usize,
}
#[derive(Default)]
pub struct Transcript {
    pub text: String,
    pub bodies: Vec<Body>,
}
#[derive(Default)]
pub struct DisplayMap {
    revision: u64,
    pub len: usize,
    bodies: Vec<Body>,
}
impl DisplayMap {
    pub fn spans(&self, revision: u64) -> Option<&[Body]> {
        (self.revision == revision && !self.bodies.is_empty()).then_some(&self.bodies)
    }
}
impl Transcript {
    // Bind only after the actual Unicode EDIT accepted exactly this text.
    pub fn bind(self, revision: u64, exact: bool) -> DisplayMap {
        DisplayMap {
            revision,
            len: self.text.encode_utf16().count(),
            bodies: if exact { self.bodies } else { Vec::new() },
        }
    }
    pub fn render<'a>(rows: impl IntoIterator<Item = &'a Letter>, me: &str) -> Self {
        let mut d = Self::default();
        let mut units = 0;
        for m in rows {
            let time = m.time.get(..16).unwrap_or(&m.time).replace('T', " ");
            let head = format!("{}  ·  {} UTC\r\n", m.from, time);
            let body = m
                .text
                .replace("\r\n", "\n")
                .replace('\r', "\n")
                .replace('\n', "\r\n");
            let start = units + head.encode_utf16().count();
            let end = start + body.encode_utf16().count();
            d.text.push_str(&head);
            d.text.push_str(&body);
            d.text.push_str("\r\n\r\n");
            // Do not treat formatting-only strings or directional overrides as visible content.
            let ink = m.text.chars().any(|c| {
                c.is_alphanumeric()
                    || c.is_ascii_punctuation()
                    || matches!(c,'\u{2190}'..='\u{2bff}'|'\u{1f000}'..='\u{1faff}')
            });
            let ambiguous = m.text.chars().any(|c| {
                (c.is_control() && !matches!(c, '\r' | '\n'))
                    || matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}')
            });
            if !me.is_empty()
                && !m.from.trim().is_empty()
                && !m.from.eq_ignore_ascii_case(me)
                && (1..=MAX_ID).contains(&m.id)
                && ink
                && !ambiguous
            {
                d.bodies.push(Body {
                    id: m.id,
                    start,
                    end,
                });
            }
            units = end + 4;
        }
        d
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Rect {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
}
impl Rect {
    pub fn valid(self) -> bool {
        self.left < self.right && self.top < self.bottom
    }
    pub fn contains(self, r: Self) -> bool {
        self.valid()
            && r.valid()
            && self.left <= r.left
            && self.top <= r.top
            && r.right <= self.right
            && r.bottom <= self.bottom
    }
    pub fn intersects(self, r: Self) -> bool {
        self.left < r.right && r.left < self.right && self.top < r.bottom && r.top < self.bottom
    }
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Lines {
    pub first: (i32, i32),
    pub end: (i32, i32),
    pub next: (i32, i32),
    pub first_hit: usize,
    pub end_hit: usize,
}
impl Lines {
    pub fn complete(self, b: &Body, view: Rect) -> bool {
        let within = |x: i32| view.left <= x && x < view.right;
        view.valid()
            && b.start < b.end
            && self.first_hit == b.start
            && self.end_hit == b.end
            && within(self.first.0)
            && within(self.end.0)
            && (self.first.1 != self.end.1 || self.first.0 != self.end.0)
            && view.top <= self.first.1
            && self.first.1 <= self.end.1
            && self.end.1 < self.next.1
            && self.next.1 <= view.bottom
    }
}

use std::time::{Duration, Instant};
// A stalled UI/timer is not evidence that intervening frames were visible.
pub struct Dwell<T> {
    last: Option<(T, Instant, Instant)>,
}
impl<T> Default for Dwell<T> {
    fn default() -> Self {
        Self { last: None }
    }
}
impl<T: PartialEq> Dwell<T> {
    pub fn observe(&mut self, now: Instant, proof: Option<T>) -> bool {
        let Some(proof) = proof else {
            self.last = None;
            return false;
        };
        let start = match &self.last {
            Some((old, start, prev))
                if old == &proof
                    && now.saturating_duration_since(*prev) <= Duration::from_millis(450) =>
            {
                *start
            }
            _ => now,
        };
        self.last = Some((proof, start, now));
        now.saturating_duration_since(start) >= Duration::from_millis(800)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Evidence {
    pub edit: usize,
    pub screen: Rect,
    pub format: Rect,
    pub first_line: usize,
    pub bodies: Vec<(Body, Lines)>,
}
pub struct Lease {
    pub epoch: u64,
    pub sample: Evidence,
    pub issued: Instant,
}
impl Lease {
    pub fn expired(&self, now: Instant) -> bool {
        now.saturating_duration_since(self.issued) > Duration::from_millis(400)
    }
    pub fn valid(&self, epoch: u64, now: Instant, fresh: Option<&Evidence>) -> bool {
        self.epoch == epoch
            && !self.expired(now)
            && fresh == Some(&self.sample)
            && !self.sample.bodies.is_empty()
    }
}

// Do not compare rounded, DPI-virtualized cover rectangles with native edit pixels.
pub fn same_pixel(logical: (i32, i32), physical: Option<(i32, i32)>) -> bool {
    physical == Some(logical)
}

pub fn clear_of(view: Rect, covers: impl IntoIterator<Item = Option<Rect>>) -> bool {
    view.valid()
        && covers.into_iter().all(|r| {
            r.is_some_and(|r| {
                r.left <= r.right && r.top <= r.bottom && (!r.valid() || !view.intersects(r))
            })
        })
}

// One queued/in-flight HTTP operation, even when the user changes chats faster than the worker.
#[derive(Default)]
pub struct ReadQueue {
    seq: u64,
    view: u64,
    pending: Option<(u64, u64)>,
    seen: std::collections::HashSet<i64>,
    retry_after: Option<Instant>,
}
impl ReadQueue {
    pub fn change_view(&mut self) {
        self.view = self.view.wrapping_add(1);
        self.seen.clear();
        self.retry_after = None;
    }
    pub fn seen(&self, id: i64) -> bool {
        self.seen.contains(&id)
    }
    pub fn retain(&mut self, keep: impl Fn(i64) -> bool) {
        self.seen.retain(|id| keep(*id));
    }
    pub fn available(&self, t: Instant) -> bool {
        self.pending.is_none() && self.retry_after.is_none_or(|at| at <= t)
    }
    pub fn begin(&mut self, t: Instant) -> Option<u64> {
        if !self.available(t) {
            return None;
        }
        self.seq = self.seq.wrapping_add(1);
        self.pending = Some((self.seq, self.view));
        Some(self.seq)
    }
    pub fn finish(&mut self, ticket: u64, result: Result<Vec<i64>, String>, now: Instant) {
        let Some((id, view)) = self.pending else {
            return;
        };
        if ticket != id {
            return;
        }
        self.pending = None;
        if view == self.view {
            match result {
                Ok(ids) => self.seen.extend(ids),
                Err(_) => self.retry_after = Some(now + Duration::from_secs(8)),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn full_body_requires_unambiguous_native_character_hits_and_unclipped_lines() {
        let span = Body {
            id: 10,
            start: 40,
            end: 49,
        };
        let view = Rect {
            left: 2,
            top: 2,
            right: 152,
            bottom: 62,
        };
        let ok = Lines {
            first: (2, 13),
            end: (67, 29),
            next: (2, 45),
            first_hit: 40,
            end_hit: 49,
        };
        assert!(ok.complete(&span, view)); // wrapped body, complete last row
        for bad in [
            Lines {
                first: (2, -1),
                ..ok
            },
            Lines {
                next: (2, 63),
                ..ok
            },
            Lines {
                end: (154, 29),
                ..ok
            },
            Lines {
                first_hit: 39,
                ..ok
            },
            Lines { end_hit: 48, ..ok },
            Lines {
                next: (2, 29),
                ..ok
            },
            Lines {
                first: (2, 50),
                ..ok
            },
        ] {
            assert!(!bad.complete(&span, view));
        }
        assert!(!ok.complete(&span, Rect { bottom: 0, ..view }));
    }
    #[test]
    fn dwell_restarts_on_unknown_hidden_scroll_rerender_switch_and_delayed_timer() {
        use std::time::{Duration, Instant};
        let t = Instant::now();
        let mut d = Dwell::default();
        let certain = Some((1u64, vec![42]));
        let other = Some((2u64, vec![42]));
        let at = |ms| t + Duration::from_millis(ms);
        assert!(!d.observe(at(0), certain.clone()));
        assert!(!d.observe(at(200), certain.clone()));
        assert!(!d.observe(at(400), None));
        assert!(!d.observe(at(600), certain.clone()));
        assert!(!d.observe(at(800), other.clone()));
        assert!(!d.observe(at(1000), other.clone()));
        assert!(!d.observe(at(1600), other.clone())); // no proof of intervening dwell
        for ms in [1800, 2000, 2200] {
            assert!(!d.observe(at(ms), other.clone()));
        }
        assert!(d.observe(at(2400), other.clone()));
        assert!(!d.observe(at(2420), Some((2, vec![43]))));
    }
    #[test]
    fn queued_geometry_is_not_a_permission_after_cover_scroll_switch_or_timeout() {
        let t = Instant::now();
        let v = Evidence {
            edit: 4,
            screen: Rect {
                left: 10,
                top: 8,
                right: 140,
                bottom: 100,
            },
            format: Rect {
                left: 1,
                top: 1,
                right: 121,
                bottom: 88,
            },
            first_line: 2,
            bodies: vec![(
                Body {
                    id: 2,
                    start: 7,
                    end: 14,
                },
                Lines {
                    first: (2, 8),
                    end: (45, 8),
                    next: (2, 24),
                    first_hit: 7,
                    end_hit: 14,
                },
            )],
        };
        let lease = Lease {
            epoch: 3,
            sample: v.clone(),
            issued: t,
        };
        assert!(lease.valid(3, t, Some(&v)));
        assert!(!lease.valid(3, t, None)); // hidden, obscured, locked or uncertain geometry
        assert!(!lease.valid(4, t, Some(&v))); // includes A -> B -> A and re-login with same message IDs
        let mut moved = v.clone();
        moved.first_line += 1;
        assert!(!lease.valid(3, t, Some(&moved)));
        assert!(!lease.valid(3, t + Duration::from_secs(2), Some(&v)));
    }
    #[test]
    fn any_overlap_even_between_hit_test_points_or_missing_geometry_vetoes_reads() {
        let v = Rect {
            left: 10,
            top: 15,
            right: 110,
            bottom: 95,
        };
        let outside = Rect {
            left: 0,
            top: 5,
            right: 10,
            bottom: 99,
        };
        let narrow = Rect {
            left: 15,
            top: 64,
            right: 16,
            bottom: 66,
        };
        assert!(clear_of(v, [Some(outside)]));
        assert!(!clear_of(v, [Some(outside), Some(narrow)]));
        assert!(!clear_of(v, [None]));
        assert!(!clear_of(Rect::default(), []));
    }
    #[test]
    fn one_in_flight_across_room_switches_and_only_matching_ack_deduplicates_visible_ids() {
        let t = Instant::now();
        let mut q = ReadQueue::default();
        let a = q.begin(t).unwrap();
        q.change_view();
        assert!(q.begin(t).is_none());
        q.finish(a, Ok(vec![42]), t);
        assert!(!q.seen(42));
        let b = q.begin(t).unwrap();
        q.finish(a, Ok(vec![88]), t);
        assert!(q.begin(t).is_none());
        q.finish(b, Ok(vec![43, 44]), t);
        assert!(q.seen(43) && q.seen(44) && !q.seen(88));
        q.retain(|id| id == 44);
        assert!(!q.seen(43));
        assert!(q.seen(44));
        let c = q.begin(t).unwrap();
        q.finish(c, Err("offline".into()), t);
        assert!(q.begin(t + Duration::from_secs(3)).is_none());
        assert!(q.begin(t + Duration::from_secs(30)).is_some());
    }
    #[test]
    fn multiline_unicode_maps_displayed_crlf_and_unexpected_native_edits_disable_the_map() {
        let rows = [
            msg(7, "bob", "🦀\r\nпривет\n尾"),
            msg(8, "", "unknown sender"),
            msg(9, "bob", "\u{200b}"),
            msg(10, "bob", "a\0b"),
        ];
        let doc = Transcript::render(&rows, "me");
        let wide: Vec<_> = doc.text.encode_utf16().collect();
        assert_eq!(doc.bodies.len(), 1);
        let span = &doc.bodies[0];
        assert_eq!(
            String::from_utf16(&wide[span.start..span.end]).unwrap(),
            "🦀\r\nпривет\r\n尾"
        );
        let map = doc.bind(10, true);
        assert!(map.spans(10).is_some());
        assert!(map.spans(11).is_none());
        assert!(
            Transcript::render(&rows, "me")
                .bind(10, false)
                .spans(10)
                .is_none()
        );
        let flat = Body {
            id: 1,
            start: 1,
            end: 3,
        };
        let view = Rect {
            left: 0,
            top: 0,
            right: 100,
            bottom: 40,
        };
        assert!(
            !Lines {
                first: (2, 1),
                end: (2, 1),
                next: (2, 12),
                first_hit: 1,
                end_hit: 3
            }
            .complete(&flat, view)
        );
    }
    #[test]
    fn uncertain_or_virtualized_screen_coordinates_do_not_certify_an_uncovered_edit() {
        assert!(same_pixel((32, 17), Some((32, 17))));
        assert!(!same_pixel((32, 17), Some((48, 26))));
        assert!(!same_pixel((-25, 17), None));
    }
    fn msg(id: i64, from: &str, text: &str) -> crate::model::Letter {
        serde_json::from_value(
            serde_json::json!({"id":id,"from":from,"text":text,"time":"2026-03-04T12:06:13Z"}),
        )
        .unwrap()
    }
    #[test]
    fn utf16_maps_exact_body_not_author_time_padding_or_own_and_synthetic_messages() {
        let rows = [
            msg(8, "me", "mine 🐈"),
            msg(-2, "bob", "fake"),
            msg(0, "bob", "temporary"),
            msg(9, "bob", "я🙂!"),
            msg(10, "bob", "tail"),
        ];
        let doc = Transcript::render(rows.iter(), "me");
        let wide: Vec<_> = doc.text.encode_utf16().collect();
        assert_eq!(doc.bodies.iter().map(|b| b.id).collect::<Vec<_>>(), [9, 10]);
        for (span, expected) in doc.bodies.iter().zip(["я🙂!", "tail"]) {
            assert_eq!(
                String::from_utf16(&wide[span.start..span.end]).unwrap(),
                expected
            );
            assert_eq!(&wide[span.start - 2..span.start], &[13, 10]);
            assert_eq!(&wide[span.end..span.end + 4], &[13, 10, 13, 10]);
        }
        assert_eq!(doc.bodies[0].end - doc.bodies[0].start, 4);
        assert!(
            Transcript::render([&msg(9_007_199_254_740_992, "bob", "bad")], "me")
                .bodies
                .is_empty()
        );
    }
}

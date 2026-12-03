use crate::model::Contact;
use serde::Deserialize;

pub const EMOJI: &[&str] = &[
    "👍", "❤️", "😂", "🎉", "😮", "😢", "🙏", "👎", "🔥", "👀", "✅", "🤔",
];

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Activity {
    pub id: i64,
    pub read_count: u64,
    pub read_by_me: bool,
    pub reactions: Vec<Reaction>,
}
#[derive(Debug, Deserialize)]
pub struct Reaction {
    pub emoji: String,
    pub count: u64,
    pub mine: bool,
}
#[derive(Debug, Deserialize)]
pub struct ActivityDetail {
    pub readers: Vec<Reader>,
    pub reactions: Vec<ReactionUsers>,
}
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Reader {
    pub nickname: String,
    pub read_at: String,
}
#[derive(Debug, Deserialize)]
pub struct ReactionUsers {
    pub emoji: String,
    pub users: Vec<Contact>,
}

impl Activity {
    pub fn desired_reaction(&self, emoji: &str) -> Option<bool> {
        EMOJI
            .contains(&emoji)
            .then(|| !self.reactions.iter().any(|r| r.emoji == emoji && r.mine))
    }
    pub fn read_on_click(
        &self,
        displayed: i64,
        author: &str,
        me: &str,
        foreground: bool,
    ) -> Option<i64> {
        (foreground && self.id > 0 && self.id == displayed && !self.read_by_me && author != me)
            .then_some(self.id)
    }
}

impl ActivityDetail {
    pub fn describe(&self, a: &Activity) -> String {
        use std::fmt::Write;
        let mut text = format!("Прочитали: {}\r\n", a.read_count);
        for r in &self.readers {
            let _ = write!(text, "{} · {}\r\n", r.nickname, r.read_at);
        }
        text.push_str("\r\nРеакции:");
        if a.reactions.is_empty() {
            text.push_str(" нет");
        }
        for r in &a.reactions {
            let names = self
                .reactions
                .iter()
                .find(|g| g.emoji == r.emoji)
                .map(|g| {
                    g.users
                        .iter()
                        .map(|u| u.nickname.as_str())
                        .collect::<Vec<_>>()
                        .join(", ")
                })
                .unwrap_or_default();
            let _ = write!(text, "\r\n{} ({}): {}", r.emoji, r.count, names);
        }
        text
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reactions_use_my_state_and_details_show_names_and_first_read_times() {
        let a: Activity = serde_json::from_value(
            serde_json::json!({"id":9,"readCount":1,"readByMe":false,"reactions":[
            {"emoji":"👍","count":2,"mine":true},{"emoji":"🎉","count":1,"mine":false}]}),
        )
        .unwrap();
        assert_eq!(a.desired_reaction("👍"), Some(false));
        assert_eq!(a.desired_reaction("🎉"), Some(true));
        assert_eq!(a.desired_reaction("❤️"), Some(true));
        assert_eq!(a.desired_reaction("other"), None);
        let d: ActivityDetail = serde_json::from_value(
            serde_json::json!({"readers":[{"nickname":"bob","readAt":"2026-01-02T03:04:05.001Z"}],
            "reactions":[{"emoji":"👍","users":[{"nickname":"bob"},{"nickname":"me"}]}]}),
        )
        .unwrap();
        let text = d.describe(&a);
        for expected in [
            "Прочитали: 1",
            "bob · 2026-01-02T03:04:05.001Z",
            "👍 (2)",
            "bob, me",
        ] {
            assert!(text.contains(expected), "{text}");
        }
    }

    #[test]
    fn a_read_click_can_only_confirm_the_displayed_foreground_non_author_message() {
        let mut a: Activity = serde_json::from_value(
            serde_json::json!({"id":99,"readCount":0,"readByMe":false,"reactions":[]}),
        )
        .unwrap();
        assert_eq!(a.read_on_click(99, "bob", "me", true), Some(99));
        assert_eq!(
            a.read_on_click(99, "bob", "me", false),
            None,
            "hidden, minimized or background"
        );
        assert_eq!(
            a.read_on_click(98, "bob", "me", true),
            None,
            "a different message is displayed"
        );
        assert_eq!(
            a.read_on_click(99, "me", "me", true),
            None,
            "the author is not a reader"
        );
        a.read_by_me = true;
        assert_eq!(
            a.read_on_click(99, "bob", "me", true),
            None,
            "already recorded"
        );
    }
}

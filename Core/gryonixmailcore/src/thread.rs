//! Grouping a flat list of messages into conversations.
//!
//! RFC 5322 gives every message an id and every reply a chain of the ids it
//! answers. Two messages belong together when those chains touch — including
//! when they touch through a message we do not have, which is the common case
//! for a reply to something that was deleted or lives in another folder.
//!
//! A subject alone never joins anything: that is how unrelated mail called
//! "Re: hello" ends up in one conversation. It only helps a reply whose chain
//! leads nowhere — some servers give a sent letter a new id on its way out, and
//! some programs write no chain at all — and then only between the same two
//! people, see `join_by_subject`.

use std::collections::{HashMap, HashSet};

use crate::model::{MessageHeader, MessageSort, MessageThread};

/// Order conversations the way the sort button asks. A conversation takes the
/// values of what it is made of: its newest message's date, whether anything in
/// it is unread or flagged, whether any message carries an attachment.
pub fn sort(threads: &mut [MessageThread], by: MessageSort) {
    let sender = |t: &MessageThread| -> String {
        t.messages
            .first()
            .map(|m| if m.from_name.is_empty() { m.from_addr.clone() } else { m.from_name.clone() })
            .unwrap_or_default()
            .to_lowercase()
    };
    match by {
        MessageSort::DateNewest => threads.sort_by(|a, b| b.date_unix.cmp(&a.date_unix)),
        MessageSort::DateOldest => threads.sort_by(|a, b| a.date_unix.cmp(&b.date_unix)),
        MessageSort::Sender => threads
            .sort_by(|a, b| sender(a).cmp(&sender(b)).then(b.date_unix.cmp(&a.date_unix))),
        MessageSort::Subject => threads.sort_by(|a, b| {
            a.subject.to_lowercase().cmp(&b.subject.to_lowercase()).then(b.date_unix.cmp(&a.date_unix))
        }),
        MessageSort::UnreadFirst => threads.sort_by(|a, b| {
            (b.unread > 0).cmp(&(a.unread > 0)).then(b.date_unix.cmp(&a.date_unix))
        }),
        MessageSort::FlaggedFirst => {
            threads.sort_by(|a, b| b.flagged.cmp(&a.flagged).then(b.date_unix.cmp(&a.date_unix)))
        }
        MessageSort::AttachmentsFirst => threads.sort_by(|a, b| {
            b.has_attachments.cmp(&a.has_attachments).then(b.date_unix.cmp(&a.date_unix))
        }),
    }
}

/// Group headers into threads. Input is expected newest first; output is too,
/// ordered by each thread's newest message, and every thread's own messages
/// are newest first.
pub fn group(headers: Vec<MessageHeader>) -> Vec<MessageThread> {
    let mut sets = DisjointSets::new(headers.len());

    // Any id ever mentioned — a message's own, or one it answers — maps to the
    // first message that mentioned it. Everything that mentions it afterwards
    // joins that set, so a reply to a message we do not have still finds its
    // siblings.
    let mut seen: HashMap<&str, usize> = HashMap::new();
    for (index, header) in headers.iter().enumerate() {
        for id in ids_of(header) {
            match seen.get(id) {
                Some(&other) => sets.union(index, other),
                None => {
                    seen.insert(id, index);
                }
            }
        }
    }

    join_by_subject(&headers, &mut sets);

    // Collect members per root, keeping the input order (newest first).
    let mut members: HashMap<usize, Vec<usize>> = HashMap::new();
    let mut order: Vec<usize> = Vec::new();
    for index in 0..headers.len() {
        let root = sets.find(index);
        members.entry(root).or_insert_with(|| {
            order.push(root);
            Vec::new()
        });
        members.get_mut(&root).unwrap().push(index);
    }

    // `headers` is consumed by index, so take the rows out in one pass rather
    // than cloning them.
    let mut rows: Vec<Option<MessageHeader>> = headers.into_iter().map(Some).collect();
    order
        .into_iter()
        .map(|root| {
            let picked: Vec<MessageHeader> = members[&root]
                .iter()
                .filter_map(|&i| rows[i].take())
                .collect();
            summarise(picked)
        })
        .collect()
}

/// How long before a reply the letter it answers may have been written.
const SUBJECT_REACH: i64 = 60 * 86_400;

/// A reply that names no letter we have goes to the newest earlier letter of the same subject, when the
/// writer of each is among the people of the other. Input newest first.
fn join_by_subject(headers: &[MessageHeader], sets: &mut DisjointSets) {
    let own: HashSet<&str> = headers.iter().map(|h| h.message_id.as_str()).filter(|id| !id.is_empty()).collect();
    let mut by_subject: HashMap<(&str, String), Vec<usize>> = HashMap::new();
    let subjects: Vec<(String, bool)> = headers.iter().map(|h| base_subject(&h.subject)).collect();
    for (index, (base, _)) in subjects.iter().enumerate() {
        if !base.is_empty() {
            by_subject.entry((headers[index].account_id.as_str(), base.clone())).or_default().push(index);
        }
    }
    for (index, header) in headers.iter().enumerate() {
        let (base, reply) = &subjects[index];
        let answers_known = header.references.split_whitespace().chain(header.in_reply_to.split_whitespace()).any(|id| own.contains(id));
        if !reply || base.is_empty() || answers_known {
            continue;
        }
        let Some(same) = by_subject.get(&(header.account_id.as_str(), base.clone())) else { continue };
        let earlier = same.iter().copied().filter(|&i| i > index).find(|&i| {
            let other = &headers[i];
            other.date_unix <= header.date_unix
                && header.date_unix - other.date_unix <= SUBJECT_REACH
                && takes_part(&header.from_addr, other)
                && takes_part(&other.from_addr, header)
        });
        if let Some(earlier) = earlier {
            sets.union(index, earlier);
        }
    }
}

fn takes_part(address: &str, header: &MessageHeader) -> bool {
    !address.is_empty()
        && std::iter::once(header.from_addr.as_str())
            .chain(header.to_addrs.split(','))
            .chain(header.cc_addrs.split(','))
            .any(|a| a.trim().eq_ignore_ascii_case(address.trim()))
}

/// The subject without the "Re:" of however many answers, in lower case, and whether it had one.
pub(crate) fn base_subject(subject: &str) -> (String, bool) {
    let mut s = subject.trim().to_lowercase();
    let mut reply = false;
    // English, German, the Nordic languages, Polish, Italian, Portuguese, Greek, Russian, Chinese; "Re[2]:" too.
    'again: loop {
        for p in ["re", "aw", "sv", "vs", "odp", "r", "ref", "res", "απ", "σχετ", "ha", "ответ", "отв", "回复", "答复"] {
            if let Some(rest) = s.strip_prefix(p) {
                let rest = match rest.strip_prefix('[').and_then(|r| r.split_once(']')) {
                    Some((n, after)) if n.chars().all(|c| c.is_ascii_digit()) => after,
                    _ => rest,
                };
                if let Some(rest) = rest.trim_start().strip_prefix([':', '：']) {
                    s = rest.trim().to_string();
                    reply = true;
                    continue 'again;
                }
            }
        }
        return (s, reply);
    }
}

/// One copy of every letter: written to oneself, or kept by Gmail in "All Mail" as well, it is in
/// several folders. The copy of the folder named first stays.
pub fn without_copies(mut headers: Vec<MessageHeader>, prefer: &[&str]) -> Vec<MessageHeader> {
    let rank = |h: &MessageHeader| prefer.iter().position(|m| *m == h.mailbox).unwrap_or(prefer.len());
    let mut best: HashMap<(String, String), (usize, String)> = HashMap::new();
    for h in headers.iter().filter(|h| !h.message_id.is_empty()) {
        let (key, mine) = ((h.account_id.clone(), h.message_id.clone()), rank(h));
        match best.get(&key) {
            Some((r, _)) if *r <= mine => {}
            _ => {
                best.insert(key, (mine, h.mailbox.clone()));
            }
        }
    }
    // Two of the same in one folder are left alone: they are two letters there.
    headers.retain(|h| {
        h.message_id.is_empty() || best.get(&(h.account_id.clone(), h.message_id.clone())).is_none_or(|(_, m)| *m == h.mailbox)
    });
    headers
}

/// Every id this message is known by or refers to.
fn ids_of(header: &MessageHeader) -> impl Iterator<Item = &str> {
    let own = if header.message_id.is_empty() { None } else { Some(header.message_id.as_str()) };
    own.into_iter()
        .chain(header.references.split_whitespace())
        .chain(header.in_reply_to.split_whitespace())
}

fn summarise(messages: Vec<MessageHeader>) -> MessageThread {
    let newest = messages.first().expect("a thread has at least one message");
    let oldest = messages.last().expect("a thread has at least one message");

    // The subject the conversation started with, minus the Re:/Fwd: the
    // replies piled on. Falls back to the newest when the first has none.
    let subject = if oldest.subject.trim().is_empty() {
        newest.subject.clone()
    } else {
        oldest.subject.clone()
    };

    // Oldest first: a conversation reads as "who started it, then who joined".
    let mut participants: Vec<String> = Vec::new();
    for m in messages.iter().rev() {
        let name = if m.from_name.is_empty() { m.from_addr.clone() } else { m.from_name.clone() };
        if !name.is_empty() && !participants.contains(&name) {
            participants.push(name);
        }
    }

    MessageThread {
        id: thread_id(&messages),
        subject,
        participants,
        count: messages.len() as u32,
        unread: messages.iter().filter(|m| !m.seen).count() as u32,
        flagged: messages.iter().any(|m| m.flagged),
        has_attachments: messages.iter().any(|m| m.has_attachments),
        date_unix: newest.date_unix,
        preview: newest.preview.clone(),
        messages,
    }
}

/// Stable across syncs so SwiftUI keeps a thread's row identity: the oldest
/// message's id, or its UID when the sender sent no Message-ID.
fn thread_id(messages: &[MessageHeader]) -> String {
    let oldest = messages.last().expect("a thread has at least one message");
    if oldest.message_id.is_empty() {
        format!("{}:{}", oldest.mailbox, oldest.uid)
    } else {
        oldest.message_id.clone()
    }
}

/// Union-find with path halving. Small enough to keep here rather than take a
/// dependency for twenty lines.
struct DisjointSets {
    parent: Vec<usize>,
}

impl DisjointSets {
    fn new(n: usize) -> Self {
        Self { parent: (0..n).collect() }
    }

    fn find(&mut self, mut x: usize) -> usize {
        while self.parent[x] != x {
            self.parent[x] = self.parent[self.parent[x]];
            x = self.parent[x];
        }
        x
    }

    fn union(&mut self, a: usize, b: usize) {
        let (a, b) = (self.find(a), self.find(b));
        if a == b {
            return;
        }
        // Lower index wins, which is the newer message: it keeps the grouping
        // order stable regardless of which reply we happened to see first.
        let (keep, drop) = if a < b { (a, b) } else { (b, a) };
        self.parent[drop] = keep;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn msg(uid: u32, id: &str, refs: &str, from: &str) -> MessageHeader {
        MessageHeader {
            account_id: "a".into(),
            mailbox: "INBOX".into(),
            uid,
            subject: format!("тема {uid}"),
            from_name: from.into(),
            from_addr: format!("{from}@example.org"),
            to_addrs: String::new(),
            cc_addrs: String::new(),
            reply_to: String::new(),
            message_id: id.into(),
            in_reply_to: refs.split_whitespace().last().unwrap_or("").to_string(),
            references: refs.into(),
            // Newer uid, newer message.
            date_unix: 1_000 + uid as i64,
            seen: uid.is_multiple_of(2),
            flagged: false,
            has_attachments: false,
            preview: String::new(),
            size: 10,
        }
    }

    /// Input order is newest first, the way the list hands it over.
    fn newest_first(mut list: Vec<MessageHeader>) -> Vec<MessageHeader> {
        list.sort_by_key(|m| std::cmp::Reverse(m.date_unix));
        list
    }

    #[test]
    fn a_reply_joins_what_it_answers() {
        let threads = group(newest_first(vec![
            msg(1, "m1", "", "ivan"),
            msg(2, "m2", "m1", "kate"),
            msg(3, "m3", "m1 m2", "ivan"),
        ]));
        assert_eq!(threads.len(), 1);
        assert_eq!(threads[0].count, 3);
        // Newest first inside the thread.
        assert_eq!(threads[0].messages[0].uid, 3);
        // Identified by the message that started it.
        assert_eq!(threads[0].id, "m1");
        assert_eq!(threads[0].subject, "тема 1");
        assert_eq!(threads[0].participants, vec!["ivan", "kate"]);
    }

    #[test]
    fn unrelated_messages_stay_apart() {
        let threads = group(newest_first(vec![
            msg(1, "m1", "", "ivan"),
            msg(2, "m2", "", "kate"),
        ]));
        assert_eq!(threads.len(), 2);
        // Newest thread first.
        assert_eq!(threads[0].messages[0].uid, 2);
    }

    /// Two answers to a message that was deleted, or lives in another folder.
    /// They still belong together: they point at the same missing parent.
    #[test]
    fn siblings_find_each_other_through_a_missing_parent() {
        let threads = group(newest_first(vec![
            msg(2, "m2", "gone", "kate"),
            msg(3, "m3", "gone", "ivan"),
        ]));
        assert_eq!(threads.len(), 1);
        assert_eq!(threads[0].count, 2);
    }

    #[test]
    fn a_thread_reports_what_the_row_shows() {
        let mut a = msg(1, "m1", "", "ivan");
        let mut b = msg(2, "m2", "m1", "kate");
        a.seen = false;
        b.seen = true;
        b.flagged = true;
        b.has_attachments = true;
        let threads = group(newest_first(vec![a, b]));
        assert_eq!(threads[0].unread, 1);
        assert!(threads[0].flagged);
        assert!(threads[0].has_attachments);
        assert_eq!(threads[0].date_unix, 1_002);
    }

    /// A sender with no Message-ID at all must not swallow every other one.
    #[test]
    fn messages_without_ids_are_their_own_threads() {
        let threads = group(newest_first(vec![
            msg(1, "", "", "ivan"),
            msg(2, "", "", "kate"),
        ]));
        assert_eq!(threads.len(), 2);
        assert_eq!(threads[0].id, "INBOX:2");
    }

    /// Two people writing to each other through a server that gives letters new ids.
    fn exchange(uid: u32, subject: &str, from: &str, to: &str, refs: &str) -> MessageHeader {
        let mut m = msg(uid, &format!("id{uid}"), refs, from);
        m.subject = subject.into();
        m.to_addrs = format!("{to}@example.org");
        m
    }

    #[test]
    fn a_reply_with_a_lost_chain_finds_its_question() {
        let threads = group(newest_first(vec![
            exchange(1, "Plan", "ivan", "kate", ""),
            exchange(2, "Re: Plan", "kate", "ivan", ""),
            exchange(3, "AW: Re: plan", "ivan", "kate", "changed-on-the-way"),
        ]));
        assert_eq!(threads.len(), 1);
        assert_eq!(threads[0].count, 3);
    }

    #[test]
    fn the_same_subject_joins_no_strangers() {
        // Somebody else's "Re: Plan", a new letter with the same subject, and one from long ago.
        let mut old = exchange(1, "Hello", "ivan", "kate", "");
        old.date_unix -= 100 * 86_400;
        let threads = group(newest_first(vec![
            old,
            exchange(2, "Plan", "ivan", "kate", ""),
            exchange(3, "Re: Plan", "olga", "kate", ""),
            exchange(4, "Plan", "ivan", "kate", ""),
            exchange(5, "Re: Hello", "kate", "ivan", ""),
        ]));
        assert_eq!(threads.len(), 5);
    }

    #[test]
    fn subjects_lose_their_prefixes_only() {
        assert_eq!(base_subject("Re[2]: AW: Plan "), ("plan".into(), true));
        assert_eq!(base_subject("Результаты"), ("результаты".into(), false));
        assert_eq!(base_subject("Refund: 5"), ("refund: 5".into(), false));
    }

    #[test]
    fn a_letter_kept_twice_is_shown_once() {
        let a = msg(1, "m1", "", "ivan");
        let mut b = msg(9, "m1", "", "ivan");
        b.mailbox = "Sent".into();
        let left = without_copies(vec![b, a, msg(2, "", "", "kate"), msg(3, "", "", "kate")], &["INBOX"]);
        assert_eq!(left.iter().map(|m| m.uid).collect::<Vec<_>>(), vec![1, 2, 3]);
    }

    #[test]
    fn nothing_in_nothing_out() {
        assert!(group(vec![]).is_empty());
    }
}

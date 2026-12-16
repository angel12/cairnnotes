//! Per-key concurrency limits: how many requests or sockets one credential or
//! share may hold at once. A key's entry exists only while something holds it.
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};

/// Counts holders per key and refuses a key once it reaches its limit.
#[derive(Debug, Default)]
pub struct Keyed {
    counts: Arc<Mutex<HashMap<String, usize>>>,
}

/// One admitted holder of a key; releases it on drop.
#[derive(Debug)]
pub struct Held {
    counts: Arc<Mutex<HashMap<String, usize>>>,
    key: String,
}

impl Keyed {
    /// Admits one more holder of `key`, or returns `None` when `limit` are already held.
    pub fn try_acquire(&self, key: &str, limit: usize) -> Option<Held> {
        let mut counts = self.counts.lock().unwrap_or_else(|e| e.into_inner());
        let count = counts.entry(key.to_owned()).or_default();
        if *count >= limit {
            if *count == 0 {
                counts.remove(key);
            }
            return None;
        }
        *count += 1;
        Some(Held {
            counts: self.counts.clone(),
            key: key.to_owned(),
        })
    }

    /// Holders of `key` right now.
    #[cfg(test)]
    pub fn held(&self, key: &str) -> usize {
        let counts = self.counts.lock().unwrap_or_else(|e| e.into_inner());
        counts.get(key).copied().unwrap_or(0)
    }
}

impl Drop for Held {
    fn drop(&mut self) {
        let mut counts = self.counts.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(count) = counts.get_mut(&self.key) {
            *count -= 1;
            if *count == 0 {
                counts.remove(&self.key);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn limits_each_key_and_forgets_released_keys() {
        let keyed = Keyed::default();
        let first = keyed.try_acquire("a", 2).expect("first");
        let second = keyed.try_acquire("a", 2).expect("second");
        assert!(keyed.try_acquire("a", 2).is_none(), "third is refused");
        let other = keyed
            .try_acquire("b", 2)
            .expect("another key is independent");
        drop(first);
        let third = keyed
            .try_acquire("a", 2)
            .expect("a released slot is reusable");
        drop((second, third, other));
        assert_eq!(keyed.held("a"), 0);
        assert!(
            keyed.counts.lock().unwrap().is_empty(),
            "no entry outlives its holders"
        );
        assert!(keyed.try_acquire("z", 0).is_none());
        assert!(keyed.counts.lock().unwrap().is_empty());
    }
}

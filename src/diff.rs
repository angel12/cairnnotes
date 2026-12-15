//! Myers' diff with a deterministic work budget instead of a wall-clock
//! deadline.
//!
//! `similar` can only bound a diff by an `Instant`, so the same inputs can
//! yield a fine-grained diff on a fast device and a coarse one on a slow
//! device (or in a debug build). Edits and merges must produce the same
//! outcome everywhere, so this is `similar`'s Myers implementation (2.7.0,
//! MIT/Apache-2.0, itself based on Brandon Williams's) with the deadline
//! replaced by a count of comparisons. Within the budget it returns exactly
//! the operations `similar::TextDiff` returns; once the budget is spent, every
//! range still unresolved becomes one delete and one insert, just as
//! `similar` does when its deadline passes.
use similar::algorithms::{Capture, Compact, DiffHook, IdentifyDistinct, Replace};
use similar::{DiffOp, DiffableStr};
use std::ops::{Index, IndexMut, Range};

/// Diff two token sequences, spending at most about `budget` comparisons.
///
/// Mirrors `similar::TextDiffConfig::diff`, so the result matches
/// `TextDiff::from_words`/`from_chars` without a deadline whenever the budget
/// suffices.
pub(crate) fn diff_tokens(old: &[&str], new: &[&str], budget: u64) -> Vec<DiffOp> {
    diff_tokens_within(old, new, budget).0
}

/// As [`diff_tokens`], also reporting whether the budget sufficed. When it did
/// not, some range was replaced whole instead of being diffed.
pub(crate) fn diff_tokens_within(old: &[&str], new: &[&str], budget: u64) -> (Vec<DiffOp>, bool) {
    let mut work = Work { left: budget };
    let ops = if old.len() > 100 || new.len() > 100 {
        let ih = IdentifyDistinct::<u32>::new(old, 0..old.len(), new, 0..new.len());
        capture(
            ih.old_lookup(),
            ih.old_range(),
            ih.new_lookup(),
            ih.new_range(),
            &mut work,
        )
    } else {
        capture(old, 0..old.len(), new, 0..new.len(), &mut work)
    };
    (ops, !work.exhausted())
}

/// Pair tokens by position, for two sequences of the same length: a
/// find-and-replace changes many words and moves none. Linear, and exact like
/// any other alignment.
pub(crate) fn diff_in_place(old: &[&str], new: &[&str]) -> Vec<DiffOp> {
    debug_assert_eq!(old.len(), new.len());
    let mut ops = Vec::new();
    let mut start = 0;
    while start < old.len() {
        let same = old[start] == new[start];
        let len = old[start..]
            .iter()
            .zip(&new[start..])
            .take_while(|(a, b)| (a == b) == same)
            .count();
        ops.push(if same {
            DiffOp::Equal {
                old_index: start,
                new_index: start,
                len,
            }
        } else {
            DiffOp::Replace {
                old_index: start,
                old_len: len,
                new_index: start,
                new_len: len,
            }
        });
        start += len;
    }
    ops
}

/// Tokens the operations leave untouched.
pub(crate) fn unchanged(ops: &[DiffOp]) -> usize {
    ops.iter()
        .filter(|op| op.tag() == similar::DiffTag::Equal)
        .map(|op| op.old_range().len())
        .sum()
}

/// Word tokens as `similar::TextDiff::from_words` splits them.
pub(crate) fn words(text: &str) -> Vec<&str> {
    text.tokenize_words()
}

/// Character tokens as `similar::TextDiff::from_chars` splits them.
pub(crate) fn chars(text: &str) -> Vec<&str> {
    text.tokenize_chars()
}

fn capture<Old, New>(
    old: &Old,
    old_range: Range<usize>,
    new: &New,
    new_range: Range<usize>,
    work: &mut Work,
) -> Vec<DiffOp>
where
    Old: Index<usize> + ?Sized,
    New: Index<usize> + ?Sized,
    Old::Output: std::hash::Hash + Eq + Ord,
    New::Output: PartialEq<Old::Output> + std::hash::Hash + Eq + Ord,
{
    let mut hook = Compact::new(Replace::new(Capture::new()), old, new);
    let max_d = max_d(old_range.len(), new_range.len());
    let mut vb = V::new(max_d);
    let mut vf = V::new(max_d);
    let Ok(()) = conquer(
        &mut hook, old, old_range, new, new_range, &mut vf, &mut vb, work,
    );
    let Ok(()) = hook.finish();
    hook.into_inner().into_inner().into_ops()
}

/// Comparisons left to spend. Shared by every recursive step, so once it runs
/// out every remaining range falls back to a replacement.
struct Work {
    left: u64,
}

impl Work {
    fn spend(&mut self, amount: usize) {
        self.left = self.left.saturating_sub(amount as u64);
    }
    fn exhausted(&self) -> bool {
        self.left == 0
    }
}

/// Endpoints of the furthest-reaching D-paths, indexed by diagonal `k`
/// (which may be negative).
struct V {
    offset: isize,
    v: Vec<usize>,
}

impl V {
    fn new(max_d: usize) -> Self {
        Self {
            offset: max_d as isize,
            v: vec![0; 2 * max_d],
        }
    }
    fn len(&self) -> usize {
        self.v.len()
    }
}

impl Index<isize> for V {
    type Output = usize;
    fn index(&self, index: isize) -> &usize {
        &self.v[(index + self.offset) as usize]
    }
}

impl IndexMut<isize> for V {
    fn index_mut(&mut self, index: isize) -> &mut usize {
        &mut self.v[(index + self.offset) as usize]
    }
}

fn max_d(len1: usize, len2: usize) -> usize {
    (len1 + len2).div_ceil(2) + 1
}

fn common_prefix_len<Old, New>(
    old: &Old,
    old_range: Range<usize>,
    new: &New,
    new_range: Range<usize>,
) -> usize
where
    Old: Index<usize> + ?Sized,
    New: Index<usize> + ?Sized,
    New::Output: PartialEq<Old::Output>,
{
    new_range
        .zip(old_range)
        .take_while(|&(n, o)| new[n] == old[o])
        .count()
}

fn common_suffix_len<Old, New>(
    old: &Old,
    old_range: Range<usize>,
    new: &New,
    new_range: Range<usize>,
) -> usize
where
    Old: Index<usize> + ?Sized,
    New: Index<usize> + ?Sized,
    New::Output: PartialEq<Old::Output>,
{
    new_range
        .rev()
        .zip(old_range.rev())
        .take_while(|&(n, o)| new[n] == old[o])
        .count()
}

/// Find the middle snake of an optimal path by running the greedy algorithm
/// forward and backward until the two meet. `None` when the budget runs out.
fn find_middle_snake<Old, New>(
    old: &Old,
    old_range: Range<usize>,
    new: &New,
    new_range: Range<usize>,
    vf: &mut V,
    vb: &mut V,
    work: &mut Work,
) -> Option<(usize, usize)>
where
    Old: Index<usize> + ?Sized,
    New: Index<usize> + ?Sized,
    New::Output: PartialEq<Old::Output>,
{
    let n = old_range.len();
    let m = new_range.len();
    let delta = n as isize - m as isize;
    let odd = delta & 1 == 1;
    vf[1] = 0;
    vb[1] = 0;
    let d_max = max_d(n, m);
    assert!(vf.len() >= d_max && vb.len() >= d_max);

    for d in 0..d_max as isize {
        if work.exhausted() {
            break;
        }
        // Each diagonal visited costs one step, plus one per token compared.
        work.spend(d as usize * 2 + 2);

        for k in (-d..=d).rev().step_by(2) {
            let mut x = if k == -d || (k != d && vf[k - 1] < vf[k + 1]) {
                vf[k + 1]
            } else {
                vf[k - 1] + 1
            };
            let y = (x as isize - k) as usize;
            let (x0, y0) = (x, y);
            if x < n && y < m {
                let advance = common_prefix_len(
                    old,
                    old_range.start + x..old_range.end,
                    new,
                    new_range.start + y..new_range.end,
                );
                work.spend(advance);
                x += advance;
            }
            vf[k] = x;
            if odd && (k - delta).abs() <= (d - 1) && vf[k] + vb[-(k - delta)] >= n {
                return Some((x0 + old_range.start, y0 + new_range.start));
            }
        }

        for k in (-d..=d).rev().step_by(2) {
            let mut x = if k == -d || (k != d && vb[k - 1] < vb[k + 1]) {
                vb[k + 1]
            } else {
                vb[k - 1] + 1
            };
            let mut y = (x as isize - k) as usize;
            if x < n && y < m {
                let advance = common_suffix_len(
                    old,
                    old_range.start..old_range.start + n - x,
                    new,
                    new_range.start..new_range.start + m - y,
                );
                work.spend(advance);
                x += advance;
                y += advance;
            }
            vb[k] = x;
            if !odd && (k - delta).abs() <= d && vb[k] + vf[-(k - delta)] >= n {
                return Some((n - x + old_range.start, m - y + new_range.start));
            }
        }
    }
    None
}

#[allow(clippy::too_many_arguments)]
fn conquer<Old, New, D>(
    d: &mut D,
    old: &Old,
    mut old_range: Range<usize>,
    new: &New,
    mut new_range: Range<usize>,
    vf: &mut V,
    vb: &mut V,
    work: &mut Work,
) -> Result<(), D::Error>
where
    Old: Index<usize> + ?Sized,
    New: Index<usize> + ?Sized,
    D: DiffHook,
    New::Output: PartialEq<Old::Output>,
{
    let prefix = common_prefix_len(old, old_range.clone(), new, new_range.clone());
    if prefix > 0 {
        d.equal(old_range.start, new_range.start, prefix)?;
    }
    old_range.start += prefix;
    new_range.start += prefix;

    let suffix = common_suffix_len(old, old_range.clone(), new, new_range.clone());
    let suffix_start = (old_range.end - suffix, new_range.end - suffix);
    old_range.end -= suffix;
    new_range.end -= suffix;

    if old_range.is_empty() && new_range.is_empty() {
    } else if new_range.is_empty() {
        d.delete(old_range.start, old_range.len(), new_range.start)?;
    } else if old_range.is_empty() {
        d.insert(old_range.start, new_range.start, new_range.len())?;
    } else if let Some((x, y)) =
        find_middle_snake(old, old_range.clone(), new, new_range.clone(), vf, vb, work)
    {
        conquer(
            d,
            old,
            old_range.start..x,
            new,
            new_range.start..y,
            vf,
            vb,
            work,
        )?;
        conquer(
            d,
            old,
            x..old_range.end,
            new,
            y..new_range.end,
            vf,
            vb,
            work,
        )?;
    } else {
        d.delete(old_range.start, old_range.len(), new_range.start)?;
        d.insert(old_range.start, new_range.start, new_range.len())?;
    }

    if suffix > 0 {
        d.equal(suffix_start.0, suffix_start.1, suffix)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use similar::TextDiff;

    fn sample(seed: u64, len: usize) -> String {
        // Small alphabet so diffs have long common runs and many snakes.
        let mut state = seed;
        (0..len)
            .map(|_| {
                state = state
                    .wrapping_mul(6_364_136_223_846_793_005)
                    .wrapping_add(1_442_695_040_888_963_407);
                ['a', 'b', ' ', '\n', '山', '🌲'][usize::try_from(state >> 61).unwrap_or(0) % 6]
            })
            .collect()
    }

    /// Unlimited budget reproduces `similar`'s own operations exactly.
    #[test]
    fn matches_similar_without_deadline() {
        for seed in 0..300 {
            let len = [5, 40, 99, 101, 160, 400][usize::try_from(seed).unwrap_or(0) % 6];
            let a = sample(seed, len);
            let b = sample(seed * 31 + 7, len + usize::try_from(seed % 13).unwrap_or(0));
            let chars = TextDiff::from_chars(a.as_str(), b.as_str());
            assert_eq!(
                diff_tokens(&super::chars(&a), &super::chars(&b), u64::MAX),
                chars.ops()
            );
            let words = TextDiff::from_words(a.as_str(), b.as_str());
            assert_eq!(
                diff_tokens(&super::words(&a), &super::words(&b), u64::MAX),
                words.ops()
            );
        }
    }

    /// A spent budget still yields a valid edit script.
    #[test]
    fn small_budgets_fall_back_to_replacements() {
        let a = sample(1, 2000);
        let b = sample(2, 2000);
        let (old, new) = (super::chars(&a), super::chars(&b));
        for budget in [0, 1, 100, 10_000] {
            let mut rebuilt = String::new();
            for op in diff_tokens(&old, &new, budget) {
                for change in op.iter_changes(&old, &new) {
                    if change.tag() != similar::ChangeTag::Delete {
                        rebuilt.push_str(change.value());
                    }
                }
            }
            assert_eq!(rebuilt, b);
        }
    }
}

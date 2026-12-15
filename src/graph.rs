//! Stable, bounded link maps for native clients. Input indices refer to the
//! caller's ordered note list. Layout coordinates are in the unit square.
use std::collections::{BTreeSet, VecDeque};

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct GraphEdge {
    pub a: u32,
    pub b: u32,
}

#[derive(Debug, PartialEq, uniffi::Record)]
pub struct GraphPoint {
    pub index: u32,
    pub x: f64,
    pub y: f64,
    pub degree: u32,
}

#[derive(Debug, PartialEq, uniffi::Record)]
pub struct GraphMap {
    pub nodes: Vec<GraphPoint>,
    pub edges: Vec<GraphEdge>,
    pub total: u32,
}

/// Build the induced graph after filtering. Local maps follow links in either
/// direction, nearest notes first. Limit quadratic force work on large vaults.
#[uniffi::export]
pub fn graph_map(
    visible: Vec<bool>,
    edges: Vec<GraphEdge>,
    focus: Option<u32>,
    depth: u32,
    isolates: bool,
) -> GraphMap {
    let mut adj = vec![BTreeSet::new(); visible.len()];
    for GraphEdge { a, b } in edges {
        let (a, b) = (a as usize, b as usize);
        if a != b && visible.get(a) == Some(&true) && visible.get(b) == Some(&true) {
            adj[a].insert(b);
            adj[b].insert(a);
        }
    }
    let mut order = Vec::new();
    if let Some(root) = focus.map(|i| i as usize) {
        if visible.get(root) == Some(&true) {
            let mut seen = vec![false; visible.len()];
            seen[root] = true;
            let mut queue = VecDeque::from([(root, 0)]);
            while let Some((i, d)) = queue.pop_front() {
                order.push(i);
                if d < depth {
                    for &j in &adj[i] {
                        if !seen[j] {
                            seen[j] = true;
                            queue.push_back((j, d + 1));
                        }
                    }
                }
            }
        }
    } else {
        order
            .extend((0..visible.len()).filter(|&i| visible[i] && (isolates || !adj[i].is_empty())));
        order.sort_by_key(|&i| std::cmp::Reverse(adj[i].len()));
    }
    let total = order.len() as u32;
    order.truncate(400);
    let mut ranks = vec![usize::MAX; visible.len()];
    let mut nodes: Vec<_> = order
        .iter()
        .enumerate()
        .map(|(i, &idx)| {
            ranks[idx] = i;
            let angle = i as f64 * 2.399963229728653;
            let radius = 0.42 * (i as f64 / order.len() as f64).sqrt();
            GraphPoint {
                index: idx as u32,
                x: 0.5 + radius * angle.cos(),
                y: 0.5 + radius * angle.sin(),
                degree: adj[idx].len() as u32,
            }
        })
        .collect();
    let mut edges = Vec::new();
    for (i, &idx) in order.iter().enumerate() {
        for &other in &adj[idx] {
            let j = ranks[other];
            if i < j && j < nodes.len() {
                edges.push(GraphEdge {
                    a: i as u32,
                    b: j as u32,
                });
            }
        }
    }
    let spacing = 0.68 / (nodes.len().max(1) as f64).sqrt();
    let mut delta = vec![(0., 0.); nodes.len()];
    for step in 0..48 {
        for (i, p) in nodes.iter().enumerate() {
            delta[i] = ((0.5 - p.x) * 0.08, (0.5 - p.y) * 0.08);
        }
        let mut force = |i: usize, j: usize, attract: bool| {
            let dx = nodes[i].x - nodes[j].x;
            let dy = nodes[i].y - nodes[j].y;
            let d2 = (dx * dx + dy * dy).max(0.000001);
            let f = if attract {
                -0.22
            } else {
                0.05 * spacing * spacing / d2
            };
            delta[i].0 += dx * f;
            delta[i].1 += dy * f;
            delta[j].0 -= dx * f;
            delta[j].1 -= dy * f;
        };
        for i in 0..nodes.len() {
            for j in 0..i {
                force(i, j, false);
            }
        }
        for e in &edges {
            force(e.a as usize, e.b as usize, true);
        }
        let limit = 0.04 * (48 - step) as f64 / 48.;
        for (i, p) in nodes.iter_mut().enumerate() {
            if focus.is_some() && i == 0 {
                continue;
            }
            let (dx, dy) = delta[i];
            let scale = limit / dx.hypot(dy).max(limit);
            p.x = (p.x + dx * scale).clamp(0.025, 0.975);
            p.y = (p.y + dy * scale).clamp(0.025, 0.975);
        }
    }
    GraphMap {
        nodes,
        edges,
        total,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn depth_filters_and_duplicates() {
        let edges = || {
            [(1, 0), (0, 1), (1, 2), (0, 0), (0, 9)]
                .map(|(a, b)| GraphEdge { a, b })
                .to_vec()
        };
        let map = graph_map(vec![true; 4], edges(), Some(0), 1, true);
        assert_eq!(map.nodes.len(), 2);
        assert_eq!(map.edges, vec![GraphEdge { a: 0, b: 1 }]);
        assert_eq!(graph_map(vec![true; 4], edges(), Some(0), 2, true).total, 3);
        assert_eq!(
            graph_map(vec![true, false, true], edges(), None, 2, false).total,
            0
        );
        assert_eq!(graph_map(vec![], edges(), Some(10), 1, true).total, 0);
    }
    #[test]
    fn bounded_and_stable() {
        let make = || graph_map(vec![true; 10_000], vec![], None, 1, true);
        let m = make();
        assert_eq!(m.total, 10_000);
        assert_eq!(m.nodes.len(), 400);
        assert!(
            m.nodes
                .iter()
                .all(|p| (0.0..=1.0).contains(&p.x) && (0.0..=1.0).contains(&p.y))
        );
        assert_eq!(m, make());
    }
}

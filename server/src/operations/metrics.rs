//! Process-wide request counters, updated by the `observe` middleware.
use std::sync::atomic::{AtomicI64, AtomicU64, Ordering::Relaxed};

/// Route families used as a bounded Prometheus label.
pub const ROUTES: [&str; 10] = [
    "ops", "next", "live", "presence", "retire", "members", "console", "health", "monitor", "other",
];
/// Upper bounds, in seconds, of the latency histogram buckets (plus +Inf).
pub const BUCKETS: [f64; 11] = [
    0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0,
];

#[allow(clippy::declare_interior_mutable_const)]
const ZERO: AtomicU64 = AtomicU64::new(0);
#[allow(clippy::declare_interior_mutable_const)]
const ROW: [AtomicU64; 5] = [ZERO; 5];

/// Requests by route family and status class (1xx..5xx).
pub static REQUESTS: [[AtomicU64; 5]; ROUTES.len()] = [ROW; ROUTES.len()];
/// Requests whose latency fell at or below each bucket bound (non-cumulative), plus +Inf.
pub static LATENCY: [AtomicU64; BUCKETS.len() + 1] = [ZERO; BUCKETS.len() + 1];
/// Total latency in microseconds.
pub static LATENCY_MICROS: AtomicU64 = AtomicU64::new(0);
/// Requests refused for lacking or invalid credentials (401 and 403).
pub static DENIED: AtomicU64 = AtomicU64::new(0);
/// Writes refused by a storage quota (507).
pub static QUOTA_REJECTIONS: AtomicU64 = AtomicU64::new(0);
/// Denials not written to the audit log because its queue was full.
pub static AUDIT_DROPPED: AtomicU64 = AtomicU64::new(0);
/// Requests currently being handled.
pub static IN_FLIGHT: AtomicI64 = AtomicI64::new(0);

/// The bounded route family of a request path, and the share it names if any.
pub fn classify(path: &str) -> (usize, Option<&str>) {
    let index = |name: &str| {
        ROUTES
            .iter()
            .position(|r| *r == name)
            .unwrap_or(ROUTES.len() - 1)
    };
    let parts: Vec<&str> = path.trim_start_matches('/').split('/').collect();
    match parts.as_slice() {
        ["v1", "shares", share, rest @ ..] => {
            let share = crate::valid_id(share).then_some(*share);
            let family = match rest {
                ["ops", _] | ["parts"] => "ops",
                ["next", _] => "next",
                ["members"] => "members",
                ["live", _, "presence", _] => "presence",
                ["live", _, "retire"] => "retire",
                ["live", _] | ["live", _, "socket"] => "live",
                _ => "other",
            };
            (index(family), share)
        }
        ["app", ..] | ["v1", "account"] => (index("console"), None),
        ["healthz"] => (index("health"), None),
        ["metrics"] | ["ops", "v1", ..] => (index("monitor"), None),
        _ => (index("other"), None),
    }
}

/// Records one finished request.
pub fn record(route: usize, status: u16, elapsed: std::time::Duration) {
    let class = usize::from((status / 100).clamp(1, 5)) - 1;
    REQUESTS[route.min(ROUTES.len() - 1)][class].fetch_add(1, Relaxed);
    let seconds = elapsed.as_secs_f64();
    let bucket = BUCKETS
        .iter()
        .position(|bound| seconds <= *bound)
        .unwrap_or(BUCKETS.len());
    LATENCY[bucket].fetch_add(1, Relaxed);
    LATENCY_MICROS.fetch_add(
        u64::try_from(elapsed.as_micros()).unwrap_or(u64::MAX),
        Relaxed,
    );
    match status {
        401 | 403 => {
            DENIED.fetch_add(1, Relaxed);
        }
        507 => {
            QUOTA_REJECTIONS.fetch_add(1, Relaxed);
        }
        _ => {}
    }
}

/// Every request observed so far.
pub fn requests() -> u64 {
    REQUESTS.iter().flatten().map(|c| c.load(Relaxed)).sum()
}

/// Requests that failed on the server side (any 5xx, including quota refusals).
pub fn errors() -> u64 {
    REQUESTS.iter().map(|row| row[4].load(Relaxed)).sum()
}

/// Read the histogram once so every percentile describes the same sample.
pub fn latency() -> serde_json::Value {
    latency_from_counts(LATENCY.each_ref().map(|c| c.load(Relaxed)))
}

fn latency_from_counts(counts: [u64; BUCKETS.len() + 1]) -> serde_json::Value {
    use serde_json::{Value, json};
    let total: u64 = counts.iter().sum();
    let quantile = |q: f64| {
        if total == 0 {
            return Value::Null;
        }
        let target = (total as f64 * q).ceil() as u64;
        let mut seen = 0;
        for (bound, count) in BUCKETS.iter().zip(counts) {
            seen += count;
            if seen >= target {
                return json!(bound);
            }
        }
        // Match the Prometheus overflow label. JSON numbers cannot encode infinity.
        json!("+Inf")
    };
    json!({"p50_le": quantile(0.5), "p95_le": quantile(0.95), "p99_le": quantile(0.99)})
}

#[test]
fn latency_distinguishes_overflow_from_no_samples() {
    let mut counts = [0; BUCKETS.len() + 1];
    assert_eq!(
        latency_from_counts(counts),
        serde_json::json!({"p50_le": null, "p95_le": null, "p99_le": null})
    );
    counts[0] = 50;
    counts[BUCKETS.len() - 1] = 45;
    counts[BUCKETS.len()] = 5;
    assert_eq!(
        latency_from_counts(counts),
        serde_json::json!({"p50_le": 0.005, "p95_le": 10.0, "p99_le": "+Inf"})
    );
}

/// Appends the request metrics in the Prometheus text exposition format.
pub fn render(out: &mut String) {
    use std::fmt::Write;
    out.push_str("# HELP cairn_http_requests_total HTTP requests by route family and status class.\n# TYPE cairn_http_requests_total counter\n");
    for (route, row) in ROUTES.iter().zip(REQUESTS.iter()) {
        for (class, count) in row.iter().enumerate() {
            let _ = writeln!(
                out,
                "cairn_http_requests_total{{route=\"{route}\",class=\"{}xx\"}} {}",
                class + 1,
                count.load(Relaxed)
            );
        }
    }
    out.push_str("# HELP cairn_http_request_duration_seconds Request latency.\n# TYPE cairn_http_request_duration_seconds histogram\n");
    let mut cumulative = 0;
    for (i, count) in LATENCY.iter().enumerate() {
        cumulative += count.load(Relaxed);
        let bound = BUCKETS.get(i).map_or("+Inf".to_owned(), f64::to_string);
        let _ = writeln!(
            out,
            "cairn_http_request_duration_seconds_bucket{{le=\"{bound}\"}} {cumulative}"
        );
    }
    let _ = writeln!(
        out,
        "cairn_http_request_duration_seconds_sum {}\ncairn_http_request_duration_seconds_count {cumulative}",
        LATENCY_MICROS.load(Relaxed) as f64 / 1e6
    );
    for (name, help, kind, value) in [
        (
            "cairn_http_denied_total",
            "Requests refused with 401 or 403.",
            "counter",
            DENIED.load(Relaxed) as i64,
        ),
        (
            "cairn_quota_rejections_total",
            "Writes refused by a storage quota.",
            "counter",
            QUOTA_REJECTIONS.load(Relaxed) as i64,
        ),
        (
            "cairn_audit_dropped_total",
            "Denials not audited because the audit queue was full.",
            "counter",
            AUDIT_DROPPED.load(Relaxed) as i64,
        ),
        (
            "cairn_http_in_flight",
            "Requests being handled.",
            "gauge",
            IN_FLIGHT.load(Relaxed),
        ),
    ] {
        let _ = writeln!(
            out,
            "# HELP {name} {help}\n# TYPE {name} {kind}\n{name} {value}"
        );
    }
}

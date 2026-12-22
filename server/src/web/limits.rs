//! Sign-in throttling shared by console login, setup, password changes and
//! native sign-in.
//!
//! Failures count against three independent budgets: the client address, the
//! account (the normalized email, whether or not it exists) and the whole
//! instance. The instance ceiling is far above any one client's share, so one
//! noisy address cannot lock everyone out. An address that recently signed in
//! to an account has its own budget for that account, separate from the one
//! strangers share, so guessing cannot lock out its owner either.
use axum::http::HeaderMap;
use std::collections::HashMap;
use std::net::IpAddr;

/// Failures one client address may make per window.
pub(super) const ADDRESS_FAILURES: usize = 10;
pub(super) const ADDRESS_WINDOW: i64 = 60;
/// Failures against one account per window, from addresses it does not know.
pub(super) const ACCOUNT_FAILURES: usize = 10;
pub(super) const ACCOUNT_WINDOW: i64 = 15 * 60;
/// Failures across the instance per window.
pub(super) const GLOBAL_FAILURES: usize = 300;
pub(super) const GLOBAL_WINDOW: i64 = 60;
/// Unknown or ended account tokens one address may present per window. Stale
/// tokens are normal after a rotation, so this is roomier than for passwords.
const ADDRESS_TOKENS: usize = 30;
/// Unknown or ended account tokens across the instance per window.
const GLOBAL_TOKENS: usize = 300;
const TOKEN_WINDOW: i64 = 60;
/// How long a successful sign-in vouches for its address, and how many
/// addresses each account remembers.
const KNOWN_TTL: i64 = 30 * 24 * 3600;
const KNOWN_PER_ACCOUNT: usize = 16;

#[derive(Default)]
pub(super) struct Limiter {
    global: Vec<i64>,
    addresses: HashMap<String, Vec<i64>>,
    accounts: HashMap<String, Vec<i64>>,
    /// Failures by a known address against its account, keyed by both.
    vouched: HashMap<String, Vec<i64>>,
    known: HashMap<String, Vec<(String, i64)>>,
    /// Refused account tokens. Kept apart from passwords, so neither kind of
    /// failure can use up the other's budget.
    tokens: Vec<i64>,
    token_addresses: HashMap<String, Vec<i64>>,
}

fn pair(account: &str, address: &str) -> String {
    format!("{account}\n{address}")
}

fn recent(list: &mut Vec<i64>, now: i64, window: i64) -> usize {
    list.retain(|t| *t > now - window);
    list.len()
}

fn count(map: &mut HashMap<String, Vec<i64>>, key: &str, now: i64, window: i64) -> usize {
    // Every recorded failure also counts globally, so the maps stay bounded
    // by the global ceiling once stale keys are swept.
    if map.len() > 1024 {
        map.retain(|_, list| recent(list, now, window) > 0);
    }
    map.get_mut(key).map_or(0, |list| recent(list, now, window))
}

/// The key a sign-in attempt is throttled under. Case and surrounding space
/// are ignored, matching how accounts are looked up.
pub(super) fn account_key(email: &str) -> String {
    email.trim().to_lowercase()
}

impl Limiter {
    /// Whether another attempt from `address` against `account` may proceed.
    pub(super) fn allows(&mut self, now: i64, address: &str, account: Option<&str>) -> bool {
        if recent(&mut self.global, now, GLOBAL_WINDOW) >= GLOBAL_FAILURES
            || count(&mut self.addresses, address, now, ADDRESS_WINDOW) >= ADDRESS_FAILURES
        {
            return false;
        }
        let Some(account) = account else {
            return true;
        };
        if self.knows(now, address, account) {
            let key = pair(account, address);
            return count(&mut self.vouched, &key, now, ACCOUNT_WINDOW) < ACCOUNT_FAILURES;
        }
        count(&mut self.accounts, account, now, ACCOUNT_WINDOW) < ACCOUNT_FAILURES
    }

    fn knows(&self, now: i64, address: &str, account: &str) -> bool {
        self.known.get(account).is_some_and(|list| {
            list.iter()
                .any(|(a, at)| a == address && *at > now - KNOWN_TTL)
        })
    }

    pub(super) fn fail(&mut self, now: i64, address: &str, account: Option<&str>) {
        self.global.push(now);
        self.addresses
            .entry(address.to_owned())
            .or_default()
            .push(now);
        if let Some(account) = account {
            // A known address spends its own budget, not the strangers' one.
            let (map, key) = if self.knows(now, address, account) {
                (&mut self.vouched, pair(account, address))
            } else {
                (&mut self.accounts, account.to_owned())
            };
            map.entry(key).or_default().push(now);
        }
    }

    /// Counts a refused account token. Returns false once `address` or the
    /// instance is over budget; the refusal is then not worth recording. Valid
    /// tokens are never checked here, so a flood cannot lock out their holders.
    pub(super) fn refuse_token(&mut self, now: i64, address: &str) -> bool {
        if recent(&mut self.tokens, now, TOKEN_WINDOW) >= GLOBAL_TOKENS
            || count(&mut self.token_addresses, address, now, TOKEN_WINDOW) >= ADDRESS_TOKENS
        {
            return false;
        }
        self.tokens.push(now);
        self.token_addresses
            .entry(address.to_owned())
            .or_default()
            .push(now);
        true
    }

    /// Forgets which addresses vouch for `account`, after its password changed.
    pub(super) fn forget(&mut self, account: &str) {
        self.known.remove(account);
    }

    /// Remembers that `address` proved the password of `account`.
    pub(super) fn succeed(&mut self, now: i64, address: &str, account: &str) {
        let list = self.known.entry(account.to_owned()).or_default();
        list.retain(|(a, at)| a != address && *at > now - KNOWN_TTL);
        if list.len() >= KNOWN_PER_ACCOUNT {
            list.remove(0);
        }
        list.push((address.to_owned(), now));
    }
}

/// Peers allowed to report the client address in `X-Forwarded-For`.
#[derive(Debug, Clone, Default)]
pub(super) struct Proxies(Vec<(IpAddr, u8)>);

/// Loopback and private networks, where a same-host or container-network
/// reverse proxy such as the bundled Caddy service connects from.
const DEFAULT_PROXIES: &str =
    "127.0.0.0/8,::1/128,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,fc00::/7";

fn canonical(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map_or(ip, IpAddr::V4),
        v4 => v4,
    }
}

fn prefix_bits(ip: IpAddr) -> (u128, u8) {
    match ip {
        IpAddr::V4(v4) => (u128::from(u32::from(v4)), 32),
        IpAddr::V6(v6) => (u128::from(v6), 128),
    }
}

impl Proxies {
    /// Parses `CAIRN_TRUSTED_PROXIES`: comma-separated addresses or CIDR
    /// ranges, or `none`. Unset means loopback and private networks.
    pub(super) fn parse(spec: Option<&str>) -> Result<Self, String> {
        let spec = spec.unwrap_or(DEFAULT_PROXIES).trim();
        if spec.is_empty() || spec.eq_ignore_ascii_case("none") {
            return Ok(Self::default());
        }
        let mut ranges = Vec::new();
        for item in spec.split(',').map(str::trim) {
            let (address, length) = item.split_once('/').unwrap_or((item, ""));
            let invalid = || format!("CAIRN_TRUSTED_PROXIES: invalid address or range {item:?}");
            let ip = canonical(address.parse::<IpAddr>().map_err(|_| invalid())?);
            let max = prefix_bits(ip).1;
            let length = if length.is_empty() {
                max
            } else {
                length.parse::<u8>().map_err(|_| invalid())?
            };
            // A mapped IPv6 range is stored as its IPv4 equivalent.
            let length = if max == 32 && address.contains(':') && item.contains('/') {
                length.checked_sub(96).ok_or_else(invalid)?
            } else {
                length
            };
            if length > max {
                return Err(invalid());
            }
            ranges.push((ip, length));
        }
        Ok(Self(ranges))
    }

    pub(super) fn trusts(&self, ip: IpAddr) -> bool {
        let (bits, width) = prefix_bits(canonical(ip));
        self.0.iter().any(|(range, length)| {
            let (base, range_width) = prefix_bits(*range);
            if range_width != width {
                return false;
            }
            let shift = u32::from(width - length);
            *length == 0 || (bits >> shift) == (base >> shift)
        })
    }

    /// The address sign-in attempts are throttled under. A forwarding header
    /// is honoured only when the connecting peer is a trusted proxy, and only
    /// up to the first hop that is not itself trusted, so a client cannot
    /// choose its own key by sending the header directly.
    pub(super) fn client(&self, headers: &HeaderMap, peer: Option<IpAddr>) -> String {
        let Some(mut client) = peer.map(canonical) else {
            return "unknown".into();
        };
        if self.trusts(client) {
            let hops: Vec<&str> = headers
                .get_all("x-forwarded-for")
                .iter()
                .filter_map(|v| v.to_str().ok())
                .flat_map(|v| v.split(','))
                .collect();
            for hop in hops.iter().rev() {
                let Ok(ip) = hop.trim().parse::<IpAddr>() else {
                    break;
                };
                client = canonical(ip);
                if !self.trusts(client) {
                    break;
                }
            }
        }
        key(client)
    }
}

/// One IPv6 client usually controls a whole /64, so it shares one budget.
fn key(ip: IpAddr) -> String {
    match ip {
        IpAddr::V4(v4) => v4.to_string(),
        IpAddr::V6(v6) => {
            let s = v6.segments();
            format!("{:x}:{:x}:{:x}:{:x}::/64", s[0], s[1], s[2], s[3])
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn forwarded(value: &str) -> HeaderMap {
        let mut headers = HeaderMap::new();
        headers.insert("x-forwarded-for", value.parse().unwrap());
        headers
    }

    #[test]
    fn one_address_exhausting_its_budget_leaves_others_alone() {
        let mut limits = Limiter::default();
        for _ in 0..ADDRESS_FAILURES {
            assert!(limits.allows(100, "198.51.100.1", None));
            limits.fail(100, "198.51.100.1", None);
        }
        assert!(!limits.allows(100, "198.51.100.1", None));
        assert!(limits.allows(100, "198.51.100.2", None));
        assert!(limits.allows(100 + ADDRESS_WINDOW, "198.51.100.1", None));
    }

    #[test]
    fn guessing_one_account_spares_other_accounts_and_its_known_addresses() {
        let mut limits = Limiter::default();
        limits.succeed(0, "203.0.113.9", "ops@example.org");
        for i in 0..ACCOUNT_FAILURES {
            let address = format!("198.51.100.{i}");
            assert!(limits.allows(10, &address, Some("ops@example.org")));
            limits.fail(10, &address, Some("ops@example.org"));
        }
        assert!(!limits.allows(10, "198.51.100.200", Some("ops@example.org")));
        assert!(limits.allows(10, "198.51.100.200", Some("reader@example.org")));
        assert!(limits.allows(10, "203.0.113.9", Some("ops@example.org")));
        assert!(limits.allows(
            10 + ACCOUNT_WINDOW,
            "198.51.100.200",
            Some("ops@example.org")
        ));
    }

    #[test]
    fn a_known_address_has_its_own_account_budget_until_the_password_changes() {
        let mut limits = Limiter::default();
        limits.succeed(0, "203.0.113.9", "ops@example.org");
        // Spread over several minutes so the per-address limit stays out of it.
        for i in 0..ACCOUNT_FAILURES as i64 {
            let now = 100 + i * ADDRESS_WINDOW;
            assert!(limits.allows(now, "203.0.113.9", Some("ops@example.org")));
            limits.fail(now, "203.0.113.9", Some("ops@example.org"));
        }
        let now = 100 + ACCOUNT_FAILURES as i64 * ADDRESS_WINDOW;
        assert!(!limits.allows(now, "203.0.113.9", Some("ops@example.org")));
        // Its guesses did not spend the budget other addresses share.
        assert!(limits.allows(now, "198.51.100.1", Some("ops@example.org")));

        let mut limits = Limiter::default();
        limits.succeed(0, "203.0.113.9", "ops@example.org");
        for i in 0..ACCOUNT_FAILURES {
            limits.fail(10, &format!("198.51.100.{i}"), Some("ops@example.org"));
        }
        assert!(limits.allows(10, "203.0.113.9", Some("ops@example.org")));
        limits.forget("ops@example.org");
        assert!(!limits.allows(10, "203.0.113.9", Some("ops@example.org")));
    }

    #[test]
    fn global_ceiling_stops_distributed_guessing() {
        let mut limits = Limiter::default();
        for i in 0..GLOBAL_FAILURES {
            let address = format!("10.{}.{}.1", i / 256, i % 256);
            limits.fail(5, &address, Some(&format!("u{i}@example.org")));
        }
        assert!(!limits.allows(5, "192.0.2.1", Some("new@example.org")));
        assert!(limits.allows(5 + GLOBAL_WINDOW, "192.0.2.1", Some("new@example.org")));
    }

    #[test]
    fn forwarding_header_needs_a_trusted_peer() {
        let proxies = Proxies::parse(None).unwrap();
        let spoof = forwarded("192.0.2.7");
        // A client reaching the server directly cannot pick its own key.
        assert_eq!(
            proxies.client(&spoof, Some("198.51.100.4".parse().unwrap())),
            "198.51.100.4"
        );
        // Behind Caddy on a container network the header names the client.
        assert_eq!(
            proxies.client(&spoof, Some("172.18.0.3".parse().unwrap())),
            "192.0.2.7"
        );
        // A forged left-most hop is ignored in favour of the proxy's own entry.
        let chain = forwarded("192.0.2.66, 198.51.100.4");
        assert_eq!(
            proxies.client(&chain, Some("127.0.0.1".parse().unwrap())),
            "198.51.100.4"
        );
        let none = Proxies::parse(Some("none")).unwrap();
        assert_eq!(
            none.client(&spoof, Some("127.0.0.1".parse().unwrap())),
            "127.0.0.1"
        );
        assert_eq!(proxies.client(&HeaderMap::new(), None), "unknown");
    }

    #[test]
    fn ipv6_clients_share_a_slash_64() {
        let proxies = Proxies::parse(Some("none")).unwrap();
        let a = proxies.client(&HeaderMap::new(), Some("2001:db8:1:2::1".parse().unwrap()));
        let b = proxies.client(
            &HeaderMap::new(),
            Some("2001:db8:1:2:ffff::9".parse().unwrap()),
        );
        assert_eq!(a, b);
        let mapped = proxies.client(&HeaderMap::new(), Some("::ffff:192.0.2.1".parse().unwrap()));
        assert_eq!(mapped, "192.0.2.1");
    }

    #[test]
    fn proxy_ranges_parse_strictly() {
        let p = Proxies::parse(Some("10.1.0.0/16, 2001:db8::/32, 192.0.2.5")).unwrap();
        assert!(p.trusts("10.1.255.1".parse().unwrap()));
        assert!(!p.trusts("10.2.0.1".parse().unwrap()));
        assert!(p.trusts("2001:db8:ffff::1".parse().unwrap()));
        assert!(p.trusts("192.0.2.5".parse().unwrap()));
        assert!(!p.trusts("192.0.2.6".parse().unwrap()));
        let mapped = Proxies::parse(Some("::ffff:10.0.0.1, ::ffff:10.2.0.0/112")).unwrap();
        assert!(mapped.trusts("10.0.0.1".parse().unwrap()));
        assert!(!mapped.trusts("10.0.0.2".parse().unwrap()));
        assert!(mapped.trusts("10.2.9.9".parse().unwrap()));
        for bad in ["10.0.0.0/33", "example.org", "10.0.0.0/x", "::/129"] {
            assert!(Proxies::parse(Some(bad)).is_err(), "{bad}");
        }
    }
}

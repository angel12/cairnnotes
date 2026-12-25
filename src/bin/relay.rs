//! Loopback-only disposable relay. One shared fixture document per process.
//! It accepts unauthenticated document bytes, so it is a development fixture
//! only: it builds solely when `debug_assertions` are on and always binds to
//! loopback. Binding to loopback does not keep out web pages open in a local
//! browser, which can post to it blind, so requests carrying an `Origin` or a
//! non-loopback `Host` (DNS rebinding) are refused, and the document is
//! capped so it cannot grow without bound.
#[cfg(not(debug_assertions))]
compile_error!("The fixture relay is development-only; build it without --release.");

use axum::{
    Router,
    body::Bytes,
    extract::State,
    http::{HeaderMap, StatusCode, header},
    routing::post,
};
use std::sync::{Arc, Mutex};

type Room = Arc<Mutex<Vec<u8>>>;

/// Largest fixture document kept, matching the sync payload limit.
const MAX_ROOM_BYTES: usize = 1024 * 1024;

/// Only native clients on this machine: browsers send `Origin` on every
/// cross-origin POST, and a rebound DNS name shows up in `Host`.
fn admit(headers: &HeaderMap) -> Result<(), StatusCode> {
    if headers.contains_key(header::ORIGIN) {
        return Err(StatusCode::FORBIDDEN);
    }
    let host = headers
        .get(header::HOST)
        .and_then(|h| h.to_str().ok())
        .ok_or(StatusCode::FORBIDDEN)?;
    let name = host
        .rsplit_once(':')
        .filter(|(_, port)| port.bytes().all(|b| b.is_ascii_digit()))
        .map_or(host, |(name, _)| name);
    if matches!(name, "127.0.0.1" | "localhost" | "[::1]") {
        Ok(())
    } else {
        Err(StatusCode::FORBIDDEN)
    }
}

async fn exchange(
    State(room): State<Room>,
    headers: HeaderMap,
    payload: Bytes,
) -> Result<Vec<u8>, StatusCode> {
    admit(&headers)?;
    if payload.len() > MAX_ROOM_BYTES {
        return Err(StatusCode::PAYLOAD_TOO_LARGE);
    }
    let mut current = room.lock().map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
    let merged = cairn::merge(&current, &payload).map_err(|_| StatusCode::BAD_REQUEST)?;
    if merged.bytes.len() > MAX_ROOM_BYTES {
        return Err(StatusCode::PAYLOAD_TOO_LARGE);
    }
    *current = merged.bytes;
    Ok(current.clone())
}

#[tokio::main]
async fn main() -> std::io::Result<()> {
    let app = Router::new()
        .route("/fixture/welcome", post(exchange))
        .with_state(Room::default());
    let port = if std::env::args().any(|arg| arg == "--ephemeral") {
        0
    } else {
        47391
    };
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", port)).await?;
    println!("http://{}", listener.local_addr()?);
    axum::serve(listener, app).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::HeaderValue;

    fn headers(pairs: &[(header::HeaderName, &'static str)]) -> HeaderMap {
        pairs
            .iter()
            .map(|(name, value)| (name.clone(), HeaderValue::from_static(value)))
            .collect()
    }

    #[test]
    fn only_loopback_native_clients_are_admitted() {
        for host in [
            "127.0.0.1:47391",
            "127.0.0.1",
            "localhost:47391",
            "[::1]:47391",
        ] {
            assert_eq!(admit(&headers(&[(header::HOST, host)])), Ok(()), "{host}");
        }
        for refused in [
            headers(&[]),
            headers(&[(header::HOST, "evil.example:47391")]),
            headers(&[(header::HOST, "127.0.0.1.evil.example")]),
            headers(&[
                (header::HOST, "127.0.0.1:47391"),
                (header::ORIGIN, "https://evil.example"),
            ]),
            headers(&[(header::HOST, "127.0.0.1:47391"), (header::ORIGIN, "null")]),
        ] {
            assert_eq!(admit(&refused), Err(StatusCode::FORBIDDEN));
        }
    }

    #[tokio::test]
    async fn the_room_is_capped() {
        let room = Room::default();
        let native = headers(&[(header::HOST, "127.0.0.1:47391")]);
        let first = cairn::edit(&[], &"x".repeat(MAX_ROOM_BYTES / 2), "Welcome.md").unwrap();
        let second = cairn::edit(&[], &"y".repeat(MAX_ROOM_BYTES / 2), "Welcome.md").unwrap();
        assert!(second.bytes.len() <= MAX_ROOM_BYTES);
        let kept = exchange(
            State(room.clone()),
            native.clone(),
            Bytes::from(first.bytes),
        )
        .await
        .unwrap();
        assert!(cairn::merge(&kept, &second.bytes).unwrap().bytes.len() > MAX_ROOM_BYTES);
        assert_eq!(
            exchange(
                State(room.clone()),
                native.clone(),
                Bytes::from(second.bytes)
            )
            .await,
            Err(StatusCode::PAYLOAD_TOO_LARGE)
        );
        assert_eq!(*room.lock().unwrap(), kept);

        // Reject an oversized request before trying to decode it.
        let oversized = Bytes::from(vec![0; MAX_ROOM_BYTES + 1]);
        assert_eq!(
            exchange(State(room.clone()), native, oversized).await,
            Err(StatusCode::PAYLOAD_TOO_LARGE)
        );
        assert_eq!(*room.lock().unwrap(), kept);
    }
}

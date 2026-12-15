//! Loopback-only disposable relay. One shared fixture document per process.
//! It accepts unauthenticated document bytes, so it is a development fixture
//! only: it builds solely in debug profiles and always binds to loopback.
#[cfg(not(debug_assertions))]
compile_error!("The fixture relay is development-only; build it without --release.");

use axum::{Router, body::Bytes, extract::State, http::StatusCode, routing::post};
use std::sync::{Arc, Mutex};

type Room = Arc<Mutex<Vec<u8>>>;

async fn exchange(State(room): State<Room>, payload: Bytes) -> Result<Vec<u8>, StatusCode> {
    let mut current = room.lock().map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
    let merged = cairn::merge(&current, &payload).map_err(|_| StatusCode::BAD_REQUEST)?;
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

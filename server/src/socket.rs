//! One authenticated room per socket. Reuse the HTTP handlers for every
//! operation so access, limits, idempotency and commit ordering cannot drift.
use super::{Server, Status, live, valid_hex, valid_id};
use axum::{
    body::{Bytes, to_bytes},
    extract::{
        Path, Query, State, WebSocketUpgrade,
        ws::{Message, WebSocket},
    },
    http::HeaderMap,
    response::{IntoResponse, Response},
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{sync::Arc, time::Duration};
use tokio::{
    sync::{Semaphore, broadcast},
    time::{interval, timeout},
};

type Room = (String, String);
pub struct Events {
    changes: broadcast::Sender<Arc<Room>>,
    permits: Arc<Semaphore>,
}
impl Events {
    pub fn new() -> Self {
        Self {
            changes: broadcast::channel(512).0,
            permits: Arc::new(Semaphore::new(512)),
        }
    }
    pub fn wake(&self, share: String, room: String) {
        let _ = self.changes.send(Arc::new((share, room)));
    }
}

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "lowercase", deny_unknown_fields)]
enum Command {
    Pull { after: u32 },
    Ink { after: u32, peer: String },
    Append { body: String },
    Presence { peer: String, body: String },
}

pub async fn upgrade(
    State(server): State<Arc<Server>>,
    Path(room): Path<Room>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Result<Response, Status> {
    if !valid_id(&room.0) || !valid_hex(&room.1, 64) || headers.contains_key("origin") {
        return Err(Status::BAD_REQUEST);
    }
    let permit = server
        .events
        .permits
        .clone()
        .try_acquire_owned()
        .map_err(|_| Status::TOO_MANY_REQUESTS)?;
    let changes = server.events.changes.subscribe();
    let initial = authorize(&server, &room, &headers).await?;
    Ok(ws
        .max_message_size(live::MAX_APPEND_BODY + 4096)
        .max_frame_size(live::MAX_APPEND_BODY + 4096)
        .on_upgrade(move |socket| async move {
            let _permit = permit;
            serve(server, room, headers, initial, changes, socket).await;
        }))
}

async fn authorize(
    server: &Arc<Server>,
    room: &Room,
    headers: &HeaderMap,
) -> Result<String, Status> {
    let response = server
        .clone()
        .run(headers.clone(), room.0.clone(), false, |_, _| {
            Ok(Status::OK.into_response())
        })
        .await
        .map_err(crate::Failure::status)?;
    Ok(response.headers()["x-cairn-role"]
        .to_str()
        .map_err(|_| Status::INTERNAL_SERVER_ERROR)?
        .to_owned())
}

async fn dispatch(
    server: &Arc<Server>,
    room: &Room,
    headers: &HeaderMap,
    cmd: Command,
) -> Result<Response, Status> {
    let state = State(server.clone());
    match cmd {
        Command::Ink { after, peer } => {
            super::ink::read(
                state,
                Path(room.clone()),
                Query(super::ink::Cursor { peer, after }),
                headers.clone(),
            )
            .await
        }
        Command::Pull { after } => {
            live::read(
                state,
                Path(room.clone()),
                Query(live::Cursor { after }),
                headers.clone(),
            )
            .await
        }
        Command::Append { body } if body.len() <= live::MAX_APPEND_BODY => {
            live::append(
                state,
                Path(room.clone()),
                headers.clone(),
                Bytes::from(body),
            )
            .await
        }
        Command::Presence { peer, body } => {
            live::announce(
                state,
                Path((room.0.clone(), room.1.clone(), peer)),
                headers.clone(),
                Bytes::from(body),
            )
            .await
        }
        _ => Err(Status::PAYLOAD_TOO_LARGE),
    }
}

async fn serve(
    server: Arc<Server>,
    room: Room,
    headers: HeaderMap,
    initial: String,
    mut changes: broadcast::Receiver<Arc<Room>>,
    mut socket: WebSocket,
) {
    let mut check = interval(Duration::from_secs(3));
    let mut last_command = tokio::time::Instant::now();
    let mut notified = false;
    loop {
        let reply = tokio::select! {
            _ = check.tick() => {
                if last_command.elapsed() > Duration::from_secs(45) || authorize(&server, &room, &headers).await.as_ref() != Ok(&initial) {
                    break;
                }
                continue
            }
            event = changes.recv(), if !notified => {
                match event {
                    Ok(key) if *key != room => continue,
                    Err(broadcast::error::RecvError::Closed) => break,
                    _ => {}
                }
                if authorize(&server, &room, &headers).await.as_ref() != Ok(&initial) {
                    break;
                }
                notified = true;
                json!({"changed":true})
            }
            frame = socket.recv() => {
                let Some(Ok(frame)) = frame else { break };
                let bytes = match frame {
                    Message::Binary(b) => b,
                    Message::Text(t) => Bytes::copy_from_slice(t.as_bytes()),
                    Message::Ping(_) | Message::Pong(_) => continue,
                    Message::Close(_) => break,
                };
                last_command = tokio::time::Instant::now();
                let Ok(cmd) = serde_json::from_slice::<Command>(&bytes) else { break };
                let pull = matches!(cmd, Command::Pull { .. } | Command::Ink { .. });
                if pull {
                    // Subscribe before reading so a commit during the read wakes us.
                    changes = server.events.changes.subscribe();
                    notified = false;
                }
                match dispatch(&server, &room, &headers, cmd).await {
                    Ok(response) => {
                        let status = response.status().as_u16();
                        let role = response.headers()
                            .get("x-cairn-role")
                            .and_then(|v|v.to_str().ok()).map(str::to_owned);
                        let Ok(body) = to_bytes(response.into_body(), 8 * 1024 * 1024).await else { break };
                        let data = if !pull || body.is_empty() {
                            Value::Null
                        } else {
                            let Ok(value) = serde_json::from_slice(&body) else { break };
                            value
                        };
                        json!({"status":status, "role":role, "data":data})
                    }
                    Err(status) => json!({"status":status.as_u16()}),
                }
            }
        };
        if !matches!(
            timeout(
                Duration::from_secs(8),
                socket.send(Message::Text(reply.to_string().into()))
            )
            .await,
            Ok(Ok(()))
        ) {
            break;
        }
    }
}

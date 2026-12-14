//! Exclusive leases: only a completely consumed response can return a socket.
//! Dropping a caller, including on timeout, drops the stream with it.
use std::{
    collections::HashSet,
    sync::Mutex,
    time::{Duration, SystemTime},
};
use tokio::{io::AsyncReadExt, net::TcpStream, sync::oneshot, task::JoinHandle};
use tokio_rustls::client::TlsStream;

pub(super) type Connection = TlsStream<TcpStream>;
pub(super) const KEEP_ALIVE: &[u8] = b"nipaplay-mesh/2";
pub(super) const LEGACY_KEEP_ALIVE: &[u8] = b"nipaplay-mesh/1";
pub(super) const SERVER_IDLE: Duration = Duration::from_secs(30);
// Retire well before the server's idle deadline, including after sleep.
const CLIENT_IDLE: Duration = Duration::from_secs(10);
const MAX_IDLE: usize = 24;
const MAX_PER_PEER: usize = 3;

struct Idle {
    device: String,
    host: String,
    port: u16,
    since: SystemTime,
    take: oneshot::Sender<()>,
    socket: JoinHandle<Option<Connection>>,
}

#[derive(Default)]
pub(super) struct Pool(Mutex<Vec<Idle>>);

impl Pool {
    pub(super) fn retain(&self, allowed: &HashSet<String>) {
        self.0
            .lock()
            .unwrap()
            .retain(|entry| allowed.contains(&entry.device));
    }

    pub(super) fn clear(&self) {
        self.0.lock().unwrap().clear();
    }

    pub(super) async fn take(&self, device: &str, host: &str, port: u16) -> Option<Connection> {
        let entry = {
            let mut idle = self.0.lock().unwrap();
            let index = idle.iter().rposition(|e| {
                e.device == device && e.host == host && e.port == port && !e.take.is_closed()
            })?;
            idle.remove(index)
        };
        if entry.since.elapsed().ok()? >= CLIENT_IDLE {
            return None;
        }
        entry.take.send(()).ok()?;
        entry.socket.await.ok()?
    }

    pub(super) fn put(
        &self,
        device: &str,
        host: &str,
        port: u16,
        mut tls: Connection,
        valid: Duration,
    ) {
        let mut idle = self.0.lock().unwrap();
        idle.retain(|e| !e.take.is_closed());
        if idle.iter().filter(|e| e.device == device).count() >= MAX_PER_PEER {
            return;
        }
        if idle.len() >= MAX_IDLE {
            idle.remove(0);
        }
        let (take, requested) = oneshot::channel();
        let socket = tokio::spawn(async move {
            // EOF, a TLS error or unsolicited data all invalidate this socket.
            // Prefer them over checkout if both are ready. No RPC is retried.
            tokio::select! {
                biased;
                _ = tokio::time::sleep(CLIENT_IDLE.min(valid)) => None,
                _ = tls.read_u8() => None,
                checkout = requested => checkout.ok().map(|_| tls),
            }
        });
        idle.push(Idle {
            device: device.into(),
            host: host.into(),
            port,
            since: SystemTime::now(),
            take,
            socket,
        });
    }

    #[cfg(test)]
    pub(super) fn len(&self) -> usize {
        self.0
            .lock()
            .unwrap()
            .iter()
            .filter(|e| !e.take.is_closed())
            .count()
    }
}

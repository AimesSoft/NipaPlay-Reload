mod mesh_pool;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine as _};
use mesh_pool::{Connection, Pool, KEEP_ALIVE, LEGACY_KEEP_ALIVE, SERVER_IDLE};
use ring::{
    rand::SystemRandom,
    signature::{Ed25519KeyPair, KeyPair},
};
use rustls::{
    pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName},
    ClientConfig, RootCertStore, ServerConfig,
};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    future::Future,
    io::{self, Cursor},
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex, RwLock,
    },
    time::{Duration, SystemTime},
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::{mpsc, oneshot, watch, Semaphore},
    time::timeout,
};
use tokio_rustls::{TlsAcceptor, TlsConnector};

pub const MAX_FRAME: usize = 1024 * 1024;
const NETWORK_TIMEOUT: Duration = Duration::from_secs(10);
const CALL_TIMEOUT: Duration = Duration::from_secs(3600);
// The first byte of a request length is always zero (MAX_FRAME = 1 MiB).
// Only a /2 connection between completed requests accepts this control byte.
const PROBE: u8 = 0xff;
const PROBE_TIMEOUT: Duration = Duration::from_secs(2);

fn configure_tcp(tcp: &TcpStream) {
    let _ = tcp.set_nodelay(true);
    let keepalive = socket2::TcpKeepalive::new().with_time(Duration::from_secs(5));
    #[cfg(any(
        target_vendor = "apple",
        target_os = "android",
        target_os = "linux",
        windows
    ))]
    let keepalive = keepalive
        .with_interval(Duration::from_secs(2))
        .with_retries(3);
    // Some platforms restrict per-socket tuning. Probe deadlines do not
    // depend on the kernel accepting these options.
    let _ = socket2::SockRef::from(tcp).set_tcp_keepalive(&keepalive);
}

async fn probe(tls: &mut Connection) -> io::Result<()> {
    tls.write_u8(PROBE).await?;
    tls.flush().await?;
    if tls.read_u8().await? != PROBE {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "invalid mesh probe reply",
        ));
    }
    Ok(())
}

async fn accept_with_retry<T, F, A>(mut accept: A) -> T
where
    A: FnMut() -> F,
    F: Future<Output = io::Result<T>>,
{
    let mut delay = Duration::from_millis(100);
    let mut failed = false;
    loop {
        match accept().await {
            Ok(connection) => {
                if failed {
                    eprintln!("mesh listener recovered after accept failure");
                }
                return connection;
            }
            Err(error) => {
                // EMFILE/ENFILE are temporary resource pressure. Dropping the
                // listener here would leave the running app unreachable forever.
                if !failed {
                    eprintln!("mesh accept failed; keeping listener and retrying: {error}");
                    failed = true;
                }
                tokio::time::sleep(delay).await;
                delay = (delay * 2).min(Duration::from_secs(2));
            }
        }
    }
}

pub fn generate_key() -> Result<Vec<u8>, String> {
    Ed25519KeyPair::generate_pkcs8(&SystemRandom::new())
        .map(|k| k.as_ref().to_vec())
        .map_err(|e| e.to_string())
}
pub fn public_key(private: &[u8]) -> Result<Vec<u8>, String> {
    Ok(Ed25519KeyPair::from_pkcs8(private)
        .map_err(|e| e.to_string())?
        .public_key()
        .as_ref()
        .to_vec())
}
pub fn sign(private: &[u8], message: &[u8]) -> Result<Vec<u8>, String> {
    Ok(Ed25519KeyPair::from_pkcs8(private)
        .map_err(|e| e.to_string())?
        .sign(message)
        .as_ref()
        .to_vec())
}
pub fn device_id(public: &[u8]) -> String {
    B64.encode(Sha256::digest(public))
}

fn certificates(pem: &str) -> Result<Vec<CertificateDer<'static>>, String> {
    let certs = rustls_pemfile::certs(&mut Cursor::new(pem))
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| e.to_string())?;
    if certs.is_empty() {
        return Err("empty certificate chain".into());
    }
    Ok(certs)
}

fn identity(cert: &CertificateDer<'_>) -> Result<(String, String), String> {
    let (_, parsed) =
        x509_parser::parse_x509_certificate(cert.as_ref()).map_err(|e| e.to_string())?;
    if !parsed.validity().is_valid() || parsed.is_ca() {
        return Err("invalid device certificate validity or CA flag".into());
    }
    let key = parsed.public_key();
    if key.algorithm.algorithm.to_id_string() != "1.3.101.112"
        || key.subject_public_key.data.len() != 32
    {
        return Err("device certificate must contain Ed25519 key".into());
    }
    let san = parsed
        .subject_alternative_name()
        .map_err(|e| e.to_string())?
        .ok_or("missing identity SAN")?;
    let uris: Vec<_> = san
        .value
        .general_names
        .iter()
        .filter_map(|n| {
            if let x509_parser::extensions::GeneralName::URI(uri) = n {
                Some(*uri)
            } else {
                None
            }
        })
        .collect();
    if uris.len() != 1 {
        return Err("ambiguous identity SAN".into());
    }
    let (account, device) = uris[0]
        .strip_prefix("nipaplay-mesh://device?account=")
        .and_then(|s| s.split_once("&device="))
        .ok_or("invalid identity SAN")?;
    if device_id(key.subject_public_key.data.as_ref()) != device {
        return Err("device id does not match public key".into());
    }
    Ok((account.into(), device.into()))
}

fn certificate_expiry(cert: &CertificateDer<'_>) -> Result<SystemTime, String> {
    let (_, parsed) =
        x509_parser::parse_x509_certificate(cert.as_ref()).map_err(|e| e.to_string())?;
    let seconds: u64 = parsed
        .validity()
        .not_after
        .timestamp()
        .try_into()
        .map_err(|_| "invalid certificate expiry")?;
    Ok(std::time::UNIX_EPOCH + Duration::from_secs(seconds))
}

pub fn validate_local(
    ca: &str,
    certificate: &str,
    private: &[u8],
    account: &str,
) -> Result<String, String> {
    let leaf = certificates(certificate)?;
    let (owner, device) = identity(&leaf[0])?;
    if owner != account || device != device_id(&public_key(private)?) {
        return Err("local identity mismatch".into());
    }
    let client = client_config(ca, certificate, private)?;
    use rustls::client::danger::ServerCertVerifier;
    let verifier = rustls::client::WebPkiServerVerifier::builder_with_provider(
        Arc::new(roots(ca)?),
        provider(),
    )
    .build()
    .map_err(|e| e.to_string())?;
    verifier
        .verify_server_cert(
            &leaf[0],
            &leaf[1..],
            &server_name(&device)?,
            &[],
            rustls::pki_types::UnixTime::now(),
        )
        .map_err(|e| e.to_string())?;
    drop(client);
    Ok(device)
}
fn roots(ca: &str) -> Result<RootCertStore, String> {
    let mut roots = RootCertStore::empty();
    for cert in certificates(ca)? {
        roots.add(cert).map_err(|e| e.to_string())?;
    }
    Ok(roots)
}
fn provider() -> Arc<rustls::crypto::CryptoProvider> {
    Arc::new(rustls::crypto::ring::default_provider())
}
fn private_key(private: &[u8]) -> PrivateKeyDer<'static> {
    PrivatePkcs8KeyDer::from(private.to_vec()).into()
}
fn client_config(ca: &str, cert: &str, private: &[u8]) -> Result<ClientConfig, String> {
    ClientConfig::builder_with_provider(provider())
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(|e| e.to_string())?
        .with_root_certificates(roots(ca)?)
        .with_client_auth_cert(certificates(cert)?, private_key(private))
        .map_err(|e| e.to_string())
}
fn server_name(device: &str) -> Result<ServerName<'static>, String> {
    ServerName::try_from(device_dns_name(device)?).map_err(|e| e.to_string())
}

pub fn device_dns_name(device: &str) -> Result<String, String> {
    let hash = B64.decode(device).map_err(|_| "invalid device id")?;
    if hash.len() != 32 {
        return Err("invalid device id length".into());
    }
    let hex = hash
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect::<String>();
    Ok(format!(
        "d-{}.{}.mesh.nipaplay.invalid",
        &hex[..32],
        &hex[32..]
    ))
}

pub struct Incoming {
    pub request_id: u64,
    pub device_id: String,
    pub body: String,
}
struct Request {
    incoming: Incoming,
    response: oneshot::Sender<String>,
}
pub struct Node {
    pub port: u16,
    pub device_id: String,
    account: String,
    allowed: RwLock<HashSet<String>>,
    changes: watch::Sender<u64>,
    client: Arc<ClientConfig>,
    pool: Pool,
    expires: SystemTime,
    #[cfg(test)]
    dials: AtomicU64,
    events: tokio::sync::Mutex<mpsc::Receiver<Request>>,
    responses: Mutex<HashMap<u64, oneshot::Sender<String>>>,
    listener: Mutex<Option<tokio::task::JoinHandle<()>>>,
    stopped: std::sync::atomic::AtomicBool,
}

// Remove response handles when a connection is cancelled, expires or vanishes.
// The domain operation may already be running; only its transport is released.
struct PendingResponse<'a> {
    node: &'a Node,
    id: u64,
}
impl Drop for PendingResponse<'_> {
    fn drop(&mut self) {
        self.node.responses.lock().unwrap().remove(&self.id);
    }
}

impl Node {
    pub async fn start(
        ca: String,
        certificate: String,
        private: Vec<u8>,
        account: String,
        allowed: Vec<String>,
        bind: String,
    ) -> Result<Arc<Self>, String> {
        Self::start_inner(ca, certificate, private, account, allowed, bind, true).await
    }

    async fn start_inner(
        ca: String,
        certificate: String,
        private: Vec<u8>,
        account: String,
        allowed: Vec<String>,
        bind: String,
        keep_alive: bool,
    ) -> Result<Arc<Self>, String> {
        let device = validate_local(&ca, &certificate, &private, &account)?;
        let expires = certificate_expiry(&certificates(&certificate)?[0])?;
        let verifier = rustls::server::WebPkiClientVerifier::builder_with_provider(
            Arc::new(roots(&ca)?),
            provider(),
        )
        .build()
        .map_err(|e| e.to_string())?;
        let mut server = ServerConfig::builder_with_provider(provider())
            .with_protocol_versions(&[&rustls::version::TLS13])
            .map_err(|e| e.to_string())?
            .with_client_cert_verifier(verifier)
            .with_single_cert(certificates(&certificate)?, private_key(&private))
            .map_err(|e| e.to_string())?;
        // ALPN is opt-in in both directions. Legacy peers continue to use
        // exactly one request/response and the original wire framing.
        let single_use = TlsAcceptor::from(Arc::new(server.clone()));
        let mut client = client_config(&ca, &certificate, &private)?;
        if keep_alive {
            for protocol in [KEEP_ALIVE, LEGACY_KEEP_ALIVE] {
                server.alpn_protocols.push(protocol.to_vec());
                client.alpn_protocols.push(protocol.to_vec());
            }
        }
        let client = Arc::new(client);
        let listener = TcpListener::bind(bind).await.map_err(|e| e.to_string())?;
        let port = listener.local_addr().map_err(|e| e.to_string())?.port();
        let (events_tx, events_rx) = mpsc::channel(64);
        let (changes, _) = watch::channel(0);
        let node = Arc::new(Self {
            port,
            device_id: device,
            account,
            allowed: RwLock::new(allowed.into_iter().collect()),
            changes,
            client,
            pool: Pool::default(),
            expires,
            #[cfg(test)]
            dials: AtomicU64::new(0),
            events: tokio::sync::Mutex::new(events_rx),
            responses: Mutex::new(HashMap::new()),
            listener: Mutex::new(None),
            stopped: std::sync::atomic::AtomicBool::new(false),
        });
        let weak = Arc::downgrade(&node);
        let acceptor = TlsAcceptor::from(Arc::new(server));
        let slots = Arc::new(Semaphore::new(64));
        let task = tokio::spawn(async move {
            loop {
                let (tcp, _) = accept_with_retry(|| listener.accept()).await;
                let Ok(permit) = slots.clone().try_acquire_owned() else {
                    continue;
                };
                let Some(node) = weak.upgrade() else { break };
                // Reserve half the listener capacity for fresh calls even
                // when many peers keep their connections idle.
                let acceptor = if slots.available_permits() < 32 {
                    single_use.clone()
                } else {
                    acceptor.clone()
                };
                let tx = events_tx.clone();
                tokio::spawn(async move {
                    let _permit = permit;
                    // A refused peer gets EOF; its request never reaches the Harness.
                    if let Err(error) = node.receive(tcp, acceptor, tx).await {
                        eprintln!("mesh connection rejected: {error}");
                    }
                });
            }
        });
        *node.listener.lock().unwrap() = Some(task);
        Ok(node)
    }
    fn valid_for(&self, cert: &CertificateDer<'_>) -> Result<Duration, String> {
        self.expires
            .min(certificate_expiry(cert)?)
            .duration_since(SystemTime::now())
            .map_err(|_| "certificate expired".into())
    }
    fn check_identity(
        &self,
        cert: &CertificateDer<'_>,
        expected: Option<&str>,
    ) -> Result<String, String> {
        let (account, device) = identity(cert)?;
        if account != self.account {
            return Err("account mismatch".into());
        }
        if expected.is_some_and(|id| id != device) {
            return Err("unexpected device".into());
        }
        Ok(device)
    }
    fn check(&self, cert: &CertificateDer<'_>, expected: Option<&str>) -> Result<String, String> {
        let device = self.check_identity(cert, expected)?;
        self.check_device(&device)?;
        Ok(device)
    }
    fn check_device(&self, device: &str) -> Result<(), String> {
        let allowed = self.allowed.read().unwrap();
        if self.stopped.load(Ordering::SeqCst)
            || !allowed.contains(device)
            || !allowed.contains(&self.device_id)
        {
            return Err("device revoked or not registered".into());
        }
        Ok(())
    }
    pub fn update_devices(&self, allowed: Vec<String>) {
        {
            let mut current = self.allowed.write().unwrap();
            *current = allowed.into_iter().collect();
            if current.contains(&self.device_id) {
                self.pool.retain(&current);
            } else {
                self.pool.clear();
            }
        }
        self.changes.send_modify(|version| *version += 1);
    }
    pub fn stop(&self) {
        self.stopped.store(true, Ordering::SeqCst);
        if let Some(task) = self.listener.lock().unwrap().take() {
            task.abort();
        }
        self.pool.clear();
        self.responses.lock().unwrap().clear();
        self.changes.send_modify(|version| *version += 1);
    }
    async fn cancelled(&self, device: &str, mut changes: watch::Receiver<u64>) {
        loop {
            if self.check_device(device).is_err() {
                return;
            }
            if changes.changed().await.is_err() {
                return;
            }
        }
    }
    async fn receive(
        &self,
        tcp: TcpStream,
        acceptor: TlsAcceptor,
        tx: mpsc::Sender<Request>,
    ) -> Result<(), String> {
        let changes = self.changes.subscribe();
        configure_tcp(&tcp);
        let mut tls = timeout(NETWORK_TIMEOUT, acceptor.accept(tcp))
            .await
            .map_err(|_| "TLS handshake timeout")?
            .map_err(|e| e.to_string())?;
        let protocol = tls.get_ref().1.alpn_protocol();
        let probes = protocol == Some(KEEP_ALIVE);
        let reusable = probes || protocol == Some(LEGACY_KEEP_ALIVE);
        let peer = self.check_identity(peer_cert(tls.get_ref().1.peer_certificates())?, None)?;
        if self.check_device(&peer).is_err() {
            if self.stopped.load(Ordering::SeqCst)
                || !self.allowed.read().unwrap().contains(&self.device_id)
            {
                return Err("device revoked or not registered".into());
            }
            static VERIFY_SEQ: AtomicU64 = AtomicU64::new(1 << 62);
            let verify_id = VERIFY_SEQ.fetch_add(1, Ordering::SeqCst);
            let (send, receive) = oneshot::channel();
            if tx
                .send(Request {
                    incoming: Incoming {
                        request_id: verify_id,
                        device_id: peer.clone(),
                        body: "\0mesh-verify-peer".into(),
                    },
                    response: send,
                })
                .await
                .is_ok()
            {
                let _ = timeout(NETWORK_TIMEOUT, receive).await;
            }
            self.check_device(&peer)?;
        }
        let valid = self.valid_for(peer_cert(tls.get_ref().1.peer_certificates())?)?;
        tokio::select! {
            _ = tokio::time::sleep(valid) => Err("certificate expired".into()),
            _ = self.cancelled(&peer, changes) => Ok(()),
            result = async {
                let mut wait = NETWORK_TIMEOUT;
                loop {
                    // Do not hold a pending response slot during idle time.
                    let mut first = [0u8; 1];
                    match timeout(wait, tls.read(&mut first)).await {
                        Err(_) | Ok(Ok(0)) => return Ok(()),
                        Ok(Err(error)) if wait == SERVER_IDLE && error.kind() == io::ErrorKind::UnexpectedEof => return Ok(()),
                        Ok(Err(error)) => return Err(error.to_string()),
                        Ok(Ok(_)) => {}
                    }
                    if probes && wait == SERVER_IDLE && first[0] == PROBE {
                        self.valid_for(peer_cert(tls.get_ref().1.peer_certificates())?)?;
                        self.check_device(&peer)?;
                        tls.write_u8(PROBE).await.map_err(|e| e.to_string())?;
                        tls.flush().await.map_err(|e| e.to_string())?;
                        // One probe only. The next frame must be the actual request.
                        wait = NETWORK_TIMEOUT;
                        continue;
                    }
                    let body = timeout(NETWORK_TIMEOUT, read_frame(&mut tls, first[0]))
                        .await.map_err(|_| "request timeout")??;
                    self.valid_for(peer_cert(tls.get_ref().1.peer_certificates())?)?;
                    self.check_device(&peer)?;
                    timeout(CALL_TIMEOUT, self.serve_one(&mut tls, &peer, &tx, body))
                        .await.map_err(|_| "call timeout")??;
                    if !reusable {
                        return tls.shutdown().await.map_err(|e| e.to_string());
                    }
                    wait = SERVER_IDLE;
                }
            } => result,
        }
    }

    async fn serve_one(
        &self,
        tls: &mut tokio_rustls::server::TlsStream<TcpStream>,
        peer: &str,
        tx: &mpsc::Sender<Request>,
        body: String,
    ) -> Result<(), String> {
        static SEQUENCE: AtomicU64 = AtomicU64::new(1);
        let id = SEQUENCE.fetch_add(1, Ordering::SeqCst);
        let (send, receive) = oneshot::channel();
        let _pending = PendingResponse { node: self, id };
        tx.send(Request {
            incoming: Incoming {
                request_id: id,
                device_id: peer.into(),
                body,
            },
            response: send,
        })
        .await
        .map_err(|_| "node stopped")?;
        // No pipelining. A disconnect still cancels a pending response
        // immediately, even if the harness operation has a long deadline.
        let response = tokio::select! {
            response = receive => response.map_err(|_| "response cancelled")?,
            _ = tls.read_u8() => return Err("peer disconnected".into()),
        };
        self.check_device(peer)?;
        if let Some(spec) = response.strip_prefix("\0mesh-file\n") {
            let parts: Vec<_> = spec.splitn(4, '\n').collect();
            if parts.len() != 4 {
                return Err("invalid file response".into());
            }
            let path = String::from_utf8(B64.decode(parts[0]).map_err(|e| e.to_string())?)
                .map_err(|e| e.to_string())?;
            let offset = parts[1].parse::<u64>().map_err(|e| e.to_string())?;
            let count = parts[2].parse::<usize>().map_err(|e| e.to_string())?;
            let header = parts[3].as_bytes();
            if count > MAX_FRAME || header.len() > MAX_FRAME {
                return Err("byte response too large".into());
            }
            let bytes = tokio::task::spawn_blocking(move || -> Result<Vec<u8>, String> {
                use std::io::{Read, Seek};
                let mut file = std::fs::File::open(path).map_err(|e| e.to_string())?;
                file.seek(std::io::SeekFrom::Start(offset))
                    .map_err(|e| e.to_string())?;
                let mut bytes = vec![0; count];
                file.read_exact(&mut bytes).map_err(|e| e.to_string())?;
                Ok(bytes)
            })
            .await
            .map_err(|e| e.to_string())??;
            tls.write_u32(0x80000000 | header.len() as u32)
                .await
                .map_err(|e| e.to_string())?;
            tls.write_all(header).await.map_err(|e| e.to_string())?;
            tls.write_u32(bytes.len() as u32)
                .await
                .map_err(|e| e.to_string())?;
            tls.write_all(&bytes).await.map_err(|e| e.to_string())?;
        } else {
            write_frame(tls, &response).await?;
        }
        tls.flush().await.map_err(|e| e.to_string())
    }

    pub async fn next(&self) -> Result<Incoming, String> {
        let changes = self.changes.subscribe();
        let mut events = self.events.lock().await;
        loop {
            let request = tokio::select! {
                _ = self.cancelled(&self.device_id, changes.clone()) => return Err("node stopped".into()),
                event = events.recv() => event.ok_or("node stopped")?,
            };
            let mut responses = self.responses.lock().unwrap();
            // Hold the same lock as PendingResponse while checking/inserting,
            // so a disconnect cannot leave a handle behind between the two.
            if request.response.is_closed() {
                continue;
            }
            responses.insert(request.incoming.request_id, request.response);
            return Ok(request.incoming);
        }
    }
    pub fn respond(&self, id: u64, body: String) -> Result<(), String> {
        let send = self
            .responses
            .lock()
            .unwrap()
            .remove(&id)
            .ok_or("request no longer active")?;
        send.send(body).map_err(|_| "peer disconnected".into())
    }
    pub async fn send(
        &self,
        host: &str,
        port: u16,
        device: &str,
        body: &str,
    ) -> Result<Reply, String> {
        self.send_with_timeout(host, port, device, body, CALL_TIMEOUT)
            .await
    }

    /// A caller such as media-file reads may use a shorter total deadline.
    /// Dropping the timed-out future closes its TCP/TLS stream as well.
    pub async fn send_with_timeout(
        &self,
        host: &str,
        port: u16,
        device: &str,
        body: &str,
        call_timeout: Duration,
    ) -> Result<Reply, String> {
        self.check_device(device)
            .map_err(|e| format!("connect: {e}"))?;
        let changes = self.changes.subscribe();
        let mut writing = false;
        let result = tokio::select! {
            _ = self.cancelled(device, changes) => Err("device revoked".into()),
            result = timeout(call_timeout, async {
                let (mut tls, reused) = match self.pool.take(device, host, port).await {
                    Some(tls) => (tls, true),
                    None => (self.connect(host, port, device).await?, false),
                };
                let cert = peer_cert(tls.get_ref().1.peer_certificates())?;
                self.check(cert, Some(device))?;
                let mut valid = self.valid_for(cert)?;
                // A sleeping peer may leave a half-open TCP connection. Check
                // it before sending a long-running operation. Bounded reads
                // (including every video block) don't pay an extra round trip.
                if reused && call_timeout > Duration::from_secs(30) {
                    timeout(PROBE_TIMEOUT.min(valid), probe(&mut tls)).await
                        .map_err(|_| "mesh probe timeout")?
                        .map_err(|e| format!("mesh probe failed: {e}"))?;
                    self.check_device(device)?;
                    valid = self.valid_for(peer_cert(tls.get_ref().1.peer_certificates())?)?;
                }
                // Never reconnect and replay after write_frame has started:
                // the peer may have committed a write despite a lost reply.
                writing = true;
                let response = timeout(valid, async {
                    write_frame(&mut tls, body).await?;
                    read_response(&mut tls).await
                }).await.map_err(|_| "certificate expired")??;
                if tls.get_ref().1.alpn_protocol() == Some(KEEP_ALIVE) {
                    let allowed = self.allowed.read().unwrap();
                    if !self.stopped.load(Ordering::SeqCst)
                        && allowed.contains(device) && allowed.contains(&self.device_id) {
                        if let Ok(left) = self.valid_for(peer_cert(tls.get_ref().1.peer_certificates())?) {
                            self.pool.put(device, host, port, tls, left);
                        }
                    }
                }
                Ok(response)
            }) => result.unwrap_or_else(|_| Err("call timeout".to_owned())),
        };
        result.map_err(|e| if writing { e } else { format!("connect: {e}") })
    }

    async fn connect(&self, host: &str, port: u16, device: &str) -> Result<Connection, String> {
        #[cfg(test)]
        self.dials.fetch_add(1, Ordering::SeqCst);
        let tcp = timeout(NETWORK_TIMEOUT, TcpStream::connect((host, port)))
            .await
            .map_err(|_| "connect timeout")?
            .map_err(|e| e.to_string())?;
        configure_tcp(&tcp);
        timeout(
            NETWORK_TIMEOUT,
            TlsConnector::from(self.client.clone()).connect(server_name(device)?, tcp),
        )
        .await
        .map_err(|_| "TLS handshake timeout")?
        .map_err(|e| e.to_string())
    }
}

fn peer_cert<'a>(
    certs: Option<&'a [CertificateDer<'static>]>,
) -> Result<&'a CertificateDer<'static>, String> {
    certs
        .and_then(|chain| chain.first())
        .ok_or_else(|| "missing peer certificate".into())
}

#[derive(Debug)]
pub struct Reply {
    pub body: String,
    pub data: Option<Vec<u8>>,
}

async fn read_response(tls: &mut Connection) -> Result<Reply, String> {
    let size = tls.read_u32().await.map_err(|e| e.to_string())?;
    let binary = size & 0x80000000 != 0;
    let size = (size & 0x7fffffff) as usize;
    if size == 0 || size > MAX_FRAME {
        return Err("invalid response frame".into());
    }
    let mut header = vec![0; size];
    tls.read_exact(&mut header)
        .await
        .map_err(|e| e.to_string())?;
    let body = String::from_utf8(header).map_err(|e| e.to_string())?;
    if !binary {
        return Ok(Reply { body, data: None });
    }
    let count = tls.read_u32().await.map_err(|e| e.to_string())? as usize;
    if count > MAX_FRAME {
        return Err("invalid byte response length".into());
    }
    let mut bytes = vec![0; count];
    tls.read_exact(&mut bytes)
        .await
        .map_err(|e| e.to_string())?;
    Ok(Reply {
        body,
        data: Some(bytes),
    })
}

async fn read_frame<S: AsyncRead + Unpin>(socket: &mut S, first: u8) -> Result<String, String> {
    let mut header = [first, 0, 0, 0];
    socket
        .read_exact(&mut header[1..])
        .await
        .map_err(|e| e.to_string())?;
    let size = u32::from_be_bytes(header) as usize;
    if size == 0 || size > MAX_FRAME {
        return Err("invalid frame size".into());
    }
    let mut bytes = vec![0; size];
    socket
        .read_exact(&mut bytes)
        .await
        .map_err(|e| e.to_string())?;
    String::from_utf8(bytes).map_err(|_| "invalid UTF-8 frame".into())
}
async fn write_frame<S: AsyncWrite + Unpin>(socket: &mut S, body: &str) -> Result<(), String> {
    if body.is_empty() || body.len() > MAX_FRAME {
        return Err("invalid frame size".into());
    }
    // Small control RPCs should fit in one TLS record.
    let mut frame = Vec::with_capacity(4 + body.len());
    frame.extend_from_slice(&(body.len() as u32).to_be_bytes());
    frame.extend_from_slice(body.as_bytes());
    socket.write_all(&frame).await.map_err(|e| e.to_string())?;
    socket.flush().await.map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn accept_recovers_after_descriptor_exhaustion_and_interruption() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let attempts = std::sync::atomic::AtomicUsize::new(0);
        let accepting = accept_with_retry(|| {
            let listener = &listener;
            let attempt = attempts.fetch_add(1, Ordering::SeqCst);
            async move {
                match attempt {
                    0 => Err(io::Error::from_raw_os_error(24)),
                    1 => Err(io::Error::from_raw_os_error(23)),
                    2 => Err(io::Error::from(io::ErrorKind::Interrupted)),
                    _ => listener.accept().await,
                }
            }
        });
        let connecting = async {
            let mut client = TcpStream::connect(address).await.unwrap();
            client.write_all(b"mesh stays reachable").await.unwrap();
        };
        let (_, accepted) = tokio::join!(connecting, timeout(Duration::from_secs(3), accepting));
        let (mut connection, _) = accepted.expect("listener must recover");
        let mut bytes = [0; 20];
        connection.read_exact(&mut bytes).await.unwrap();
        assert_eq!(&bytes, b"mesh stays reachable");
        assert_eq!(attempts.load(Ordering::SeqCst), 4);
        // The same listener also remains usable for later connections.
        let (client, accepted) = tokio::join!(
            TcpStream::connect(address),
            timeout(
                Duration::from_secs(1),
                accept_with_retry(|| listener.accept())
            ),
        );
        assert!(client.is_ok());
        assert!(accepted.is_ok());
    }
    async fn pair() -> (Arc<Node>, Arc<Node>) {
        pair_with_protocol(true, true).await
    }

    async fn pair_with_protocol(client: bool, server: bool) -> (Arc<Node>, Arc<Node>) {
        use rcgen::{
            BasicConstraints, CertificateParams, ExtendedKeyUsagePurpose, IsCa, Issuer, KeyPair,
            KeyUsagePurpose, SanType,
        };
        let ca_key = KeyPair::generate_for(&rcgen::PKCS_ED25519).unwrap();
        let mut ca_params = CertificateParams::new(Vec::<String>::new()).unwrap();
        ca_params.is_ca = IsCa::Ca(BasicConstraints::Constrained(0));
        ca_params.key_usages = vec![KeyUsagePurpose::KeyCertSign];
        let ca = ca_params.self_signed(&ca_key).unwrap().pem();
        let issuer = Issuer::new(ca_params, ca_key);
        let mut identities = Vec::new();
        for _ in 0..2 {
            let private = generate_key().unwrap();
            let device = device_id(&public_key(&private).unwrap());
            let key = KeyPair::try_from(private.as_slice()).unwrap();
            let mut params =
                CertificateParams::new(vec![device_dns_name(&device).unwrap()]).unwrap();
            params.is_ca = IsCa::ExplicitNoCa;
            params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
            params.extended_key_usages = vec![
                ExtendedKeyUsagePurpose::ServerAuth,
                ExtendedKeyUsagePurpose::ClientAuth,
            ];
            params.subject_alt_names.push(SanType::URI(
                format!("nipaplay-mesh://device?account=test&device={device}")
                    .try_into()
                    .unwrap(),
            ));
            let cert = params.signed_by(&key, &issuer).unwrap().pem();
            identities.push((device, private, cert));
        }
        let allowed = identities.iter().map(|i| i.0.clone()).collect::<Vec<_>>();
        let mut nodes = Vec::new();
        for ((_, private, cert), keep) in identities.into_iter().zip([client, server]) {
            nodes.push(
                Node::start_inner(
                    ca.clone(),
                    cert,
                    private,
                    "test".into(),
                    allowed.clone(),
                    "127.0.0.1:0".into(),
                    keep,
                )
                .await
                .unwrap(),
            );
        }
        (nodes.remove(0), nodes.remove(0))
    }

    async fn exchange(a: &Node, b: &Node, body: &str) {
        let send = a.send("127.0.0.1", b.port, &b.device_id, body);
        let serve = async {
            let message = b.next().await.unwrap();
            assert_eq!(message.device_id, a.device_id);
            assert_eq!(message.body, body);
            b.respond(message.request_id, format!("reply-{body}"))
                .unwrap();
        };
        timeout(Duration::from_secs(3), async {
            let (reply, ()) = tokio::join!(send, serve);
            assert_eq!(reply.unwrap().body, format!("reply-{body}"));
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn reuse_is_negotiated_in_both_directions() {
        for (client, server) in [(true, true), (true, false), (false, true)] {
            let (a, b) = pair_with_protocol(client, server).await;
            for i in 0..10 {
                exchange(&a, &b, &format!("call-{i}")).await;
            }
            assert_eq!(
                a.dials.load(Ordering::SeqCst),
                if client && server { 1 } else { 10 }
            );
            assert_eq!(a.pool.len(), usize::from(client && server));
            assert!(b.responses.lock().unwrap().is_empty());
            a.stop();
            assert_eq!(a.pool.len(), 0);
            b.stop();
        }
    }

    #[tokio::test]
    async fn parallel_leases_are_exclusive_bounded_and_evicted_on_revocation() {
        let (a, b) = pair().await;
        exchange(&a, &b, "warm").await;
        let mut calls = Vec::new();
        for i in 0..5 {
            let a = a.clone();
            let b = b.clone();
            calls.push(tokio::spawn(async move {
                a.send("127.0.0.1", b.port, &b.device_id, &i.to_string())
                    .await
                    .unwrap()
                    .body
            }));
        }
        let mut pending = Vec::new();
        for _ in 0..5 {
            pending.push(
                timeout(Duration::from_secs(3), b.next())
                    .await
                    .unwrap()
                    .unwrap(),
            );
        }
        // An unrelated control request must still make progress.
        exchange(&a, &b, "control").await;
        for message in pending.into_iter().rev() {
            b.respond(message.request_id, message.body).unwrap();
        }
        for (i, call) in calls.into_iter().enumerate() {
            assert_eq!(call.await.unwrap(), i.to_string());
        }
        assert_eq!(a.pool.len(), 3);
        assert_eq!(a.dials.load(Ordering::SeqCst), 6);
        a.update_devices(vec![a.device_id.clone()]);
        assert_eq!(a.pool.len(), 0);
        assert!(a
            .send("127.0.0.1", b.port, &b.device_id, "revoked")
            .await
            .is_err());
        a.stop();
        b.stop();
    }

    #[tokio::test]
    async fn idle_peer_disconnect_is_detected_before_the_next_call() {
        let (a, b) = pair().await;
        exchange(&a, &b, "warm").await;
        assert_eq!(a.pool.len(), 1);
        // Neither another target nor a new listener address on the same
        // device may accidentally receive the old authenticated stream.
        assert!(a
            .pool
            .take(&a.device_id, "127.0.0.1", b.port)
            .await
            .is_none());
        assert!(a
            .pool
            .take(&b.device_id, "127.0.0.2", b.port)
            .await
            .is_none());
        assert!(a
            .pool
            .take(&b.device_id, "127.0.0.1", a.port)
            .await
            .is_none());
        assert_eq!(a.pool.len(), 1);
        b.update_devices(vec![b.device_id.clone()]);
        timeout(Duration::from_secs(2), async {
            while a.pool.len() != 0 {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .unwrap();
        b.update_devices(vec![a.device_id.clone(), b.device_id.clone()]);
        exchange(&a, &b, "new").await;
        assert_eq!(a.dials.load(Ordering::SeqCst), 2);
        a.stop();
        b.stop();
    }

    #[tokio::test]
    async fn a_v1_client_can_still_reuse_without_probes() {
        let (a, b) = pair().await;
        let mut legacy = (*a.client).clone();
        legacy.alpn_protocols = vec![LEGACY_KEEP_ALIVE.to_vec()];
        let tcp = TcpStream::connect(("127.0.0.1", b.port)).await.unwrap();
        let mut tls = TlsConnector::from(Arc::new(legacy))
            .connect(server_name(&b.device_id).unwrap(), tcp)
            .await
            .unwrap();
        assert_eq!(tls.get_ref().1.alpn_protocol(), Some(LEGACY_KEEP_ALIVE));
        for body in ["first", "second"] {
            write_frame(&mut tls, body).await.unwrap();
            let request = timeout(NETWORK_TIMEOUT, b.next()).await.unwrap().unwrap();
            assert_eq!(request.body, body);
            b.respond(request.request_id, body.into()).unwrap();
            assert_eq!(read_response(&mut tls).await.unwrap().body, body);
        }
        a.stop();
        b.stop();
    }

    #[tokio::test]
    async fn a_silent_pooled_connection_fails_before_a_long_call_is_sent() {
        let (a, b) = pair().await;
        let relay = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = relay.local_addr().unwrap().port();
        let (ready, pause) = oneshot::channel();
        let warm = async {
            let send = a.send("127.0.0.1", port, &b.device_id, "warm");
            let serve = async {
                let message = b.next().await.unwrap();
                b.respond(message.request_id, "ok".into()).unwrap();
            };
            let (reply, ()) = tokio::join!(send, serve);
            assert_eq!(reply.unwrap().body, "ok");
            ready.send(()).unwrap();
        };
        let bridge = async {
            let (mut client, _) = relay.accept().await.unwrap();
            let mut server = TcpStream::connect(("127.0.0.1", b.port)).await.unwrap();
            tokio::select! {
                _ = tokio::io::copy_bidirectional(&mut client, &mut server) =>
                    panic!("relay closed before warmup"),
                _ = pause => {}
            }
            (client, server)
        };
        let ((), (mut client, mut server)) =
            timeout(Duration::from_secs(3), async { tokio::join!(warm, bridge) })
                .await
                .unwrap();

        // Both TCP sockets remain open and ACK data, but nothing reaches
        // the peer. OS keepalive alone cannot detect this case.
        let error = timeout(
            PROBE_TIMEOUT + Duration::from_secs(1),
            a.send("127.0.0.1", port, &b.device_id, "write exactly once"),
        )
        .await
        .unwrap()
        .unwrap_err();
        assert_eq!(error, "connect: mesh probe timeout");
        assert_eq!(a.pool.len(), 0);
        assert_eq!(a.dials.load(Ordering::SeqCst), 1);
        // Drain anything the caller wrote, even after its deadline. Neither
        // the control byte nor the operation may appear in the RPC queue.
        tokio::io::copy(&mut client, &mut server).await.unwrap();
        assert!(timeout(Duration::from_millis(100), b.next()).await.is_err());
        exchange(&a, &b, "other route").await;
        a.stop();
        b.stop();
    }

    #[tokio::test]
    async fn an_unexpected_pooled_certificate_is_a_connect_error() {
        let (a, b) = pair().await;
        exchange(&a, &b, "warm").await;
        let tls = a
            .pool
            .take(&b.device_id, "127.0.0.1", b.port)
            .await
            .unwrap();
        assert!(socket2::SockRef::from(tls.get_ref().0).keepalive().unwrap());
        // Simulate a stale entry filed under a different allowed device.
        a.pool
            .put(&a.device_id, "127.0.0.1", b.port, tls, NETWORK_TIMEOUT);
        let error = a
            .send("127.0.0.1", b.port, &a.device_id, "write")
            .await
            .unwrap_err();
        assert_eq!(error, "connect: unexpected device");
        assert_eq!(a.pool.len(), 0);
        assert_eq!(a.dials.load(Ordering::SeqCst), 1);
        a.stop();
        b.stop();
    }

    #[tokio::test]
    async fn failed_response_is_never_replayed_or_returned_to_the_pool() {
        let (a, b) = pair().await;
        exchange(&a, &b, "warm").await;
        let send = a.send("127.0.0.1", b.port, &b.device_id, "write");
        let serve = async {
            let request = b.next().await.unwrap();
            assert_eq!(request.body, "write");
            // The operation ran but its response cannot be framed.
            b.respond(request.request_id, "x".repeat(MAX_FRAME + 1))
                .unwrap();
        };
        timeout(Duration::from_secs(3), async {
            let (reply, ()) = tokio::join!(send, serve);
            assert!(!reply.unwrap_err().starts_with("connect:"));
        })
        .await
        .unwrap();
        assert_eq!(a.pool.len(), 0);
        assert_eq!(a.dials.load(Ordering::SeqCst), 1);
        exchange(&a, &b, "check receipt").await;
        assert_eq!(a.dials.load(Ordering::SeqCst), 2);
        a.stop();
        b.stop();
    }

    async fn wait_for_released(node: &Node) {
        timeout(Duration::from_secs(2), async {
            while !node.responses.lock().unwrap().is_empty() {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("disconnected response handle must be released");
    }

    #[tokio::test]
    async fn short_deadline_closes_the_socket_and_releases_the_peer_response_slot() {
        let (a, b) = pair().await;
        exchange(&a, &b, "warm").await;
        let caller = a.clone();
        let peer = b.device_id.clone();
        let port = b.port;
        let task = tokio::spawn(async move {
            caller
                .send_with_timeout(
                    "127.0.0.1",
                    port,
                    &peer,
                    "stalled read",
                    Duration::from_millis(200),
                )
                .await
        });
        let incoming = timeout(Duration::from_secs(2), b.next())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(incoming.body, "stalled read");
        assert_eq!(task.await.unwrap().unwrap_err(), "call timeout");
        wait_for_released(&b).await;
        assert!(b.respond(incoming.request_id, "too late".into()).is_err());
        a.stop();
        b.stop();
    }

    #[tokio::test]
    async fn cancelling_a_caller_releases_its_slot_and_other_calls_still_work() {
        let (a, b) = pair().await;
        exchange(&a, &b, "warm").await;
        let caller = a.clone();
        let peer = b.device_id.clone();
        let port = b.port;
        let task = tokio::spawn(async move {
            caller
                .send("127.0.0.1", port, &peer, "cancelled call")
                .await
        });
        b.next().await.unwrap();
        task.abort();
        assert!(task.await.unwrap_err().is_cancelled());
        wait_for_released(&b).await;
        let caller = a.clone();
        let peer = b.device_id.clone();
        let task =
            tokio::spawn(async move { caller.send("127.0.0.1", port, &peer, "long task").await });
        let request = b.next().await.unwrap();
        tokio::time::sleep(Duration::from_millis(250)).await;
        b.respond(request.request_id, "completed once".into())
            .unwrap();
        assert_eq!(task.await.unwrap().unwrap().body, "completed once");
        a.stop();
        b.stop();
    }

    #[test]
    fn every_base64url_device_id_prefix_is_accepted_by_the_standard_dns_validator() {
        for first in 0..=255 {
            let mut hash = [0xff; 32];
            hash[0] = first;
            let device = B64.encode(hash);
            assert!(
                server_name(&device).is_ok(),
                "DNS binding must work for {device}"
            );
        }
    }
    #[tokio::test]
    async fn send_to_unreachable_port_reports_connect_stage_prefix() {
        let (a, b) = pair().await;
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let unused_port = listener.local_addr().unwrap().port();
        drop(listener);
        let err = a
            .send("127.0.0.1", unused_port, &b.device_id, "write")
            .await
            .unwrap_err();
        assert!(
            err.starts_with("connect:"),
            "expected connect: prefix, got {err}"
        );
        a.stop();
        b.stop();
    }
}

//! Admission is independent of the download UI. A read lease spans each FRB
//! operation, *including* constructing the session. No detached session may be
//! published after configure(false) returns. The atomic flags are also the
//! entire status API, so polling never builds a runtime or waits on shutdown.
use super::{torrent_log, TorrentRuntime};
use librqbit::Session;
use std::sync::{
    atomic::{AtomicI32, Ordering::SeqCst},
    Arc, Mutex, OnceLock, RwLock, RwLockReadGuard,
};
use std::time::Duration;

const ENABLED: i32 = 1;
const SEED: i32 = 2;
const INITIALIZED: i32 = 4;
const STOPPING: i32 = 8;
pub(super) const DISABLED: &str = "Native BT engine is disabled or stopping";

pub(super) static ENGINE: Engine = Engine::new();

pub(super) struct Engine {
    flags: AtomicI32,
    changes: Mutex<()>,
    slot: RwLock<OnceLock<TorrentRuntime>>,
}

impl Engine {
    const fn new() -> Self {
        Self {
            flags: AtomicI32::new(0),
            changes: Mutex::new(()),
            slot: RwLock::new(OnceLock::new()),
        }
    }

    pub(super) fn enabled(&self) -> bool {
        self.flags.load(SeqCst) & (ENABLED | STOPPING) == ENABLED
    }

    pub(super) fn seed(&self) -> bool {
        self.flags.load(SeqCst) & SEED != 0
    }

    pub(super) fn enter(&self) -> Result<RwLockReadGuard<'_, OnceLock<TorrentRuntime>>, String> {
        if !self.enabled() {
            return Err(DISABLED.into());
        }
        let guard = self.slot.read().map_err(|_| "BT runtime lock poisoned")?;
        if !self.enabled() {
            return Err(DISABLED.into());
        }
        Ok(guard)
    }

    pub(super) fn initialized(&self) {
        self.flags.fetch_or(INITIALIZED, SeqCst);
    }

    fn configure(&self, desired: i32) -> Result<i32, String> {
        if !(0..=3).contains(&desired) {
            return Err("Invalid BT flags".into());
        }
        let _change = self.changes.lock().map_err(|_| "BT policy lock poisoned")?;
        let current = self.flags.load(SeqCst);
        if current & (ENABLED | SEED | STOPPING) == desired {
            return Ok(current);
        }
        // Completion policy is live, not a Session option. Keep the session,
        // in-flight previews and initialization intact. Atomic RMW preserves an
        // INITIALIZED bit concurrently published by torrent_init_session.
        if current & (ENABLED | STOPPING) == desired & ENABLED {
            return Ok(self.flags.fetch_xor(SEED, SeqCst) ^ SEED);
        }
        // Preserve the outgoing generation's completion policy through drain.
        self.flags.store(STOPPING | (current & (INITIALIZED | SEED)), SeqCst);
        if let Some(rt) = self
            .slot
            .read()
            .map_err(|_| "BT runtime lock poisoned")?
            .get()
        {
            rt.interrupt();
        }
        let mut slot = self.slot.write().map_err(|_| "BT runtime lock poisoned")?;
        if let Some(rt) = slot.take() {
            rt.shutdown();
        }
        self.flags.store(desired, SeqCst);
        Ok(desired)
    }
}

/// Stable, pointer-free ABI. -1 reads flags; 0..=3 sets enabled (bit 0) and
/// seed-after-completion (bit 1). Bits 2/3 report initialized/stopping. Errors
/// are negative. Dart invokes blocking changes from a worker isolate.
#[flutter_rust_bridge::frb(ignore)]
#[no_mangle]
pub extern "C" fn nipaplay_torrent_engine_v1(command: i32) -> i32 {
    if command == -1 {
        return ENGINE.flags.load(SeqCst);
    }
    std::panic::catch_unwind(|| ENGINE.configure(command).unwrap_or(-1)).unwrap_or(-2)
}

#[cfg(feature = "headless")]
pub(super) fn enable_headless() -> Result<(), String> {
    // The standalone host has its own explicit configure operation and does
    // not load the desktop Dart bridge. Preserve its prior upload policy.
    ENGINE.configure(ENABLED | SEED).map(|_| ())
}

impl TorrentRuntime {
    fn interrupt(&self) {
        // Do not wait for the write lease while a preview is resolving or a
        // restore is fetching missing magnet metadata.
        if let Some(abort) = self
            .init_abort
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            abort.abort();
        }
        let mut previews = self.previews.lock().unwrap_or_else(|e| e.into_inner());
        for (_, request) in previews.requests.drain() {
            request.abort.abort();
        }
    }

    fn shutdown(self) {
        self.interrupt();
        drop(
            self.stream_server
                .into_inner()
                .unwrap_or_else(|e| e.into_inner()),
        );
        drop(self.api.into_inner().unwrap_or_else(|e| e.into_inner()));
        if let Some(session) = self.session.into_inner().unwrap_or_else(|e| e.into_inner()) {
            // Drain the completion policy's persistence update before stop.
            // Session::stop pauses in memory, NOT via Session::pause, so it
            // doesn't overwrite user pause flags for incomplete torrents.
            self.runtime.block_on(async {
                let _guard = self.mutations.lock().await;
                if !ENGINE.seed() {
                    pause_finished(&session).await;
                }
                session.stop().await;
            });
        }
        // Own the executor per generation. This closes any unjoined network
        // work (including DHT) before admitting the next generation.
        drop(self.runtime);
    }
}

// Keep normal peer exchange while downloading. Persist pauses for completed
// items even without an active Dart task or UI polling.
async fn pause_finished(session: &Arc<Session>) {
    let handles = session.with_torrents(|all| {
        all.filter(|(_, t)| !t.is_paused())
            .map(|(_, t)| t.clone())
            .collect::<Vec<_>>()
    });
    for handle in handles {
        if ENGINE.seed() {
            break;
        }
        if handle.stats().finished {
            if let Err(e) = session.pause(&handle).await {
                torrent_log(format_args!("cannot pause completed torrent: {e:#}"));
            }
        }
    }
}

pub(super) fn watch_completion(state: &TorrentRuntime, session: &Arc<Session>) {
    let weak = Arc::downgrade(session);
    let mutations = state.mutations.clone();
    state.runtime.spawn(async move {
        loop {
            {
                let _guard = mutations.lock().await;
                let Some(session) = weak.upgrade() else { break };
                if session.cancellation_token().is_cancelled() {
                    break;
                }
                if !ENGINE.seed() {
                    pause_finished(&session).await;
                }
            }
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
    });
}

#[cfg(all(test, not(feature = "headless")))]
mod tests {
    use super::super::*;
    use super::{nipaplay_torrent_engine_v1 as configure, ENABLED, INITIALIZED, SEED, STOPPING};

    // One test owns the entire process-global lifecycle. No tracker, LSD,
    // DHT or initial peers; the only bytes come from this temporary directory.
    #[test]
    fn offline_lifecycle_restores_only_allowed_work() {
        let root = std::env::temp_dir().join(format!(
            "nipa-bt-policy-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let dir = root.to_str().unwrap().to_string();
        let init = || torrent_init_session(dir.clone(), Some(dir.clone()));
        assert_eq!(configure(-1), 0);
        assert!(init().is_err());
        assert!(torrent_list(dir.clone()).is_err());
        assert!(torrent_begin_preview().is_err());
        assert!(torrent_resume(1).is_err());
        assert!(configure(77) < 0);
        assert_eq!(configure(ENABLED | SEED), ENABLED | SEED);
        assert!(torrent_list(dir.clone()).unwrap().contains("[]"));
        assert!(!root.exists());
        assert!(ENGINE.enter().unwrap().get().is_none());

        // Hold an operation open. Shutdown must reject further entries and
        // cancel outstanding preview/initialization work BEFORE draining it.
        let preview = torrent_begin_preview().unwrap();
        let lease = ENGINE.enter().unwrap();
        let rt = lease.get().unwrap();
        let (abort, _) = AbortHandle::new_pair();
        *rt.init_abort.lock().unwrap() = Some(abort.clone());
        let closing = thread::spawn(|| configure(0));
        let start = std::time::Instant::now();
        while !abort.is_aborted() || !rt.previews.lock().unwrap().requests.is_empty() {
            assert!(start.elapsed() < Duration::from_secs(3));
            thread::yield_now();
        }
        assert_eq!(configure(-1), STOPPING | SEED);
        assert!(init().is_err());
        drop(lease);
        assert_eq!(closing.join().unwrap(), 0);
        assert_eq!(configure(ENABLED | SEED), ENABLED | SEED);
        assert_ne!(torrent_begin_preview().unwrap(), preview);
        init().unwrap();
        assert_eq!(configure(-1), ENABLED | SEED | INITIALIZED);
        std::fs::write(root.join("done.mp4"), b"a").unwrap();
        let add = |name: &str, paused| {
            let mut bytes =
                format!("d4:infod6:lengthi1e4:name8:{name}12:piece lengthi16384e6:pieces20:")
                    .into_bytes();
            // SHA-1 of the one-byte test fixture "a".
            bytes.extend_from_slice(b"\x86\xf7\xe4\x37\xfa\xa5\xa7\xfc\xe1\x5d\x1d\xdc\xb9\xea\xea\xea\x37\x76\x67\xb8ee");
            let lease = ENGINE.enter().unwrap();
            let state = lease.get().unwrap();
            let data = add_to_session(
                state,
                AddTorrent::from_bytes(bytes),
                AddTorrentOptions {
                    paused,
                    ..add_torrent_options(dir.clone(), None)
                },
            )
            .unwrap();
            let id = serde_json::from_str::<serde_json::Value>(&data).unwrap()["id"]
                .as_u64()
                .unwrap() as usize;
            id
        };
        let done = add("done.mp4", false);
        let active = add("part.mp4", false);
        let paused = add("hold.mp4", true);
        let check = |id: usize, finished: bool, is_paused: bool| {
            let lease = ENGINE.enter().unwrap();
            let state = lease.get().unwrap();
            let handle = current_session(state).unwrap().get(id.into()).unwrap();
            state.runtime.block_on(async {
                tokio::time::timeout(Duration::from_secs(5), async {
                    handle.wait_until_initialized().await.unwrap();
                    while !ENGINE.seed() && finished && !handle.is_paused() {
                        tokio::time::sleep(Duration::from_millis(20)).await;
                    }
                })
                .await
                .unwrap();
            });
            assert_eq!(handle.stats().finished, finished);
            assert_eq!(handle.is_paused(), is_paused);
        };
        check(done, true, false);
        check(active, false, false);
        check(paused, false, true);
        let original = {
            let lease = ENGINE.enter().unwrap();
            current_session(lease.get().unwrap()).unwrap()
        };
        assert_eq!(configure(ENABLED), ENABLED | INITIALIZED);
        check(done, true, true);
        check(active, false, false);
        check(paused, false, true);
        assert!(torrent_resume(done as i32).is_err());
        assert_eq!(configure(ENABLED | SEED), ENABLED | SEED | INITIALIZED);
        {
            let lease = ENGINE.enter().unwrap();
            let live = current_session(lease.get().unwrap()).unwrap();
            assert!(Arc::ptr_eq(&original, &live));
        }
        drop(original);
        check(active, false, false);
        check(paused, false, true);
        check(done, true, true);
        assert_eq!(configure(0), 0);
        assert_eq!(configure(ENABLED | SEED), ENABLED | SEED);
        init().unwrap();
        check(done, true, true);
        check(active, false, false);
        check(paused, false, true);
        torrent_resume(done as i32).unwrap();
        check(done, true, false);
        assert_eq!(configure(0), 0);
        assert_eq!(std::fs::read(root.join("done.mp4")).unwrap(), b"a");
        assert!(
            root.is_absolute()
                && root
                    .file_name()
                    .unwrap()
                    .to_string_lossy()
                    .starts_with("nipa-bt-policy-")
        );
        std::fs::remove_dir_all(root).unwrap();
    }
}

use std::ffi::{CString, OsStr, c_char, c_int};
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::ptr::NonNull;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use crate::mac::{FsEventsStream, QOS_USER_INITIATED, set_thread_qos};

const MAX_HITS: usize = 256;
const MAX_PATH: usize = 4096;
const WATCH_LATENCY_S: f64 = 0.2;
const COALESCE_DEBOUNCE: Duration = Duration::from_millis(120);

static TMP_GEN: AtomicU64 = AtomicU64::new(0);

#[repr(C)]
struct RawIndex {
    _opaque: [u8; 0],
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct RawHit {
    id: u32,
    score: i32,
}

unsafe extern "C" {
    fn ns_index_build(root: *const c_char, out_path: *const c_char) -> c_int;
    fn ns_index_open(path: *const c_char, out: *mut *mut RawIndex) -> c_int;
    fn ns_index_close(index: *mut RawIndex);
    fn ns_index_count(index: *const RawIndex) -> u32;
    fn ns_search(index: *const RawIndex, query: *const c_char, out: *mut RawHit, cap: u32) -> u32;
    fn ns_relative_path(index: *const RawIndex, id: u32, buf: *mut c_char, cap: u32) -> u32;
    fn ns_is_dir(index: *const RawIndex, id: u32) -> bool;
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Found {
    pub path: PathBuf,
    pub folder: bool,
    pub score: i32,
}

pub struct FileIndex {
    root: PathBuf,
    raw: NonNull<RawIndex>,
}

// SAFETY: `core/src/c_api.zig` documents that an open `ns_index` handle is an
// immutable read-only memory mapping; `ns_index_close` only runs in `Drop`.
unsafe impl Send for FileIndex {}
// SAFETY: `ns_index_count`, `ns_search`, `ns_relative_path`, and `ns_is_dir`
// take `*const Handle`, allocate nothing, and only read the immutable mapping.
unsafe impl Sync for FileIndex {}

impl FileIndex {
    pub fn build(root: &Path, at: &Path) -> io::Result<FileIndex> {
        let (from, to) = (c_path(root)?, c_path(at)?);
        check(unsafe { ns_index_build(from.as_ptr(), to.as_ptr()) })?;
        Self::open(root, at)
    }

    pub fn build_atomic(root: &Path, at: &Path) -> io::Result<FileIndex> {
        if let Some(parent) = at.parent()
            && !parent.as_os_str().is_empty()
        {
            std::fs::create_dir_all(parent)?;
        }
        let generation = TMP_GEN.fetch_add(1, Ordering::Relaxed);
        let mut tmp_os = at.as_os_str().to_os_string();
        tmp_os.push(format!(".{}.{generation}.tmp", std::process::id()));
        let tmp_path = PathBuf::from(tmp_os);

        let (from, to) = (c_path(root)?, c_path(&tmp_path)?);
        if let Err(err) = check(unsafe { ns_index_build(from.as_ptr(), to.as_ptr()) }) {
            let _ = std::fs::remove_file(&tmp_path);
            return Err(err);
        }
        if let Err(err) = std::fs::rename(&tmp_path, at) {
            let _ = std::fs::remove_file(&tmp_path);
            return Err(err);
        }
        Self::open(root, at)
    }

    pub fn open(root: &Path, at: &Path) -> io::Result<FileIndex> {
        let to = c_path(at)?;
        let mut raw = std::ptr::null_mut();
        check(unsafe { ns_index_open(to.as_ptr(), &mut raw) })?;
        let raw = NonNull::new(raw).ok_or_else(|| io::Error::other("the index did not open"))?;
        Ok(FileIndex {
            root: root.to_owned(),
            raw,
        })
    }

    pub fn count(&self) -> u32 {
        unsafe { ns_index_count(self.raw.as_ptr()) }
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    pub fn search(&self, query: &str) -> Vec<Found> {
        let Ok(query) = CString::new(query) else {
            return Vec::new();
        };
        let mut hits = [RawHit::default(); MAX_HITS];
        let found = unsafe {
            ns_search(
                self.raw.as_ptr(),
                query.as_ptr(),
                hits.as_mut_ptr(),
                MAX_HITS as u32,
            )
        };
        hits.iter()
            .take(found as usize)
            .filter_map(|hit| self.found(hit.id, hit.score))
            .collect()
    }

    fn found(&self, id: u32, score: i32) -> Option<Found> {
        let mut buf = [0u8; MAX_PATH];
        let len = unsafe {
            ns_relative_path(
                self.raw.as_ptr(),
                id,
                buf.as_mut_ptr().cast(),
                MAX_PATH as u32,
            )
        };
        let path = buf.get(..len as usize).filter(|path| !path.is_empty())?;
        Some(Found {
            path: self.root.join(OsStr::from_bytes(path)),
            folder: unsafe { ns_is_dir(self.raw.as_ptr(), id) },
            score,
        })
    }
}

impl Drop for FileIndex {
    fn drop(&mut self) {
        unsafe { ns_index_close(self.raw.as_ptr()) }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SearchReply {
    pub seq: u64,
    pub query: String,
    pub hits: Vec<Found>,
}

struct SearchJob {
    seq: u64,
    index: Arc<FileIndex>,
    query: String,
}

struct SearchMailbox {
    pending: Option<SearchJob>,
    test_delay: Option<Duration>,
    stopped: bool,
}

struct SearchShared {
    mailbox: Mutex<SearchMailbox>,
    cond: Condvar,
}

pub struct AsyncSearcher {
    shared: Arc<SearchShared>,
    worker: Option<JoinHandle<()>>,
}

impl AsyncSearcher {
    pub fn spawn(tx: coffee::Sender<SearchReply>) -> AsyncSearcher {
        let shared = Arc::new(SearchShared {
            mailbox: Mutex::new(SearchMailbox {
                pending: None,
                test_delay: None,
                stopped: false,
            }),
            cond: Condvar::new(),
        });
        let worker_shared = Arc::clone(&shared);
        let worker = thread::Builder::new()
            .name("nanospot-search".into())
            .spawn(move || search_worker(worker_shared, tx))
            .ok();
        AsyncSearcher { shared, worker }
    }

    pub fn submit(&self, seq: u64, index: Arc<FileIndex>, query: String) {
        let mut mailbox = self
            .shared
            .mailbox
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if mailbox.stopped {
            return;
        }
        mailbox.pending = Some(SearchJob { seq, index, query });
        self.shared.cond.notify_one();
    }

    pub fn set_test_delay(&self, delay: Option<Duration>) {
        let mut mailbox = self
            .shared
            .mailbox
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        mailbox.test_delay = delay;
    }
}

impl Drop for AsyncSearcher {
    fn drop(&mut self) {
        {
            let mut mailbox = self
                .shared
                .mailbox
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            mailbox.stopped = true;
            mailbox.pending = None;
            self.shared.cond.notify_all();
        }
        if let Some(handle) = self.worker.take() {
            let _ = handle.join();
        }
    }
}

fn search_worker(shared: Arc<SearchShared>, tx: coffee::Sender<SearchReply>) {
    set_thread_qos(QOS_USER_INITIATED);
    loop {
        let (mut job, delay) = {
            let mut mailbox = shared.mailbox.lock().unwrap_or_else(|e| e.into_inner());
            while !mailbox.stopped && mailbox.pending.is_none() {
                mailbox = shared.cond.wait(mailbox).unwrap_or_else(|e| e.into_inner());
            }
            if mailbox.stopped {
                return;
            }
            let Some(job) = mailbox.pending.take() else {
                continue;
            };
            (job, mailbox.test_delay)
        };

        if let Some(delay) = delay
            && !delay.is_zero()
        {
            let deadline = Instant::now() + delay;
            let mut mailbox = shared.mailbox.lock().unwrap_or_else(|e| e.into_inner());
            while !mailbox.stopped {
                let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                    break;
                };
                let (guard, _) = shared
                    .cond
                    .wait_timeout(mailbox, remaining)
                    .unwrap_or_else(|e| e.into_inner());
                mailbox = guard;
            }
            if mailbox.stopped {
                return;
            }
            if let Some(newer) = mailbox.pending.take() {
                job = newer;
            }
        }

        if tx.is_closed() {
            return;
        }
        let hits = job.index.search(&job.query);
        tx.send(SearchReply {
            seq: job.seq,
            query: job.query,
            hits,
        });
    }
}

/// Returns true when `changed` is the index file itself, a path beneath it, or
/// a sibling temp/WAL artifact sharing its exact file name prefix (such as
/// `names.flix.tmp` or `names.flix.1234.0.tmp`).
pub fn is_index_artifact(changed: &Path, index_path: &Path) -> bool {
    if changed == index_path || changed.starts_with(index_path) {
        return true;
    }
    if changed.parent() != index_path.parent() {
        return false;
    }
    let (Some(changed_name), Some(index_name)) = (changed.file_name(), index_path.file_name())
    else {
        return false;
    };
    let changed_bytes = changed_name.as_bytes();
    let index_bytes = index_name.as_bytes();
    if index_bytes.is_empty() {
        return false;
    }
    let Some(suffix) = changed_bytes.strip_prefix(index_bytes) else {
        return false;
    };
    suffix.is_empty() || suffix.starts_with(b".") || suffix.starts_with(b"-")
}

struct WatchState {
    dirty: bool,
    last_event: Instant,
    stopped: bool,
}

struct WatchShared {
    state: Mutex<WatchState>,
    cond: Condvar,
}

pub struct IndexWatcher {
    stream: Option<FsEventsStream>,
    shared: Arc<WatchShared>,
    worker: Option<JoinHandle<()>>,
}

impl IndexWatcher {
    pub fn start(
        root: PathBuf,
        index_path: PathBuf,
        tx: coffee::Sender<io::Result<Arc<FileIndex>>>,
    ) -> Option<IndexWatcher> {
        let shared = Arc::new(WatchShared {
            state: Mutex::new(WatchState {
                dirty: false,
                last_event: Instant::now(),
                stopped: false,
            }),
            cond: Condvar::new(),
        });

        let canon_index = canonicalize_with_parent(&index_path);
        let cb_shared = Arc::clone(&shared);
        let cb_index = index_path.clone();
        let cb_canon = canon_index;
        let on_events: Box<dyn Fn(Vec<PathBuf>, bool) + Send> = Box::new(move |paths, rescan| {
            let relevant = rescan
                || paths.iter().any(|p| {
                    !is_index_artifact(p, &cb_index)
                        && cb_canon
                            .as_deref()
                            .is_none_or(|canon| !is_index_artifact(p, canon))
                });
            if !relevant {
                return;
            }
            let mut state = cb_shared.state.lock().unwrap_or_else(|e| e.into_inner());
            if state.stopped {
                return;
            }
            state.dirty = true;
            state.last_event = Instant::now();
            cb_shared.cond.notify_one();
        });

        let stream = FsEventsStream::start(&root, WATCH_LATENCY_S, on_events)?;

        let worker_shared = Arc::clone(&shared);
        let worker = thread::Builder::new()
            .name("nanospot-index-watch".into())
            .spawn(move || watch_worker(worker_shared, root, index_path, tx))
            .ok()?;

        Some(IndexWatcher {
            stream: Some(stream),
            shared,
            worker: Some(worker),
        })
    }
}

impl Drop for IndexWatcher {
    fn drop(&mut self) {
        // Stop FSEvents first so no more callbacks fire while tearing down the rebuild thread.
        self.stream.take();
        {
            let mut state = self.shared.state.lock().unwrap_or_else(|e| e.into_inner());
            state.stopped = true;
            state.dirty = false;
            self.shared.cond.notify_all();
        }
        if let Some(handle) = self.worker.take() {
            let _ = handle.join();
        }
    }
}

fn watch_worker(
    shared: Arc<WatchShared>,
    root: PathBuf,
    index_path: PathBuf,
    tx: coffee::Sender<io::Result<Arc<FileIndex>>>,
) {
    set_thread_qos(QOS_USER_INITIATED);
    loop {
        {
            let mut state = shared.state.lock().unwrap_or_else(|e| e.into_inner());
            while !state.stopped && !state.dirty {
                state = shared.cond.wait(state).unwrap_or_else(|e| e.into_inner());
            }
            if state.stopped {
                return;
            }
            loop {
                if state.stopped {
                    return;
                }
                let elapsed = state.last_event.elapsed();
                if elapsed >= COALESCE_DEBOUNCE {
                    state.dirty = false;
                    break;
                }
                let remaining = COALESCE_DEBOUNCE - elapsed;
                let (guard, _) = shared
                    .cond
                    .wait_timeout(state, remaining)
                    .unwrap_or_else(|e| e.into_inner());
                state = guard;
            }
        }

        if tx.is_closed() {
            return;
        }
        let rebuilt = FileIndex::build_atomic(&root, &index_path).map(Arc::new);
        let stopped = shared
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .stopped;
        if stopped || tx.is_closed() {
            return;
        }
        tx.send(rebuilt);
    }
}

fn canonicalize_with_parent(path: &Path) -> Option<PathBuf> {
    let parent = path.parent()?;
    let file_name = path.file_name()?;
    let canon_parent = std::fs::canonicalize(parent).ok()?;
    let canon = canon_parent.join(file_name);
    (canon != path).then_some(canon)
}

fn c_path(path: &Path) -> io::Result<CString> {
    CString::new(path.as_os_str().as_bytes()).map_err(io::Error::other)
}

fn check(code: c_int) -> io::Result<()> {
    if code >= 0 {
        return Ok(());
    }
    Err(io::Error::other(format!("nanospot-core error {code}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn index_artifact_matches_self_children_and_temp_siblings() {
        let index = Path::new("/Users/u/Library/Application Support/Nanospot/names.flix");
        assert!(is_index_artifact(index, index));
        assert!(is_index_artifact(
            Path::new("/Users/u/Library/Application Support/Nanospot/names.flix/sub"),
            index
        ));
        assert!(is_index_artifact(
            Path::new("/Users/u/Library/Application Support/Nanospot/names.flix.tmp"),
            index
        ));
        assert!(is_index_artifact(
            Path::new("/Users/u/Library/Application Support/Nanospot/names.flix.1234.7.tmp"),
            index
        ));
        assert!(is_index_artifact(
            Path::new("/Users/u/Library/Application Support/Nanospot/names.flix-wal"),
            index
        ));
        assert!(!is_index_artifact(
            Path::new("/Users/u/Library/Application Support/Nanospot/other.txt"),
            index
        ));
        assert!(!is_index_artifact(
            Path::new("/Users/u/Library/Application Support/Nanospot/names.flix_notes.txt"),
            index
        ));
        assert!(!is_index_artifact(Path::new("/tmp/names.flix"), index));
    }

    #[test]
    fn index_artifact_handles_index_at_root_without_ignoring_siblings() {
        let index = Path::new("/tmp/home/names.flix");
        assert!(is_index_artifact(
            Path::new("/tmp/home/names.flix.9.0.tmp"),
            index
        ));
        assert!(!is_index_artifact(Path::new("/tmp/home/report.pdf"), index));
        assert!(!is_index_artifact(Path::new("/tmp/home/other.tmp"), index));
    }
}

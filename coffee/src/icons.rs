use std::collections::{HashMap, VecDeque};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};

use crate::mac::{QOS_USER_INITIATED, icon_bgra, set_thread_qos};

pub const MAX_ICONS: usize = 64;
pub const MAX_SEEN: usize = 256;
pub const ICON_PX: u32 = 92;
pub const MAX_KEPT_THUMBS: usize = 16;
pub const MAX_TRANSIENT_THUMBS: usize = 32;

const THUMB_MAX_PX: u32 = 128;
const MAX_TEXTURE_SIDE: u32 = 16_384;

#[derive(Clone, Debug)]
pub struct IconReady {
    pub seq: u64,
    pub key: String,
    pub pixels: Option<coffee::Pixels>,
}

#[derive(Clone, Debug)]
pub struct ThumbReady {
    pub id: i64,
    pub pixels: Option<coffee::Pixels>,
}

#[derive(Clone, Debug)]
pub enum IconEvent {
    Icon(IconReady),
    Thumb(ThumbReady),
}

/// Normalizes bundles, folders, and files into cache keys matching `app/src/icons.zig`:
/// `"app:<trimmed>"`, `"folder"`, or `"ext:<lower_ext>"`.
pub fn icon_key(path: &Path, is_app: bool, is_folder: bool) -> Option<String> {
    let raw = path.as_os_str().as_bytes();
    if raw.is_empty() {
        return None;
    }
    let stripped_len = raw.iter().rposition(|&b| b != b'/').map_or(0, |i| i + 1);
    let trimmed = if stripped_len > 0 {
        &raw[..stripped_len]
    } else {
        b"/"
    };
    let trimmed_str = String::from_utf8_lossy(trimmed);
    let ext = extension_after_dot(trimmed);
    if is_app || ext.eq_ignore_ascii_case(b"app") {
        return Some(format!("app:{trimmed_str}"));
    }
    if is_folder {
        return Some("folder".to_owned());
    }
    let mut key = String::with_capacity(4 + ext.len());
    key.push_str("ext:");
    for &b in ext {
        key.push(b.to_ascii_lowercase() as char);
    }
    Some(key)
}

fn extension_after_dot(trimmed: &[u8]) -> &[u8] {
    let name = trimmed
        .iter()
        .rposition(|&b| b == b'/')
        .map_or(trimmed, |i| &trimmed[i + 1..]);
    let Some(dot) = name.iter().rposition(|&b| b == b'.') else {
        return b"";
    };
    if dot == 0 || dot + 1 >= name.len() {
        return b"";
    }
    &name[dot + 1..]
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SeenState {
    Queued,
    Failed,
}

enum IconJob {
    Icon {
        seq: u64,
        key: String,
        path: PathBuf,
    },
    Thumb {
        id: i64,
        bytes: Vec<u8>,
    },
}

struct WorkerState {
    queue: VecDeque<IconJob>,
    active_seq: u64,
    stopped: bool,
}

struct WorkerShared {
    state: Mutex<WorkerState>,
    cond: Condvar,
}

pub struct IconCache {
    session_seq: u64,
    entries: HashMap<String, coffee::Pixels>,
    seen: HashMap<String, SeenState>,
    in_flight: usize,
    kept_thumbs: HashMap<i64, coffee::Pixels>,
    kept_order: VecDeque<i64>,
    kept_seen: HashMap<i64, SeenState>,
    kept_in_flight: usize,
    transient_thumbs: HashMap<i64, coffee::Pixels>,
    transient_order: VecDeque<i64>,
    transient_seen: HashMap<i64, SeenState>,
    transient_in_flight: usize,
    shared: Arc<WorkerShared>,
    worker: Option<JoinHandle<()>>,
}

impl IconCache {
    pub fn new(tx: coffee::Sender<IconEvent>) -> IconCache {
        let shared = Arc::new(WorkerShared {
            state: Mutex::new(WorkerState {
                queue: VecDeque::new(),
                active_seq: 1,
                stopped: false,
            }),
            cond: Condvar::new(),
        });
        let worker_shared = Arc::clone(&shared);
        let worker = thread::Builder::new()
            .name("nanospot-icons".into())
            .spawn(move || icon_worker(worker_shared, tx))
            .ok();
        IconCache {
            session_seq: 1,
            entries: HashMap::new(),
            seen: HashMap::new(),
            in_flight: 0,
            kept_thumbs: HashMap::new(),
            kept_order: VecDeque::new(),
            kept_seen: HashMap::new(),
            kept_in_flight: 0,
            transient_thumbs: HashMap::new(),
            transient_order: VecDeque::new(),
            transient_seen: HashMap::new(),
            transient_in_flight: 0,
            shared,
            worker,
        }
    }

    pub fn lookup_or_enqueue(
        &mut self,
        path: &Path,
        is_app: bool,
        is_folder: bool,
    ) -> Option<coffee::Pixels> {
        let key = icon_key(path, is_app, is_folder)?;
        if let Some(pixels) = self.entries.get(&key) {
            return Some(pixels.clone());
        }
        if self.entries.len() + self.in_flight >= MAX_ICONS {
            return None;
        }
        if self.seen.contains_key(&key) || self.seen.len() >= MAX_SEEN {
            return None;
        }
        self.seen.insert(key.clone(), SeenState::Queued);
        self.in_flight += 1;
        let mut state = self.shared.state.lock().unwrap_or_else(|e| e.into_inner());
        if !state.stopped {
            state.queue.push_back(IconJob::Icon {
                seq: self.session_seq,
                key,
                path: path.to_owned(),
            });
            self.shared.cond.notify_one();
        }
        None
    }

    pub fn prefetch_apps(&mut self, paths: &[PathBuf]) {
        for path in paths {
            let _ = self.lookup_or_enqueue(path, true, false);
        }
    }

    pub fn lookup_thumb_or_enqueue(
        &mut self,
        id: i64,
        png_bytes: Option<Vec<u8>>,
        kept: bool,
    ) -> Option<coffee::Pixels> {
        if let Some(pixels) = self.kept_thumbs.get(&id) {
            return Some(pixels.clone());
        }
        if let Some(pixels) = self.transient_thumbs.get(&id) {
            if kept && self.kept_thumbs.len() < MAX_KEPT_THUMBS {
                let pixels = pixels.clone();
                self.transient_thumbs.remove(&id);
                remove_id(&mut self.transient_order, id);
                self.kept_thumbs.insert(id, pixels.clone());
                self.kept_order.push_back(id);
                return Some(pixels);
            }
            return Some(pixels.clone());
        }
        let bytes = png_bytes.filter(|b| !b.is_empty())?;
        if self.kept_seen.contains_key(&id) || self.transient_seen.contains_key(&id) {
            return None;
        }
        if kept && self.kept_thumbs.len() + self.kept_in_flight < MAX_KEPT_THUMBS {
            if self.kept_seen.len() >= MAX_SEEN {
                return None;
            }
            self.kept_seen.insert(id, SeenState::Queued);
            self.kept_in_flight += 1;
        } else {
            if self.transient_in_flight >= MAX_TRANSIENT_THUMBS
                || self.transient_seen.len() >= MAX_SEEN
            {
                return None;
            }
            self.transient_seen.insert(id, SeenState::Queued);
            self.transient_in_flight += 1;
        }
        let mut state = self.shared.state.lock().unwrap_or_else(|e| e.into_inner());
        if !state.stopped {
            state.queue.push_back(IconJob::Thumb { id, bytes });
            self.shared.cond.notify_one();
        }
        None
    }

    pub fn apply_event(&mut self, ev: IconEvent) -> bool {
        match ev {
            IconEvent::Icon(ready) => self.apply_icon(ready),
            IconEvent::Thumb(ready) => self.apply_thumb(ready),
        }
    }

    fn apply_icon(&mut self, ready: IconReady) -> bool {
        if ready.seq != self.session_seq {
            return false;
        }
        if self.seen.get(&ready.key) == Some(&SeenState::Queued) {
            self.in_flight = self.in_flight.saturating_sub(1);
        }
        if let Some(pixels) = ready.pixels {
            if self.entries.len() < MAX_ICONS && !self.entries.contains_key(&ready.key) {
                self.seen.remove(&ready.key);
                self.entries.insert(ready.key, pixels);
                return true;
            }
            self.seen.remove(&ready.key);
            return false;
        }
        if let Some(st) = self.seen.get_mut(&ready.key) {
            *st = SeenState::Failed;
        }
        false
    }

    fn apply_thumb(&mut self, ready: ThumbReady) -> bool {
        if self.kept_seen.get(&ready.id) == Some(&SeenState::Queued) {
            self.kept_in_flight = self.kept_in_flight.saturating_sub(1);
            if let Some(pixels) = ready.pixels {
                if !self.kept_thumbs.contains_key(&ready.id) {
                    while self.kept_thumbs.len() >= MAX_KEPT_THUMBS {
                        let Some(oldest) = self.kept_order.pop_front() else {
                            break;
                        };
                        self.kept_thumbs.remove(&oldest);
                    }
                    self.kept_thumbs.insert(ready.id, pixels);
                    self.kept_order.push_back(ready.id);
                    self.kept_seen.remove(&ready.id);
                    return true;
                }
                self.kept_seen.remove(&ready.id);
                return false;
            }
            self.kept_seen.insert(ready.id, SeenState::Failed);
            return false;
        }

        if self.transient_seen.get(&ready.id) == Some(&SeenState::Queued) {
            self.transient_in_flight = self.transient_in_flight.saturating_sub(1);
            if let Some(pixels) = ready.pixels {
                if !self.transient_thumbs.contains_key(&ready.id) {
                    while self.transient_thumbs.len() >= MAX_TRANSIENT_THUMBS {
                        let Some(oldest) = self.transient_order.pop_front() else {
                            break;
                        };
                        self.transient_thumbs.remove(&oldest);
                    }
                    self.transient_thumbs.insert(ready.id, pixels);
                    self.transient_order.push_back(ready.id);
                    self.transient_seen.remove(&ready.id);
                    return true;
                }
                self.transient_seen.remove(&ready.id);
                return false;
            }
            self.transient_seen.insert(ready.id, SeenState::Failed);
            return false;
        }

        false
    }

    pub fn clear_session(&mut self) {
        self.session_seq = self.session_seq.wrapping_add(1);
        self.in_flight = 0;
        self.entries.clear();
        self.seen.clear();
        self.clear_transient_thumbs();

        let mut state = self.shared.state.lock().unwrap_or_else(|e| e.into_inner());
        let active_seq = self.session_seq;
        state.active_seq = active_seq;
        let kept_seen = &self.kept_seen;
        state.queue.retain(|job| match job {
            IconJob::Icon { seq, .. } => *seq == active_seq,
            IconJob::Thumb { id, .. } => kept_seen.get(id) == Some(&SeenState::Queued),
        });
    }

    pub fn clear_transient_thumbs(&mut self) {
        self.transient_thumbs.clear();
        self.transient_order.clear();
        self.transient_seen.clear();
        self.transient_in_flight = 0;
    }

    pub fn evict_thumb(&mut self, id: i64) {
        if self.kept_seen.remove(&id) == Some(SeenState::Queued) {
            self.kept_in_flight = self.kept_in_flight.saturating_sub(1);
        }
        self.kept_thumbs.remove(&id);
        remove_id(&mut self.kept_order, id);

        if self.transient_seen.remove(&id) == Some(SeenState::Queued) {
            self.transient_in_flight = self.transient_in_flight.saturating_sub(1);
        }
        self.transient_thumbs.remove(&id);
        remove_id(&mut self.transient_order, id);
    }

    pub fn has_entry(&self, key: &str) -> bool {
        self.entries.contains_key(key)
    }

    pub fn enqueued_count(&self) -> usize {
        self.in_flight + self.kept_in_flight + self.transient_in_flight
    }

    pub fn cached_count(&self) -> usize {
        self.entries.len()
    }

    pub fn kept_thumb_count(&self) -> usize {
        self.kept_thumbs.len()
    }

    pub fn session_seq(&self) -> u64 {
        self.session_seq
    }
}

impl Drop for IconCache {
    fn drop(&mut self) {
        {
            let mut state = self.shared.state.lock().unwrap_or_else(|e| e.into_inner());
            state.stopped = true;
            state.queue.clear();
            self.shared.cond.notify_all();
        }
        if let Some(handle) = self.worker.take() {
            let _ = handle.join();
        }
    }
}

fn remove_id(order: &mut VecDeque<i64>, id: i64) {
    if let Some(pos) = order.iter().position(|&item| item == id) {
        order.remove(pos);
    }
}

fn make_pixels(decoded: Option<(u32, u32, Vec<u8>)>) -> Option<coffee::Pixels> {
    let (w, h, bgra) = decoded?;
    if w == 0 || h == 0 || w > MAX_TEXTURE_SIDE || h > MAX_TEXTURE_SIDE {
        return None;
    }
    let expected = (w as usize).checked_mul(h as usize)?.checked_mul(4)?;
    if bgra.len() != expected {
        return None;
    }
    // Verified in instant-coffee-0.1.3 (`src/image/mod.rs:144`, `src/gpu/mod.rs:3861-3936`,
    // `src/sys/metal.rs:130-139, 690-692`): `Pixels::new` uses a thread-safe `OnceLock<Device>`,
    // wraps texture allocation in an autoreleasepool, and `Texture` is `Send`.
    Some(coffee::Pixels::new(w, h, 2.0, bgra))
}

fn icon_worker(shared: Arc<WorkerShared>, tx: coffee::Sender<IconEvent>) {
    set_thread_qos(QOS_USER_INITIATED);
    loop {
        let job = {
            let mut state = shared.state.lock().unwrap_or_else(|e| e.into_inner());
            while !state.stopped && state.queue.is_empty() {
                state = shared.cond.wait(state).unwrap_or_else(|e| e.into_inner());
            }
            if state.stopped {
                return;
            }
            let Some(job) = state.queue.pop_front() else {
                continue;
            };
            if let IconJob::Icon { seq, .. } = &job
                && *seq != state.active_seq
            {
                continue;
            }
            job
        };

        if tx.is_closed() {
            return;
        }

        match job {
            IconJob::Icon { seq, key, path } => {
                let pixels = make_pixels(icon_bgra(&path, ICON_PX));
                let live = {
                    let state = shared.state.lock().unwrap_or_else(|e| e.into_inner());
                    !state.stopped && seq == state.active_seq
                };
                if live {
                    tx.send(IconEvent::Icon(IconReady { seq, key, pixels }));
                }
            }
            IconJob::Thumb { id, bytes } => {
                let pixels = make_pixels(decode_bgra(&bytes, THUMB_MAX_PX, THUMB_MAX_PX));
                let stopped = shared
                    .state
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .stopped;
                if !stopped {
                    tx.send(IconEvent::Thumb(ThumbReady { id, pixels }));
                }
            }
        }
    }
}

#[cfg(target_os = "macos")]
fn decode_bgra(bytes: &[u8], max_w: u32, max_h: u32) -> Option<(u32, u32, Vec<u8>)> {
    use std::ffi::c_void;
    use std::ptr::{NonNull, null};

    type CFTypeRef = *const c_void;
    type CFIndex = isize;

    const CF_NUMBER_SINT64: CFIndex = 4;
    // kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little
    const BGRA_PREMULTIPLIED: u32 = 2 | (2 << 12);
    const CG_INTERPOLATION_HIGH: i32 = 3;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGPoint {
        x: f64,
        y: f64,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGSize {
        width: f64,
        height: f64,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGRect {
        origin: CGPoint,
        size: CGSize,
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        static kCFTypeDictionaryKeyCallBacks: c_void;
        static kCFTypeDictionaryValueCallBacks: c_void;
        static kCFBooleanTrue: CFTypeRef;

        fn CFRelease(obj: CFTypeRef);
        fn CFDataCreate(alloc: CFTypeRef, bytes: *const u8, len: CFIndex) -> CFTypeRef;
        fn CFNumberCreate(alloc: CFTypeRef, kind: CFIndex, value: *const c_void) -> CFTypeRef;
        fn CFDictionaryCreate(
            alloc: CFTypeRef,
            keys: *const CFTypeRef,
            values: *const CFTypeRef,
            n: CFIndex,
            key_callbacks: *const c_void,
            value_callbacks: *const c_void,
        ) -> CFTypeRef;
    }

    #[link(name = "CoreGraphics", kind = "framework")]
    unsafe extern "C" {
        static kCGColorSpaceSRGB: CFTypeRef;

        fn CGColorSpaceCreateWithName(name: CFTypeRef) -> CFTypeRef;
        fn CGBitmapContextCreate(
            data: *mut c_void,
            width: usize,
            height: usize,
            bits_per_component: usize,
            bytes_per_row: usize,
            space: CFTypeRef,
            bitmap_info: u32,
        ) -> CFTypeRef;
        fn CGContextSetInterpolationQuality(ctx: CFTypeRef, quality: i32);
        fn CGContextDrawImage(ctx: CFTypeRef, rect: CGRect, image: CFTypeRef);
        fn CGImageGetWidth(image: CFTypeRef) -> usize;
        fn CGImageGetHeight(image: CFTypeRef) -> usize;
    }

    #[link(name = "ImageIO", kind = "framework")]
    unsafe extern "C" {
        static kCGImageSourceThumbnailMaxPixelSize: CFTypeRef;
        static kCGImageSourceCreateThumbnailFromImageAlways: CFTypeRef;
        static kCGImageSourceCreateThumbnailWithTransform: CFTypeRef;

        fn CGImageSourceCreateWithData(data: CFTypeRef, options: CFTypeRef) -> CFTypeRef;
        fn CGImageSourceCreateThumbnailAtIndex(
            src: CFTypeRef,
            index: usize,
            options: CFTypeRef,
        ) -> CFTypeRef;
    }

    struct CfRef(NonNull<c_void>);

    impl CfRef {
        fn own(ptr: CFTypeRef) -> Option<CfRef> {
            NonNull::new(ptr.cast_mut()).map(CfRef)
        }

        fn ptr(&self) -> CFTypeRef {
            self.0.as_ptr()
        }
    }

    impl Drop for CfRef {
        fn drop(&mut self) {
            unsafe { CFRelease(self.ptr()) }
        }
    }

    if bytes.is_empty() || max_w == 0 || max_h == 0 || bytes.len() > isize::MAX as usize {
        return None;
    }
    let max_px = i64::from(max_w.max(max_h).min(MAX_TEXTURE_SIDE));

    let data = CfRef::own(unsafe { CFDataCreate(null(), bytes.as_ptr(), bytes.len() as CFIndex) })?;
    let src = CfRef::own(unsafe { CGImageSourceCreateWithData(data.ptr(), null()) })?;
    let num = CfRef::own(unsafe {
        CFNumberCreate(
            null(),
            CF_NUMBER_SINT64,
            (&max_px as *const i64).cast::<c_void>(),
        )
    })?;
    let keys = unsafe {
        [
            kCGImageSourceThumbnailMaxPixelSize,
            kCGImageSourceCreateThumbnailFromImageAlways,
            kCGImageSourceCreateThumbnailWithTransform,
        ]
    };
    let values = unsafe { [num.ptr(), kCFBooleanTrue, kCFBooleanTrue] };
    let options = CfRef::own(unsafe {
        CFDictionaryCreate(
            null(),
            keys.as_ptr(),
            values.as_ptr(),
            keys.len() as CFIndex,
            &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks,
        )
    })?;
    let cg =
        CfRef::own(unsafe { CGImageSourceCreateThumbnailAtIndex(src.ptr(), 0, options.ptr()) })?;

    let iw = unsafe { CGImageGetWidth(cg.ptr()) };
    let ih = unsafe { CGImageGetHeight(cg.ptr()) };
    if iw == 0 || ih == 0 {
        return None;
    }
    let scale = 1.0_f64.min((f64::from(max_w) / iw as f64).min(f64::from(max_h) / ih as f64));
    let dw = ((iw as f64 * scale).round() as u32).clamp(1, MAX_TEXTURE_SIDE);
    let dh = ((ih as f64 * scale).round() as u32).clamp(1, MAX_TEXTURE_SIDE);
    let stride = (dw as usize).checked_mul(4)?;
    let byte_len = stride.checked_mul(dh as usize)?;
    let mut out = vec![0u8; byte_len];

    let space = CfRef::own(unsafe { CGColorSpaceCreateWithName(kCGColorSpaceSRGB) })?;
    let ctx = CfRef::own(unsafe {
        CGBitmapContextCreate(
            out.as_mut_ptr().cast::<c_void>(),
            dw as usize,
            dh as usize,
            8,
            stride,
            space.ptr(),
            BGRA_PREMULTIPLIED,
        )
    })?;
    unsafe {
        CGContextSetInterpolationQuality(ctx.ptr(), CG_INTERPOLATION_HIGH);
        CGContextDrawImage(
            ctx.ptr(),
            CGRect {
                origin: CGPoint { x: 0.0, y: 0.0 },
                size: CGSize {
                    width: f64::from(dw),
                    height: f64::from(dh),
                },
            },
            cg.ptr(),
        );
    }
    Some((dw, dh, out))
}

#[cfg(not(target_os = "macos"))]
fn decode_bgra(_bytes: &[u8], _max_w: u32, _max_h: u32) -> Option<(u32, u32, Vec<u8>)> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn icon_key_matches_icons_zig_contract() {
        assert_eq!(icon_key(Path::new(""), false, false), None);
        assert_eq!(
            icon_key(Path::new("/Applications/Calendar.app"), true, false).as_deref(),
            Some("app:/Applications/Calendar.app")
        );
        assert_eq!(
            icon_key(Path::new("/Applications/Calendar.app/"), false, false).as_deref(),
            Some("app:/Applications/Calendar.app")
        );
        assert_eq!(
            icon_key(Path::new("/Applications/Notes.APP"), false, false).as_deref(),
            Some("app:/Applications/Notes.APP")
        );
        assert_eq!(
            icon_key(Path::new("/Users/f/alpha"), false, true).as_deref(),
            Some("folder")
        );
        assert_eq!(
            icon_key(Path::new("/Users/f/beta.dir/"), false, true).as_deref(),
            Some("folder")
        );
        assert_eq!(
            icon_key(Path::new("/"), false, true).as_deref(),
            Some("folder")
        );
        assert_eq!(
            icon_key(Path::new("/Users/f/first.pdf"), false, false).as_deref(),
            Some("ext:pdf")
        );
        assert_eq!(
            icon_key(Path::new("/Users/f/SECOND.PDF"), false, false).as_deref(),
            Some("ext:pdf")
        );
        assert_eq!(
            icon_key(Path::new("/Users/f/.gitignore"), false, false).as_deref(),
            Some("ext:")
        );
        assert_eq!(
            icon_key(Path::new("/Users/f/README"), false, false).as_deref(),
            Some("ext:")
        );
    }

    #[test]
    fn icon_cache_dedups_and_drops_stale_session_events() {
        let (tx, _rx) = coffee::channel();
        let mut cache = IconCache::new(tx);

        assert!(
            cache
                .lookup_or_enqueue(Path::new("/Applications/A.app"), true, false)
                .is_none()
        );
        assert!(
            cache
                .lookup_or_enqueue(Path::new("/Applications/A.app"), true, false)
                .is_none()
        );
        assert_eq!(cache.enqueued_count(), 1);

        let old_seq = cache.session_seq();
        cache.clear_session();
        assert_eq!(cache.enqueued_count(), 0);
        assert_ne!(cache.session_seq(), old_seq);
        assert!(!cache.apply_event(IconEvent::Icon(IconReady {
            seq: old_seq,
            key: "app:/Applications/A.app".into(),
            pixels: None,
        })));
    }

    #[test]
    fn icon_cache_tracks_failed_and_evicts_thumbs() {
        let (tx, _rx) = coffee::channel();
        let mut cache = IconCache::new(tx);

        assert!(
            cache
                .lookup_thumb_or_enqueue(7, Some(vec![1, 2, 3]), true)
                .is_none()
        );
        assert_eq!(cache.enqueued_count(), 1);
        assert!(!cache.apply_event(IconEvent::Thumb(ThumbReady {
            id: 7,
            pixels: None,
        })));
        assert_eq!(cache.enqueued_count(), 0);
        assert_eq!(cache.kept_thumb_count(), 0);

        cache.evict_thumb(7);
        assert!(
            cache
                .lookup_thumb_or_enqueue(7, Some(vec![1, 2, 3]), false)
                .is_none()
        );
        assert_eq!(cache.enqueued_count(), 1);
        cache.clear_transient_thumbs();
        assert_eq!(cache.enqueued_count(), 0);
    }

    #[test]
    fn icon_cache_enforces_max_icons_budget() {
        let (tx, _rx) = coffee::channel();
        let mut cache = IconCache::new(tx);
        for i in 0..(MAX_ICONS + 10) {
            let p = PathBuf::from(format!("/Applications/App{i}.app"));
            let _ = cache.lookup_or_enqueue(&p, true, false);
        }
        assert_eq!(cache.enqueued_count(), MAX_ICONS);
        assert_eq!(cache.cached_count(), 0);
        assert!(!cache.has_entry("app:/Applications/App99.app"));
    }
}

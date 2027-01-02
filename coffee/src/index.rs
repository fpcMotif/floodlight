use std::ffi::{CString, c_char, c_int};
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::ptr::NonNull;

const MAX_HITS: usize = 256;
const MAX_PATH: usize = 4096;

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

pub struct Found {
    pub path: PathBuf,
    pub folder: bool,
}

pub struct FileIndex {
    root: PathBuf,
    raw: NonNull<RawIndex>,
}

unsafe impl Send for FileIndex {}

impl FileIndex {
    pub fn build(root: &Path, at: &Path) -> io::Result<FileIndex> {
        let (from, to) = (c_path(root)?, c_path(at)?);
        check(unsafe { ns_index_build(from.as_ptr(), to.as_ptr()) })?;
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
        let hits = hits.iter().take(found as usize);
        hits.filter_map(|hit| self.found(hit.id)).collect()
    }

    fn found(&self, id: u32) -> Option<Found> {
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
            path: self.root.join(std::ffi::OsStr::from_bytes(path)),
            folder: unsafe { ns_is_dir(self.raw.as_ptr(), id) },
        })
    }
}

impl Drop for FileIndex {
    fn drop(&mut self) {
        unsafe { ns_index_close(self.raw.as_ptr()) }
    }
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

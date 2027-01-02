//! macOS platform integration for Nanospot Coffee.
//!
//! All Apple framework FFI is guarded by `#[cfg(target_os = "macos")]` with
//! matching no-op stubs on other platforms so the crate compiles and tests run
//! everywhere.

/// `QOS_CLASS_USER_INTERACTIVE`.
pub const QOS_USER_INTERACTIVE: u32 = 0x21;
/// `QOS_CLASS_USER_INITIATED`.
pub const QOS_USER_INITIATED: u32 = 0x19;
/// Pasteboard marker type written on Nanospot's own copies so clipboard history skips them.
pub const OWN_WRITE_TYPE: &str = "com.nanospot.own-write";
/// Global hotkey identifier for Option-Space (search panel).
pub const HOTKEY_SEARCH_ID: u32 = 1;
/// Global hotkey identifier for Option-Shift-C (clipboard board).
pub const HOTKEY_BOARD_ID: u32 = 2;
/// `NSFloatingWindowLevel`.
pub const LEVEL_FLOATING: isize = 3;
/// `NSStatusWindowLevel`.
pub const LEVEL_STATUS: isize = 25;

/// Information about the currently frontmost application.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct FrontApp {
    pub pid: i32,
    pub bundle_id: String,
    pub name: String,
}

/// Screen rectangle in Coffee top-left coordinates (origin at primary display's top-left).
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct ScreenRect {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
}

/// Formats a SHA-256 digest as lowercase hexadecimal.
pub fn hex_sha256(hash: &[u8; 32]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(64);
    for &byte in hash {
        out.push(HEX[(byte >> 4) as usize] as char);
        out.push(HEX[(byte & 0x0f) as usize] as char);
    }
    out
}

/// Human-readable clipboard source label matching `app/src/mac/system.zig`.
pub fn source_name(bundle_id: &str, localized_name: &str) -> String {
    if bundle_id.is_empty() {
        return "Clipboard".to_owned();
    }
    if bundle_id == "com.apple.screencaptureui" {
        return "Screenshot".to_owned();
    }
    if bundle_id == "com.apple.finder" {
        return "Finder".to_owned();
    }
    if !localized_name.is_empty() {
        return localized_name.to_owned();
    }
    bundle_id.rsplit('.').next().unwrap_or(bundle_id).to_owned()
}

#[cfg(any(target_os = "macos", test))]
fn is_png(bytes: &[u8]) -> bool {
    bytes.starts_with(b"\x89PNG\r\n\x1a\n")
}

#[cfg(any(target_os = "macos", test))]
fn is_web_url(target: &str) -> bool {
    target.starts_with("https://") || target.starts_with("http://")
}

#[cfg(any(target_os = "macos", test))]
fn all_pixels_opaque(pixels: &[u8]) -> bool {
    let (chunks, rem) = pixels.as_chunks::<4>();
    !chunks.is_empty() && rem.is_empty() && chunks.iter().all(|px| px[3] == 255)
}

pub use imp::{
    FsEventsStream, HotKeyHandle, activate_pid, close_quick_look, compress_opaque_png_to_avif,
    configure_panel_window, copy_target_to_pasteboard, create_file_drag_view, defaults_get_f64,
    defaults_get_string, defaults_set_string, detailed_date, frontmost_app,
    full_disk_access_granted, has_glass_effect_view, icon_bgra, image_dimensions_and_thumbnail_png,
    image_to_png, is_accessibility_trusted, is_pid_active, is_quick_look_visible,
    is_secure_event_input_enabled, main_bundle_path, malloc_pressure_relief,
    open_full_disk_access_settings, open_login_items_settings, open_target, order_front_regardless,
    order_front_window, order_out_window, own_pid, pasteboard_change_count, pasteboard_files,
    pasteboard_image_bytes, pasteboard_text, pasteboard_types, pointer_screen_visible_frame,
    post_cmd_v, reduce_transparency, relative_date, reveal_in_finder, set_thread_qos,
    set_window_alpha, set_window_appearance, sha256, system_settings_window_frame, tiff_to_png,
    toggle_quick_look, write_file_with_marker, write_png_with_marker, write_text_with_marker,
};

#[cfg(target_os = "macos")]
mod imp {
    use super::{
        FrontApp, HOTKEY_BOARD_ID, HOTKEY_SEARCH_ID, OWN_WRITE_TYPE, QOS_USER_INITIATED,
        ScreenRect, all_pixels_opaque, is_png, is_web_url, source_name,
    };
    use std::cell::RefCell;
    use std::ffi::{CStr, OsStr, c_char, c_int, c_void};
    use std::os::unix::ffi::OsStrExt;
    use std::panic::{AssertUnwindSafe, catch_unwind};
    use std::path::{Path, PathBuf};
    use std::ptr;
    use std::sync::OnceLock;
    use std::sync::atomic::{AtomicPtr, Ordering};

    type Id = *mut c_void;
    type Sel = *const c_void;

    const NIL: Id = ptr::null_mut();

    const NS_UTF8_STRING_ENCODING: usize = 4;
    const NS_BITMAP_IMAGE_FILE_TYPE_PNG: usize = 4;
    const NS_WINDOW_ANIMATION_BEHAVIOR_NONE: isize = 2;
    const NS_WINDOW_COLLECTION_BEHAVIOR_PANEL: usize = (1 << 0) | (1 << 3) | (1 << 8); // 0x109
    const NS_WINDOW_BELOW: isize = -1;
    const NS_VIEW_RESIZE_BOTH: usize = 2 | 16; // WidthSizable | HeightSizable
    const NS_VISUAL_EFFECT_MATERIAL_HUD_WINDOW: isize = 13;
    const NS_VISUAL_EFFECT_BLENDING_BEHIND_WINDOW: isize = 0;
    const NS_VISUAL_EFFECT_STATE_ACTIVE: isize = 1;
    const NS_GLASS_STYLE_REGULAR: isize = 0;
    const NS_GLASS_STYLE_CLEAR: isize = 1;
    const NS_DRAG_OPERATION_COPY: usize = 1;

    const NS_DATE_FORMATTER_NO_STYLE: usize = 0;
    const NS_DATE_FORMATTER_SHORT_STYLE: usize = 1;
    const NS_DATE_FORMATTER_MEDIUM_STYLE: usize = 2;
    const NS_CALENDAR_UNIT_DAY: usize = 1 << 4;

    const BGRA_PREMULTIPLIED: u32 = 2 | (2 << 12); // AlphaPremultipliedFirst | ByteOrder32Little
    const CG_ALPHA_NONE: u32 = 0;
    const CG_ALPHA_PREMULTIPLIED_LAST: u32 = 1;
    const CG_ALPHA_NONE_SKIP_LAST: u32 = 5;
    const CG_ALPHA_NONE_SKIP_FIRST: u32 = 6;
    const CG_INTERPOLATION_HIGH: c_int = 3;
    const CG_EVENT_TAP_HID: u32 = 0;
    const CG_EVENT_FLAG_COMMAND: u64 = 1 << 20;
    const VK_ANSI_V: u16 = 9;
    const CG_WINDOW_LIST_OPT_ON_SCREEN_NO_DESKTOP: u32 = (1 << 0) | (1 << 4);
    const MAX_OPAQUE_CHECK_PIXELS: usize = 16 * 1024 * 1024;
    const AVIF_QUALITY: f64 = 0.75;
    const AVIF_MAX_RATIO_NUM: u128 = 9;
    const AVIF_MAX_RATIO_DEN: u128 = 10;

    const CARBON_KEYBOARD_CLASS: u32 = 0x6b65_7962; // 'keyb'
    const CARBON_HOT_KEY_PRESSED: u32 = 5;
    const CARBON_DIRECT_OBJECT: u32 = 0x2d2d_2d2d; // '----'
    const CARBON_HOT_KEY_ID_TYPE: u32 = 0x686b_6964; // 'hkid'
    const CARBON_SHIFT_KEY: u32 = 1 << 9;
    const CARBON_OPTION_KEY: u32 = 1 << 11;
    const CARBON_SPACE_KEY: u32 = 49;
    const CARBON_C_KEY: u32 = 8;
    const HOTKEY_SIGNATURE: u32 = 0x4e53_7074; // 'NSpt'

    const CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;
    const FS_EVENT_ID_SINCE_NOW: u64 = 0xFFFF_FFFF_FFFF_FFFF;
    const FS_CREATE_FLAG_NO_DEFER: u32 = 0x02;
    const FS_CREATE_FLAG_FILE_EVENTS: u32 = 0x10;
    const FS_CREATE_FLAGS: u32 = FS_CREATE_FLAG_NO_DEFER | FS_CREATE_FLAG_FILE_EVENTS;
    const FS_RESCAN_FLAGS: u32 = 0x01 | 0x02 | 0x04 | 0x20;

    const FULL_DISK_ACCESS_PROBE: &str = "/Library/Application Support/com.apple.TCC/TCC.db";
    const PLAIN_TEXT_UTI: &str = "public.utf8-plain-text";
    const PNG_UTI: &str = "public.png";
    const TIFF_UTI: &str = "public.tiff";
    const AVIF_UTI: &str = "public.avif";
    const DRAG_PATH_IVAR: &CStr = c"nanospotDragPath";
    const DRAG_VIEW_CLASS: &CStr = c"NanospotCoffeeFileDragSource";
    const GLASS_VIEW_CLASS: &CStr = c"NanospotCoffeeGlassView";
    const PREVIEW_SOURCE_CLASS: &CStr = c"NanospotCoffeePreviewSource";

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct CGPoint {
        x: f64,
        y: f64,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct CGSize {
        width: f64,
        height: f64,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct CGRect {
        origin: CGPoint,
        size: CGSize,
    }

    #[repr(C)]
    struct ObjcSuper {
        receiver: Id,
        super_class: Id,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct EventTypeSpec {
        class: u32,
        kind: u32,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct EventHotKeyId {
        signature: u32,
        id: u32,
    }

    const _: () = assert!(std::mem::size_of::<EventTypeSpec>() == 8);
    const _: () = assert!(std::mem::size_of::<EventHotKeyId>() == 8);

    #[repr(C)]
    struct FSEventStreamContext {
        version: isize,
        info: *mut c_void,
        retain: *const c_void,
        release: *const c_void,
        copy_description: *const c_void,
    }

    #[repr(C)]
    struct CFArrayCallBacks {
        words: [usize; 5],
    }

    type EventHandlerProc = unsafe extern "C" fn(*mut c_void, *mut c_void, *mut c_void) -> i32;
    type FSEventStreamCallback = unsafe extern "C" fn(
        *const c_void,
        *mut c_void,
        usize,
        *mut c_void,
        *const u32,
        *const u64,
    );

    #[link(name = "System")]
    unsafe extern "C" {
        fn pthread_set_qos_class_self_np(qos_class: u32, relative_priority: c_int) -> c_int;
        fn malloc_zone_pressure_relief(zone: *mut c_void, goal: usize) -> usize;
        fn CC_SHA256(data: *const c_void, len: u32, md: *mut u8) -> *mut u8;
        fn dispatch_get_global_queue(identifier: isize, flags: usize) -> *mut c_void;
        fn dispatch_queue_create(label: *const c_char, attr: *mut c_void) -> *mut c_void;
        fn dispatch_async_f(
            queue: *mut c_void,
            context: *mut c_void,
            work: unsafe extern "C" fn(*mut c_void),
        );
        fn dispatch_sync_f(
            queue: *mut c_void,
            context: *mut c_void,
            work: unsafe extern "C" fn(*mut c_void),
        );
        fn dispatch_release(obj: *mut c_void);
    }

    #[link(name = "objc")]
    unsafe extern "C" {
        fn objc_getClass(name: *const c_char) -> Id;
        fn sel_registerName(name: *const c_char) -> Sel;
        fn objc_msgSend();
        fn objc_msgSendSuper();
        #[cfg(target_arch = "x86_64")]
        fn objc_msgSend_stret();
        fn objc_autoreleasePoolPush() -> *mut c_void;
        fn objc_autoreleasePoolPop(pool: *mut c_void);
        fn objc_retain(obj: Id) -> Id;
        fn objc_release(obj: Id);
        fn objc_allocateClassPair(superclass: Id, name: *const c_char, extra_bytes: usize) -> Id;
        fn objc_registerClassPair(cls: Id);
        fn class_addMethod(cls: Id, name: Sel, imp: *const c_void, types: *const c_char) -> bool;
        fn class_addIvar(
            cls: Id,
            name: *const c_char,
            size: usize,
            alignment: u8,
            types: *const c_char,
        ) -> bool;
        fn class_getInstanceVariable(cls: Id, name: *const c_char) -> *mut c_void;
        fn ivar_getOffset(ivar: *mut c_void) -> isize;
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        static kCFTypeArrayCallBacks: CFArrayCallBacks;
        fn CFRelease(obj: *mut c_void);
        fn CFStringCreateWithBytes(
            alloc: *mut c_void,
            bytes: *const u8,
            len: isize,
            encoding: u32,
            is_external: u8,
        ) -> *mut c_void;
        fn CFArrayCreate(
            alloc: *mut c_void,
            values: *const *const c_void,
            num_values: isize,
            callbacks: *const CFArrayCallBacks,
        ) -> *mut c_void;
    }

    #[link(name = "AppKit", kind = "framework")]
    unsafe extern "C" {
        static NSPasteboardURLReadingFileURLsOnlyKey: Id;
        static NSAppearanceNameDarkAqua: Id;
        static NSAppearanceNameAqua: Id;
    }

    #[link(name = "CoreGraphics", kind = "framework")]
    unsafe extern "C" {
        static kCGColorSpaceSRGB: *const c_void;
        fn CGColorSpaceCreateWithName(name: *const c_void) -> *mut c_void;
        fn CGColorSpaceCreateDeviceRGB() -> *mut c_void;
        fn CGBitmapContextCreate(
            data: *mut c_void,
            width: usize,
            height: usize,
            bits_per_component: usize,
            bytes_per_row: usize,
            space: *mut c_void,
            bitmap_info: u32,
        ) -> *mut c_void;
        fn CGContextSetInterpolationQuality(context: *mut c_void, quality: c_int);
        fn CGContextDrawImage(context: *mut c_void, rect: CGRect, image: *mut c_void);
        fn CGImageGetWidth(image: *mut c_void) -> usize;
        fn CGImageGetHeight(image: *mut c_void) -> usize;
        fn CGImageGetAlphaInfo(image: *mut c_void) -> u32;
        fn CGEventCreateKeyboardEvent(
            source: *mut c_void,
            virtual_key: u16,
            key_down: bool,
        ) -> *mut c_void;
        fn CGEventSetFlags(event: *mut c_void, flags: u64);
        fn CGEventPost(tap: u32, event: *mut c_void);
        fn CGWindowListCopyWindowInfo(options: u32, relative_to: u32) -> Id;
        fn CGRectMakeWithDictionaryRepresentation(dict: Id, rect: *mut CGRect) -> bool;
    }

    #[link(name = "ImageIO", kind = "framework")]
    unsafe extern "C" {
        static kCGImageSourceThumbnailMaxPixelSize: Id;
        static kCGImageSourceCreateThumbnailFromImageAlways: Id;
        static kCGImageSourceCreateThumbnailWithTransform: Id;
        static kCGImagePropertyPixelWidth: Id;
        static kCGImagePropertyPixelHeight: Id;
        static kCGImageDestinationLossyCompressionQuality: Id;
        fn CGImageSourceCreateWithData(data: Id, options: Id) -> *mut c_void;
        fn CGImageSourceCopyPropertiesAtIndex(src: *mut c_void, index: usize, options: Id) -> Id;
        fn CGImageSourceCreateImageAtIndex(
            src: *mut c_void,
            index: usize,
            options: Id,
        ) -> *mut c_void;
        fn CGImageSourceCreateThumbnailAtIndex(
            src: *mut c_void,
            index: usize,
            options: Id,
        ) -> *mut c_void;
        fn CGImageDestinationCreateWithData(
            data: Id,
            kind: Id,
            count: usize,
            options: Id,
        ) -> *mut c_void;
        fn CGImageDestinationAddImageFromSource(
            dest: *mut c_void,
            src: *mut c_void,
            index: usize,
            properties: Id,
        );
        fn CGImageDestinationFinalize(dest: *mut c_void) -> bool;
    }

    #[link(name = "ApplicationServices", kind = "framework")]
    unsafe extern "C" {
        static kAXTrustedCheckOptionPrompt: Id;
        fn AXIsProcessTrusted() -> bool;
        fn AXIsProcessTrustedWithOptions(options: Id) -> bool;
    }

    #[link(name = "Carbon", kind = "framework")]
    unsafe extern "C" {
        fn IsSecureEventInputEnabled() -> bool;
        fn GetApplicationEventTarget() -> *mut c_void;
        fn InstallEventHandler(
            target: *mut c_void,
            handler: EventHandlerProc,
            num_types: usize,
            list: *const EventTypeSpec,
            user_data: *mut c_void,
            out_ref: *mut *mut c_void,
        ) -> i32;
        fn RemoveEventHandler(handler_ref: *mut c_void) -> i32;
        fn RegisterEventHotKey(
            code: u32,
            modifiers: u32,
            id: EventHotKeyId,
            target: *mut c_void,
            options: u32,
            out_ref: *mut *mut c_void,
        ) -> i32;
        fn UnregisterEventHotKey(hot_key_ref: *mut c_void) -> i32;
        fn GetEventParameter(
            event: *mut c_void,
            name: u32,
            desired_type: u32,
            actual_type: *mut u32,
            buffer_size: usize,
            actual_size: *mut usize,
            out_data: *mut c_void,
        ) -> i32;
    }

    #[link(name = "CoreServices", kind = "framework")]
    unsafe extern "C" {
        fn FSEventStreamCreate(
            allocator: *mut c_void,
            callback: FSEventStreamCallback,
            context: *const FSEventStreamContext,
            paths_to_watch: *mut c_void,
            since_when: u64,
            latency: f64,
            flags: u32,
        ) -> *mut c_void;
        fn FSEventStreamSetDispatchQueue(stream: *mut c_void, queue: *mut c_void);
        fn FSEventStreamStart(stream: *mut c_void) -> u8;
        fn FSEventStreamStop(stream: *mut c_void);
        fn FSEventStreamInvalidate(stream: *mut c_void);
        fn FSEventStreamRelease(stream: *mut c_void);
    }

    #[link(name = "Quartz", kind = "framework")]
    unsafe extern "C" {}

    struct AutoreleasePool(*mut c_void);

    impl AutoreleasePool {
        fn new() -> Self {
            // SAFETY: balanced push/pop on the same thread via Drop.
            let pool = unsafe { objc_autoreleasePoolPush() };
            Self(pool)
        }
    }

    impl Drop for AutoreleasePool {
        fn drop(&mut self) {
            // SAFETY: `self.0` came from `objc_autoreleasePoolPush` on this thread.
            unsafe {
                objc_autoreleasePoolPop(self.0);
            }
        }
    }

    struct CfRef(*mut c_void);

    impl CfRef {
        fn new(ptr: *mut c_void) -> Option<Self> {
            (!ptr.is_null()).then_some(Self(ptr))
        }

        fn as_ptr(&self) -> *mut c_void {
            self.0
        }
    }

    impl Drop for CfRef {
        fn drop(&mut self) {
            // SAFETY: `self.0` is a non-null owned CF reference.
            unsafe {
                CFRelease(self.0);
            }
        }
    }

    struct ObjcOwned(Id);

    impl ObjcOwned {
        fn new(ptr: Id) -> Option<Self> {
            (!ptr.is_null()).then_some(Self(ptr))
        }

        fn as_id(&self) -> Id {
            self.0
        }
    }

    impl Drop for ObjcOwned {
        fn drop(&mut self) {
            // SAFETY: `self.0` is a non-null +1 owned Objective-C object.
            unsafe {
                objc_release(self.0);
            }
        }
    }

    #[inline]
    unsafe fn class(name: &CStr) -> Id {
        // SAFETY: `name` is NUL-terminated.
        unsafe { objc_getClass(name.as_ptr()) }
    }

    #[inline]
    unsafe fn sel(name: &CStr) -> Sel {
        // SAFETY: `name` is NUL-terminated.
        unsafe { sel_registerName(name.as_ptr()) }
    }

    // Always transmute `objc_msgSend` to an exact non-variadic signature for arm64 ABI compliance.
    #[inline]
    unsafe fn msg0_id(obj: Id, s: Sel) -> Id {
        if obj.is_null() {
            return NIL;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel) -> Id =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s)
        }
    }

    #[inline]
    unsafe fn msg0_void(obj: Id, s: Sel) {
        if obj.is_null() {
            return;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel) = std::mem::transmute(objc_msgSend as *const ());
            f(obj, s);
        }
    }

    #[inline]
    unsafe fn msg0_bool(obj: Id, s: Sel) -> bool {
        if obj.is_null() {
            return false;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel) -> bool =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s)
        }
    }

    #[inline]
    unsafe fn msg0_isize(obj: Id, s: Sel) -> isize {
        if obj.is_null() {
            return 0;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel) -> isize =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s)
        }
    }

    #[inline]
    unsafe fn msg0_usize(obj: Id, s: Sel) -> usize {
        if obj.is_null() {
            return 0;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel) -> usize =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s)
        }
    }

    #[inline]
    unsafe fn msg0_i32(obj: Id, s: Sel) -> i32 {
        if obj.is_null() {
            return 0;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel) -> i32 =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s)
        }
    }

    #[inline]
    unsafe fn msg0_f64(obj: Id, s: Sel) -> f64 {
        if obj.is_null() {
            return 0.0;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel) -> f64 =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s)
        }
    }

    #[inline]
    unsafe fn msg0_point(obj: Id, s: Sel) -> CGPoint {
        if obj.is_null() {
            return CGPoint::default();
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel) -> CGPoint =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s)
        }
    }

    #[cfg(not(target_arch = "x86_64"))]
    #[inline]
    unsafe fn msg0_rect(obj: Id, s: Sel) -> CGRect {
        if obj.is_null() {
            return CGRect::default();
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel) -> CGRect =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s)
        }
    }

    #[cfg(target_arch = "x86_64")]
    #[inline]
    unsafe fn msg0_rect(obj: Id, s: Sel) -> CGRect {
        if obj.is_null() {
            return CGRect::default();
        }
        let mut out = std::mem::MaybeUninit::<CGRect>::uninit();
        unsafe {
            let f: unsafe extern "C" fn(*mut CGRect, Id, Sel) =
                std::mem::transmute(objc_msgSend_stret as *const ());
            f(out.as_mut_ptr(), obj, s);
            out.assume_init()
        }
    }

    #[inline]
    unsafe fn msg1_id(obj: Id, s: Sel, a: Id) -> Id {
        if obj.is_null() {
            return NIL;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, Id) -> Id =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a)
        }
    }

    #[inline]
    unsafe fn msg1_void_id(obj: Id, s: Sel, a: Id) {
        if obj.is_null() {
            return;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, Id) =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a);
        }
    }

    #[inline]
    unsafe fn msg1_bool_id(obj: Id, s: Sel, a: Id) -> bool {
        if obj.is_null() {
            return false;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, Id) -> bool =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a)
        }
    }

    #[inline]
    unsafe fn msg1_bool_sel(obj: Id, s: Sel, a: Sel) -> bool {
        if obj.is_null() {
            return false;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, Sel) -> bool =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a)
        }
    }

    #[inline]
    unsafe fn msg1_void_bool(obj: Id, s: Sel, a: bool) {
        if obj.is_null() {
            return;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, bool) =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a);
        }
    }

    #[inline]
    unsafe fn msg1_void_isize(obj: Id, s: Sel, a: isize) {
        if obj.is_null() {
            return;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, isize) =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a);
        }
    }

    #[inline]
    unsafe fn msg1_void_usize(obj: Id, s: Sel, a: usize) {
        if obj.is_null() {
            return;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, usize) =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a);
        }
    }

    #[inline]
    unsafe fn msg1_void_f64(obj: Id, s: Sel, a: f64) {
        if obj.is_null() {
            return;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, f64) =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a);
        }
    }

    #[inline]
    unsafe fn msg1_id_usize(obj: Id, s: Sel, a: usize) -> Id {
        if obj.is_null() {
            return NIL;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, usize) -> Id =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a)
        }
    }

    #[inline]
    unsafe fn msg1_id_i32(obj: Id, s: Sel, a: i32) -> Id {
        if obj.is_null() {
            return NIL;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, i32) -> Id =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a)
        }
    }

    #[inline]
    unsafe fn msg1_id_bool(obj: Id, s: Sel, a: bool) -> Id {
        if obj.is_null() {
            return NIL;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, bool) -> Id =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a)
        }
    }

    #[inline]
    unsafe fn msg1_id_f64(obj: Id, s: Sel, a: f64) -> Id {
        if obj.is_null() {
            return NIL;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, f64) -> Id =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a)
        }
    }

    #[inline]
    unsafe fn msg1_f64_id(obj: Id, s: Sel, a: Id) -> f64 {
        if obj.is_null() {
            return 0.0;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, Id) -> f64 =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a)
        }
    }

    #[inline]
    unsafe fn msg1_usize_usize(obj: Id, s: Sel, a: usize) -> usize {
        if obj.is_null() {
            return 0;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, usize) -> usize =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a)
        }
    }

    #[inline]
    unsafe fn msg1_id_rect(obj: Id, s: Sel, a: CGRect) -> Id {
        if obj.is_null() {
            return NIL;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, CGRect) -> Id =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a)
        }
    }

    #[inline]
    unsafe fn msg1_void_size(obj: Id, s: Sel, a: CGSize) {
        if obj.is_null() {
            return;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, CGSize) =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a);
        }
    }

    #[inline]
    unsafe fn msg2_id(obj: Id, s: Sel, a: Id, b: Id) -> Id {
        if obj.is_null() {
            return NIL;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, Id, Id) -> Id =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a, b)
        }
    }

    #[inline]
    unsafe fn msg2_bool_id(obj: Id, s: Sel, a: Id, b: Id) -> bool {
        if obj.is_null() {
            return false;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, Id, Id) -> bool =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a, b)
        }
    }

    #[inline]
    unsafe fn msg2_void_id(obj: Id, s: Sel, a: Id, b: Id) {
        if obj.is_null() {
            return;
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, Id, Id) =
                std::mem::transmute(objc_msgSend as *const ());
            f(obj, s, a, b);
        }
    }

    #[inline]
    unsafe fn msg_super0_void(sup: *const ObjcSuper, s: Sel) {
        unsafe {
            let f: unsafe extern "C" fn(*const ObjcSuper, Sel) =
                std::mem::transmute(objc_msgSendSuper as *const ());
            f(sup, s);
        }
    }

    #[inline]
    unsafe fn ns_string(s: &str) -> Id {
        unsafe {
            let cls = class(c"NSString");
            if s.is_empty() {
                return msg0_id(cls, sel(c"string"));
            }
            let alloc = msg0_id(cls, sel(c"alloc"));
            if alloc.is_null() {
                return NIL;
            }
            let init: unsafe extern "C" fn(Id, Sel, *const u8, usize, usize) -> Id =
                std::mem::transmute(objc_msgSend as *const ());
            let obj = init(
                alloc,
                sel(c"initWithBytes:length:encoding:"),
                s.as_ptr(),
                s.len(),
                NS_UTF8_STRING_ENCODING,
            );
            msg0_id(obj, sel(c"autorelease"))
        }
    }

    #[inline]
    unsafe fn ns_path_string(path: &Path) -> Id {
        let bytes = path.as_os_str().as_bytes();
        if bytes.is_empty() {
            return unsafe { ns_string("") };
        }
        unsafe {
            let fm = msg0_id(class(c"NSFileManager"), sel(c"defaultManager"));
            let f: unsafe extern "C" fn(Id, Sel, *const u8, usize) -> Id =
                std::mem::transmute(objc_msgSend as *const ());
            f(
                fm,
                sel(c"stringWithFileSystemRepresentation:length:"),
                bytes.as_ptr(),
                bytes.len(),
            )
        }
    }

    #[inline]
    unsafe fn string_from_ns(obj: Id) -> String {
        if obj.is_null() {
            return String::new();
        }
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel) -> *const c_char =
                std::mem::transmute(objc_msgSend as *const ());
            let ptr = f(obj, sel(c"UTF8String"));
            if ptr.is_null() {
                return String::new();
            }
            CStr::from_ptr(ptr).to_string_lossy().into_owned()
        }
    }

    #[inline]
    unsafe fn ns_data(bytes: &[u8]) -> Id {
        unsafe {
            let cls = class(c"NSData");
            if bytes.is_empty() {
                return msg0_id(cls, sel(c"data"));
            }
            let f: unsafe extern "C" fn(Id, Sel, *const u8, usize) -> Id =
                std::mem::transmute(objc_msgSend as *const ());
            f(
                cls,
                sel(c"dataWithBytes:length:"),
                bytes.as_ptr(),
                bytes.len(),
            )
        }
    }

    #[inline]
    unsafe fn data_bytes<'a>(data: Id) -> &'a [u8] {
        if data.is_null() {
            return &[];
        }
        unsafe {
            let len = msg0_usize(data, sel(c"length"));
            if len == 0 {
                return &[];
            }
            let f: unsafe extern "C" fn(Id, Sel) -> *const u8 =
                std::mem::transmute(objc_msgSend as *const ());
            let ptr = f(data, sel(c"bytes"));
            if ptr.is_null() {
                return &[];
            }
            std::slice::from_raw_parts(ptr, len)
        }
    }

    #[inline]
    unsafe fn workspace() -> Id {
        unsafe { msg0_id(class(c"NSWorkspace"), sel(c"sharedWorkspace")) }
    }

    #[inline]
    unsafe fn general_pasteboard() -> Id {
        unsafe { msg0_id(class(c"NSPasteboard"), sel(c"generalPasteboard")) }
    }

    #[inline]
    unsafe fn begin_write() -> Id {
        unsafe {
            let board = general_pasteboard();
            let _ = msg0_isize(board, sel(c"clearContents"));
            board
        }
    }

    #[inline]
    unsafe fn mark_own_write(board: Id) {
        unsafe {
            let _ = msg2_bool_id(
                board,
                sel(c"setString:forType:"),
                ns_string("1"),
                ns_string(OWN_WRITE_TYPE),
            );
        }
    }

    #[inline]
    unsafe fn file_url(path: &Path) -> Id {
        if path.as_os_str().is_empty() {
            return NIL;
        }
        unsafe {
            msg1_id(
                class(c"NSURL"),
                sel(c"fileURLWithPath:"),
                ns_path_string(path),
            )
        }
    }

    #[inline]
    unsafe fn url_for_target(target: &str) -> Id {
        unsafe {
            if is_web_url(target) {
                msg1_id(class(c"NSURL"), sel(c"URLWithString:"), ns_string(target))
            } else {
                file_url(Path::new(target))
            }
        }
    }

    #[inline]
    unsafe fn png_representation(rep: Id) -> Id {
        if rep.is_null() {
            return NIL;
        }
        unsafe {
            let empty = msg0_id(class(c"NSDictionary"), sel(c"dictionary"));
            let f: unsafe extern "C" fn(Id, Sel, usize, Id) -> Id =
                std::mem::transmute(objc_msgSend as *const ());
            f(
                rep,
                sel(c"representationUsingType:properties:"),
                NS_BITMAP_IMAGE_FILE_TYPE_PNG,
                empty,
            )
        }
    }

    #[inline]
    unsafe fn cg_image_to_png(cg: *mut c_void) -> Option<Vec<u8>> {
        if cg.is_null() {
            return None;
        }
        unsafe {
            let alloc = msg0_id(class(c"NSBitmapImageRep"), sel(c"alloc"));
            let rep = ObjcOwned::new(msg1_id(alloc, sel(c"initWithCGImage:"), cg))?;
            let data = png_representation(rep.as_id());
            let bytes = data_bytes(data);
            (!bytes.is_empty()).then(|| bytes.to_vec())
        }
    }

    #[inline]
    unsafe fn responds_to(obj: Id, s: Sel) -> bool {
        !obj.is_null() && unsafe { msg1_bool_sel(obj, sel(c"respondsToSelector:"), s) }
    }

    #[inline]
    unsafe fn ns_dict_3(keys: &[Id; 3], vals: &[Id; 3]) -> Id {
        unsafe {
            let f: unsafe extern "C" fn(Id, Sel, *const Id, *const Id, usize) -> Id =
                std::mem::transmute(objc_msgSend as *const ());
            f(
                class(c"NSDictionary"),
                sel(c"dictionaryWithObjects:forKeys:count:"),
                vals.as_ptr(),
                keys.as_ptr(),
                3,
            )
        }
    }

    pub fn set_thread_qos(qos: u32) {
        // SAFETY: `pthread_set_qos_class_self_np` takes a QoS class constant and relative priority.
        unsafe {
            let _ = pthread_set_qos_class_self_np(qos, 0);
        }
    }

    pub fn malloc_pressure_relief() {
        // SAFETY: passing null zone relieves all zones with goal 0 (release all idle pages).
        unsafe {
            let _ = malloc_zone_pressure_relief(ptr::null_mut(), 0);
        }
    }

    pub fn sha256(bytes: &[u8]) -> [u8; 32] {
        let mut out = [0u8; 32];
        let len = u32::try_from(bytes.len()).expect("sha256 input exceeds 4 GiB");
        let ptr = if bytes.is_empty() {
            ptr::null()
        } else {
            bytes.as_ptr().cast::<c_void>()
        };
        // SAFETY: `ptr` is valid for `len` bytes and `out` holds 32 bytes.
        unsafe {
            let _ = CC_SHA256(ptr, len, out.as_mut_ptr());
        }
        out
    }

    pub fn icon_bgra(path: &Path, px: u32) -> Option<(u32, u32, Vec<u8>)> {
        let _pool = AutoreleasePool::new();
        let side = px.clamp(1, 1024);
        let side_f = side as f64;
        // SAFETY: AppKit and CoreGraphics calls inside an active autorelease pool.
        unsafe {
            let img = msg1_id(workspace(), sel(c"iconForFile:"), ns_path_string(path));
            if img.is_null() {
                return None;
            }
            let mut rect = CGRect {
                origin: CGPoint::default(),
                size: CGSize {
                    width: side_f,
                    height: side_f,
                },
            };
            let cg_fn: unsafe extern "C" fn(Id, Sel, *mut CGRect, Id, Id) -> *mut c_void =
                std::mem::transmute(objc_msgSend as *const ());
            let cg = cg_fn(
                img,
                sel(c"CGImageForProposedRect:context:hints:"),
                &mut rect,
                NIL,
                NIL,
            );
            if cg.is_null() {
                return None;
            }
            let iw = CGImageGetWidth(cg);
            let ih = CGImageGetHeight(cg);
            if iw == 0 || ih == 0 {
                return None;
            }
            let byte_len = (side as usize).checked_mul(side as usize)?.checked_mul(4)?;
            let mut out = vec![0u8; byte_len];
            let space = CfRef::new(CGColorSpaceCreateWithName(kCGColorSpaceSRGB))?;
            let ctx = CfRef::new(CGBitmapContextCreate(
                out.as_mut_ptr().cast::<c_void>(),
                side as usize,
                side as usize,
                8,
                (side as usize) * 4,
                space.as_ptr(),
                BGRA_PREMULTIPLIED,
            ))?;
            CGContextSetInterpolationQuality(ctx.as_ptr(), CG_INTERPOLATION_HIGH);
            let scale = side_f / (iw.max(ih) as f64);
            let dw = (iw as f64) * scale;
            let dh = (ih as f64) * scale;
            let dst = CGRect {
                origin: CGPoint {
                    x: (side_f - dw) * 0.5,
                    y: (side_f - dh) * 0.5,
                },
                size: CGSize {
                    width: dw,
                    height: dh,
                },
            };
            CGContextDrawImage(ctx.as_ptr(), dst, cg);
            Some((side, side, out))
        }
    }

    pub fn image_dimensions_and_thumbnail_png(
        bytes: &[u8],
        max_px: u32,
    ) -> Option<(u32, u32, Vec<u8>)> {
        if bytes.is_empty() || max_px == 0 {
            return None;
        }
        let _pool = AutoreleasePool::new();
        // SAFETY: ImageIO and AppKit calls inside an active autorelease pool; CF objects wrapped in CfRef.
        unsafe {
            let data = ns_data(bytes);
            let src = CfRef::new(CGImageSourceCreateWithData(data, NIL))?;

            let mut width = 0u32;
            let mut height = 0u32;
            if let Some(props) =
                CfRef::new(CGImageSourceCopyPropertiesAtIndex(src.as_ptr(), 0, NIL))
            {
                let w_obj = msg1_id(
                    props.as_ptr(),
                    sel(c"objectForKey:"),
                    kCGImagePropertyPixelWidth,
                );
                let h_obj = msg1_id(
                    props.as_ptr(),
                    sel(c"objectForKey:"),
                    kCGImagePropertyPixelHeight,
                );
                let raw_w = msg0_isize(w_obj, sel(c"integerValue"));
                let raw_h = msg0_isize(h_obj, sel(c"integerValue"));
                if raw_w > 0 && raw_h > 0 {
                    width = u32::try_from(raw_w).ok()?;
                    height = u32::try_from(raw_h).ok()?;
                }
            }
            if width == 0 || height == 0 {
                let full = CfRef::new(CGImageSourceCreateImageAtIndex(src.as_ptr(), 0, NIL))?;
                width = u32::try_from(CGImageGetWidth(full.as_ptr())).ok()?;
                height = u32::try_from(CGImageGetHeight(full.as_ptr())).ok()?;
                if width == 0 || height == 0 {
                    return None;
                }
            }

            let yes = msg1_id_bool(class(c"NSNumber"), sel(c"numberWithBool:"), true);
            let max_num = msg1_id_i32(
                class(c"NSNumber"),
                sel(c"numberWithInt:"),
                max_px.min(i32::MAX as u32) as c_int,
            );
            let keys = [
                kCGImageSourceThumbnailMaxPixelSize,
                kCGImageSourceCreateThumbnailFromImageAlways,
                kCGImageSourceCreateThumbnailWithTransform,
            ];
            let vals = [max_num, yes, yes];
            let options = ns_dict_3(&keys, &vals);
            let thumb_cg = CfRef::new(CGImageSourceCreateThumbnailAtIndex(
                src.as_ptr(),
                0,
                options,
            ))?;
            let thumb_png = cg_image_to_png(thumb_cg.as_ptr())?;
            Some((width, height, thumb_png))
        }
    }

    pub fn tiff_to_png(tiff: &[u8]) -> Option<Vec<u8>> {
        if tiff.is_empty() {
            return None;
        }
        let _pool = AutoreleasePool::new();
        // SAFETY: `NSBitmapImageRep` decodes TIFF data inside an active autorelease pool.
        unsafe {
            let rep = msg1_id(
                class(c"NSBitmapImageRep"),
                sel(c"imageRepWithData:"),
                ns_data(tiff),
            );
            if rep.is_null() {
                return None;
            }
            let out = png_representation(rep);
            let bytes = data_bytes(out);
            (!bytes.is_empty()).then(|| bytes.to_vec())
        }
    }

    pub fn image_to_png(bytes: &[u8]) -> Option<Vec<u8>> {
        if bytes.is_empty() {
            return None;
        }
        if is_png(bytes) {
            return Some(bytes.to_vec());
        }
        if let Some(png) = tiff_to_png(bytes) {
            return Some(png);
        }
        let _pool = AutoreleasePool::new();
        // SAFETY: ImageIO fallback for formats like AVIF/HEIC/WebP inside an autorelease pool.
        unsafe {
            let src = CfRef::new(CGImageSourceCreateWithData(ns_data(bytes), NIL))?;
            let cg = CfRef::new(CGImageSourceCreateImageAtIndex(src.as_ptr(), 0, NIL))?;
            cg_image_to_png(cg.as_ptr())
        }
    }

    unsafe fn every_pixel_opaque(image: *mut c_void) -> bool {
        // SAFETY: `image` is a valid non-null CGImageRef.
        unsafe {
            match CGImageGetAlphaInfo(image) {
                CG_ALPHA_NONE | CG_ALPHA_NONE_SKIP_LAST | CG_ALPHA_NONE_SKIP_FIRST => return true,
                _ => {}
            }
            let w = CGImageGetWidth(image);
            let h = CGImageGetHeight(image);
            if w == 0 || h == 0 {
                return false;
            }
            let Some(pixel_count) = w.checked_mul(h) else {
                return false;
            };
            if pixel_count > MAX_OPAQUE_CHECK_PIXELS {
                return false;
            }
            let Some(row_bytes) = w.checked_mul(4) else {
                return false;
            };
            let Some(byte_len) = pixel_count.checked_mul(4) else {
                return false;
            };
            let mut pixels = vec![0u8; byte_len];
            let Some(space) = CfRef::new(CGColorSpaceCreateDeviceRGB()) else {
                return false;
            };
            let Some(ctx) = CfRef::new(CGBitmapContextCreate(
                pixels.as_mut_ptr().cast::<c_void>(),
                w,
                h,
                8,
                row_bytes,
                space.as_ptr(),
                CG_ALPHA_PREMULTIPLIED_LAST,
            )) else {
                return false;
            };
            let dst = CGRect {
                origin: CGPoint::default(),
                size: CGSize {
                    width: w as f64,
                    height: h as f64,
                },
            };
            CGContextDrawImage(ctx.as_ptr(), dst, image);
            all_pixels_opaque(&pixels)
        }
    }

    pub fn compress_opaque_png_to_avif(png: &[u8]) -> Option<Vec<u8>> {
        if png.is_empty() {
            return None;
        }
        let _pool = AutoreleasePool::new();
        // SAFETY: ImageIO source/destination objects are wrapped in CfRef inside an autorelease pool.
        unsafe {
            let src = CfRef::new(CGImageSourceCreateWithData(ns_data(png), NIL))?;
            let image = CfRef::new(CGImageSourceCreateImageAtIndex(src.as_ptr(), 0, NIL))?;
            if !every_pixel_opaque(image.as_ptr()) {
                return None;
            }
            let out = msg0_id(class(c"NSMutableData"), sel(c"data"));
            if out.is_null() {
                return None;
            }
            let dest = CfRef::new(CGImageDestinationCreateWithData(
                out,
                ns_string(AVIF_UTI),
                1,
                NIL,
            ))?;
            let quality = msg1_id_f64(class(c"NSNumber"), sel(c"numberWithDouble:"), AVIF_QUALITY);
            let props = msg2_id(
                class(c"NSDictionary"),
                sel(c"dictionaryWithObject:forKey:"),
                quality,
                kCGImageDestinationLossyCompressionQuality,
            );
            CGImageDestinationAddImageFromSource(dest.as_ptr(), src.as_ptr(), 0, props);
            if !CGImageDestinationFinalize(dest.as_ptr()) {
                return None;
            }
            let bytes = data_bytes(out);
            if bytes.is_empty()
                || (bytes.len() as u128) * AVIF_MAX_RATIO_DEN
                    > (png.len() as u128) * AVIF_MAX_RATIO_NUM
            {
                return None;
            }
            Some(bytes.to_vec())
        }
    }

    struct FormatterCache {
        time_only: Id,
        weekday_only: Id,
        date_only: Id,
        date_and_time: Id,
    }

    impl FormatterCache {
        fn new() -> Self {
            Self {
                time_only: NIL,
                weekday_only: NIL,
                date_only: NIL,
                date_and_time: NIL,
            }
        }

        unsafe fn make_formatter(date_style: usize, time_style: usize) -> Id {
            unsafe {
                let fmt = msg0_id(class(c"NSDateFormatter"), sel(c"new"));
                msg1_void_usize(fmt, sel(c"setDateStyle:"), date_style);
                msg1_void_usize(fmt, sel(c"setTimeStyle:"), time_style);
                fmt
            }
        }

        unsafe fn time_only(&mut self) -> Id {
            if self.time_only.is_null() {
                self.time_only = unsafe {
                    Self::make_formatter(NS_DATE_FORMATTER_NO_STYLE, NS_DATE_FORMATTER_SHORT_STYLE)
                };
            }
            self.time_only
        }

        unsafe fn weekday_only(&mut self) -> Id {
            if self.weekday_only.is_null() {
                self.weekday_only = unsafe {
                    let fmt = msg0_id(class(c"NSDateFormatter"), sel(c"new"));
                    msg1_void_id(
                        fmt,
                        sel(c"setLocalizedDateFormatFromTemplate:"),
                        ns_string("EEEE"),
                    );
                    fmt
                };
            }
            self.weekday_only
        }

        unsafe fn date_only(&mut self) -> Id {
            if self.date_only.is_null() {
                self.date_only = unsafe {
                    Self::make_formatter(NS_DATE_FORMATTER_MEDIUM_STYLE, NS_DATE_FORMATTER_NO_STYLE)
                };
            }
            self.date_only
        }

        unsafe fn date_and_time(&mut self) -> Id {
            if self.date_and_time.is_null() {
                self.date_and_time = unsafe {
                    Self::make_formatter(
                        NS_DATE_FORMATTER_MEDIUM_STYLE,
                        NS_DATE_FORMATTER_SHORT_STYLE,
                    )
                };
            }
            self.date_and_time
        }
    }

    impl Drop for FormatterCache {
        fn drop(&mut self) {
            for ptr in [
                self.time_only,
                self.weekday_only,
                self.date_only,
                self.date_and_time,
            ] {
                if !ptr.is_null() {
                    // SAFETY: each non-null pointer was created via `NSDateFormatter new`.
                    unsafe {
                        objc_release(ptr);
                    }
                }
            }
        }
    }

    thread_local! {
        static DATE_FORMATTERS: RefCell<FormatterCache> = RefCell::new(FormatterCache::new());
    }

    pub fn relative_date(epoch_secs: i64) -> String {
        let _pool = AutoreleasePool::new();
        DATE_FORMATTERS.with(|cache| {
            let mut cache = cache.borrow_mut();
            // SAFETY: Foundation date/calendar formatting inside an active autorelease pool.
            unsafe {
                let date = msg1_id_f64(
                    class(c"NSDate"),
                    sel(c"dateWithTimeIntervalSince1970:"),
                    epoch_secs as f64,
                );
                let now = msg0_id(class(c"NSDate"), sel(c"date"));
                let calendar = msg0_id(class(c"NSCalendar"), sel(c"currentCalendar"));
                let from = msg1_id(calendar, sel(c"startOfDayForDate:"), date);
                let to = msg1_id(calendar, sel(c"startOfDayForDate:"), now);
                let comp_fn: unsafe extern "C" fn(Id, Sel, usize, Id, Id, usize) -> Id =
                    std::mem::transmute(objc_msgSend as *const ());
                let parts = comp_fn(
                    calendar,
                    sel(c"components:fromDate:toDate:options:"),
                    NS_CALENDAR_UNIT_DAY,
                    from,
                    to,
                    0,
                );
                let days = msg0_isize(parts, sel(c"day"));
                if days == 1 {
                    return "Yesterday".to_owned();
                }
                if days == 0 {
                    let time =
                        string_from_ns(msg1_id(cache.time_only(), sel(c"stringFromDate:"), date));
                    return format!("Today at {time}");
                }
                if (2..=6).contains(&days) {
                    let weekday = string_from_ns(msg1_id(
                        cache.weekday_only(),
                        sel(c"stringFromDate:"),
                        date,
                    ));
                    let time =
                        string_from_ns(msg1_id(cache.time_only(), sel(c"stringFromDate:"), date));
                    return format!("{weekday} at {time}");
                }
                string_from_ns(msg1_id(cache.date_only(), sel(c"stringFromDate:"), date))
            }
        })
    }

    pub fn detailed_date(epoch_secs: f64) -> String {
        if !epoch_secs.is_finite() {
            return String::new();
        }
        let _pool = AutoreleasePool::new();
        DATE_FORMATTERS.with(|cache| {
            let mut cache = cache.borrow_mut();
            // SAFETY: Foundation date/calendar formatting inside an active autorelease pool.
            unsafe {
                let date = msg1_id_f64(
                    class(c"NSDate"),
                    sel(c"dateWithTimeIntervalSince1970:"),
                    epoch_secs,
                );
                let calendar = msg0_id(class(c"NSCalendar"), sel(c"currentCalendar"));
                let today = msg1_bool_id(calendar, sel(c"isDateInToday:"), date);
                let yesterday = !today && msg1_bool_id(calendar, sel(c"isDateInYesterday:"), date);
                if today {
                    let s =
                        string_from_ns(msg1_id(cache.time_only(), sel(c"stringFromDate:"), date));
                    return format!("Today at {s}");
                }
                if yesterday {
                    let s =
                        string_from_ns(msg1_id(cache.time_only(), sel(c"stringFromDate:"), date));
                    return format!("Yesterday at {s}");
                }
                string_from_ns(msg1_id(
                    cache.date_and_time(),
                    sel(c"stringFromDate:"),
                    date,
                ))
            }
        })
    }

    enum WorkspaceJob {
        Open(String),
        Reveal(PathBuf),
    }

    unsafe extern "C" fn workspace_worker(ctx: *mut c_void) {
        if ctx.is_null() {
            return;
        }
        let _ = catch_unwind(AssertUnwindSafe(|| {
            // SAFETY: `ctx` was created via `Box::into_raw(Box::new(WorkspaceJob))` in `dispatch_workspace`.
            let job = unsafe { Box::from_raw(ctx.cast::<WorkspaceJob>()) };
            run_workspace_job(*job);
        }));
    }

    fn run_workspace_job(job: WorkspaceJob) {
        let _pool = AutoreleasePool::new();
        // SAFETY: NSWorkspace/NSFileManager calls inside an autorelease pool.
        unsafe {
            match job {
                WorkspaceJob::Open(target) => {
                    let url = url_for_target(&target);
                    if !url.is_null() {
                        let _ = msg1_bool_id(workspace(), sel(c"openURL:"), url);
                    }
                }
                WorkspaceJob::Reveal(path) => {
                    if !path_exists(&path) {
                        return;
                    }
                    let url = file_url(&path);
                    if url.is_null() {
                        return;
                    }
                    let urls = msg1_id(class(c"NSArray"), sel(c"arrayWithObject:"), url);
                    msg1_void_id(workspace(), sel(c"activateFileViewerSelectingURLs:"), urls);
                }
            }
        }
    }

    unsafe fn path_exists(path: &Path) -> bool {
        if path.as_os_str().is_empty() {
            return false;
        }
        // SAFETY: NSFileManager checks inside caller's autorelease pool.
        unsafe {
            let fm = msg0_id(class(c"NSFileManager"), sel(c"defaultManager"));
            let ns_path = ns_path_string(path);
            if msg1_bool_id(fm, sel(c"fileExistsAtPath:"), ns_path) {
                return true;
            }
            !msg2_id(
                fm,
                sel(c"destinationOfSymbolicLinkAtPath:error:"),
                ns_path,
                NIL,
            )
            .is_null()
        }
    }

    fn dispatch_workspace(job: WorkspaceJob) {
        // SAFETY: global concurrent queue is process-lifetime; ownership of `job` transfers to worker.
        unsafe {
            let queue = dispatch_get_global_queue(QOS_USER_INITIATED as isize, 0);
            if queue.is_null() {
                run_workspace_job(job);
                return;
            }
            let ctx = Box::into_raw(Box::new(job)).cast::<c_void>();
            dispatch_async_f(queue, ctx, workspace_worker);
        }
    }

    pub fn open_target(target: &str) {
        if target.is_empty() {
            return;
        }
        dispatch_workspace(WorkspaceJob::Open(target.to_owned()));
    }

    pub fn reveal_in_finder(path: &Path) {
        if path.as_os_str().is_empty() {
            return;
        }
        dispatch_workspace(WorkspaceJob::Reveal(path.to_path_buf()));
    }

    pub fn frontmost_app() -> Option<FrontApp> {
        let _pool = AutoreleasePool::new();
        // SAFETY: NSWorkspace/NSRunningApplication calls inside an active autorelease pool.
        unsafe {
            let app = msg0_id(workspace(), sel(c"frontmostApplication"));
            if app.is_null() {
                return None;
            }
            let pid = msg0_i32(app, sel(c"processIdentifier"));
            let bundle_id = string_from_ns(msg0_id(app, sel(c"bundleIdentifier")));
            let localized = string_from_ns(msg0_id(app, sel(c"localizedName")));
            let name = source_name(&bundle_id, &localized);
            Some(FrontApp {
                pid,
                bundle_id,
                name,
            })
        }
    }

    pub fn own_pid() -> i32 {
        let _pool = AutoreleasePool::new();
        // SAFETY: NSProcessInfo singleton query.
        unsafe {
            let info = msg0_id(class(c"NSProcessInfo"), sel(c"processInfo"));
            msg0_i32(info, sel(c"processIdentifier"))
        }
    }

    pub fn activate_pid(pid: i32) -> bool {
        if pid <= 0 {
            return false;
        }
        let _pool = AutoreleasePool::new();
        // SAFETY: NSRunningApplication lookup and activation inside an autorelease pool.
        unsafe {
            let app = msg1_id_i32(
                class(c"NSRunningApplication"),
                sel(c"runningApplicationWithProcessIdentifier:"),
                pid,
            );
            if app.is_null() {
                return false;
            }
            let f: unsafe extern "C" fn(Id, Sel, usize) -> bool =
                std::mem::transmute(objc_msgSend as *const ());
            let _ = f(app, sel(c"activateWithOptions:"), 0);
            true
        }
    }

    pub fn is_pid_active(pid: i32) -> bool {
        if pid <= 0 {
            return false;
        }
        let _pool = AutoreleasePool::new();
        // SAFETY: NSRunningApplication lookup inside an autorelease pool.
        unsafe {
            let app = msg1_id_i32(
                class(c"NSRunningApplication"),
                sel(c"runningApplicationWithProcessIdentifier:"),
                pid,
            );
            !app.is_null() && msg0_bool(app, sel(c"isActive"))
        }
    }

    pub fn is_accessibility_trusted(prompt: bool) -> bool {
        if !prompt {
            // SAFETY: queries Accessibility trust without UI.
            return unsafe { AXIsProcessTrusted() };
        }
        let _pool = AutoreleasePool::new();
        // SAFETY: passes valid options dictionary with kAXTrustedCheckOptionPrompt = @YES.
        unsafe {
            let yes = msg1_id_bool(class(c"NSNumber"), sel(c"numberWithBool:"), true);
            let options = msg2_id(
                class(c"NSDictionary"),
                sel(c"dictionaryWithObject:forKey:"),
                yes,
                kAXTrustedCheckOptionPrompt,
            );
            AXIsProcessTrustedWithOptions(options)
        }
    }

    pub fn is_secure_event_input_enabled() -> bool {
        // SAFETY: pure Carbon query.
        unsafe { IsSecureEventInputEnabled() }
    }

    pub fn post_cmd_v() -> bool {
        if is_secure_event_input_enabled() {
            return false;
        }
        // SAFETY: creates key-down and key-up CGEvents for Cmd-V and releases both via CfRef.
        unsafe {
            for down in [true, false] {
                let Some(event) =
                    CfRef::new(CGEventCreateKeyboardEvent(ptr::null_mut(), VK_ANSI_V, down))
                else {
                    return false;
                };
                CGEventSetFlags(event.as_ptr(), CG_EVENT_FLAG_COMMAND);
                CGEventPost(CG_EVENT_TAP_HID, event.as_ptr());
            }
        }
        true
    }

    pub fn copy_target_to_pasteboard(target: &str) {
        if target.is_empty() {
            return;
        }
        let _pool = AutoreleasePool::new();
        // SAFETY: NSPasteboard writes inside an active autorelease pool.
        unsafe {
            let url = url_for_target(target);
            if url.is_null() {
                return;
            }
            let board = begin_write();
            let items = msg1_id(class(c"NSArray"), sel(c"arrayWithObject:"), url);
            let _ = msg1_bool_id(board, sel(c"writeObjects:"), items);
            if is_web_url(target) {
                let _ = msg2_bool_id(
                    board,
                    sel(c"setString:forType:"),
                    ns_string(target),
                    ns_string(PLAIN_TEXT_UTI),
                );
            }
            mark_own_write(board);
        }
    }

    pub fn write_text_with_marker(text: &str) {
        let _pool = AutoreleasePool::new();
        // SAFETY: NSPasteboard writes inside an active autorelease pool.
        unsafe {
            let board = begin_write();
            let _ = msg2_bool_id(
                board,
                sel(c"setString:forType:"),
                ns_string(text),
                ns_string(PLAIN_TEXT_UTI),
            );
            mark_own_write(board);
        }
    }

    pub fn write_file_with_marker(path: &Path) {
        let _pool = AutoreleasePool::new();
        // SAFETY: NSPasteboard writes inside an active autorelease pool.
        unsafe {
            let url = file_url(path);
            if url.is_null() {
                return;
            }
            let board = begin_write();
            let items = msg1_id(class(c"NSArray"), sel(c"arrayWithObject:"), url);
            let _ = msg1_bool_id(board, sel(c"writeObjects:"), items);
            mark_own_write(board);
        }
    }

    pub fn write_png_with_marker(png: &[u8]) {
        let _pool = AutoreleasePool::new();
        // SAFETY: NSPasteboard writes inside an active autorelease pool.
        unsafe {
            let board = begin_write();
            if !png.is_empty() {
                let owned = if is_png(png) { None } else { image_to_png(png) };
                let payload = owned.as_deref().unwrap_or(png);
                if is_png(payload) {
                    let _ = msg2_bool_id(
                        board,
                        sel(c"setData:forType:"),
                        ns_data(payload),
                        ns_string(PNG_UTI),
                    );
                }
            }
            mark_own_write(board);
        }
    }

    pub fn pasteboard_change_count() -> isize {
        let _pool = AutoreleasePool::new();
        // SAFETY: NSPasteboard query inside an active autorelease pool.
        unsafe { msg0_isize(general_pasteboard(), sel(c"changeCount")) }
    }

    pub fn pasteboard_types() -> Vec<String> {
        let _pool = AutoreleasePool::new();
        // SAFETY: NSPasteboard query inside an active autorelease pool.
        unsafe {
            let types = msg0_id(general_pasteboard(), sel(c"types"));
            if types.is_null() {
                return Vec::new();
            }
            let count = msg0_usize(types, sel(c"count"));
            let mut out = Vec::with_capacity(count);
            for i in 0..count {
                let item = msg1_id_usize(types, sel(c"objectAtIndex:"), i);
                if !item.is_null() {
                    out.push(string_from_ns(item));
                }
            }
            out
        }
    }

    pub fn pasteboard_files(max_count: usize) -> Vec<PathBuf> {
        if max_count == 0 {
            return Vec::new();
        }
        let _pool = AutoreleasePool::new();
        // SAFETY: NSPasteboard URL query inside an active autorelease pool.
        unsafe {
            let url_classes = msg1_id(class(c"NSArray"), sel(c"arrayWithObject:"), class(c"NSURL"));
            let yes = msg1_id_bool(class(c"NSNumber"), sel(c"numberWithBool:"), true);
            let options = msg2_id(
                class(c"NSDictionary"),
                sel(c"dictionaryWithObject:forKey:"),
                yes,
                NSPasteboardURLReadingFileURLsOnlyKey,
            );
            let urls = msg2_id(
                general_pasteboard(),
                sel(c"readObjectsForClasses:options:"),
                url_classes,
                options,
            );
            if urls.is_null() {
                return Vec::new();
            }
            let total = msg0_usize(urls, sel(c"count")).min(max_count);
            let mut out = Vec::with_capacity(total);
            for i in 0..total {
                let raw_url = msg1_id_usize(urls, sel(c"objectAtIndex:"), i);
                let std_url = msg0_id(raw_url, sel(c"standardizedURL"));
                let path_ns = msg0_id(std_url, sel(c"path"));
                let s = string_from_ns(path_ns);
                if !s.is_empty() {
                    out.push(PathBuf::from(s));
                }
            }
            out
        }
    }

    pub fn pasteboard_image_bytes(max_bytes: usize) -> Option<(Vec<u8>, bool)> {
        if max_bytes == 0 {
            return None;
        }
        let _pool = AutoreleasePool::new();
        // SAFETY: checks `length` before reading/copying payload bytes.
        unsafe {
            let board = general_pasteboard();
            let png = msg1_id(board, sel(c"dataForType:"), ns_string(PNG_UTI));
            let (data, is_tiff) = if !png.is_null() {
                (png, false)
            } else {
                let tiff = msg1_id(board, sel(c"dataForType:"), ns_string(TIFF_UTI));
                if tiff.is_null() {
                    return None;
                }
                (tiff, true)
            };
            let len = msg0_usize(data, sel(c"length"));
            if len == 0 || len > max_bytes {
                return None;
            }
            let bytes = data_bytes(data);
            if bytes.is_empty() || bytes.len() > max_bytes {
                return None;
            }
            Some((bytes.to_vec(), is_tiff))
        }
    }

    pub fn pasteboard_text(max_bytes: usize) -> Option<String> {
        if max_bytes == 0 {
            return None;
        }
        let _pool = AutoreleasePool::new();
        // SAFETY: checks UTF-16 length (lower bound on UTF-8 bytes) and UTF-8 byte count before copying.
        unsafe {
            let s = msg1_id(
                general_pasteboard(),
                sel(c"stringForType:"),
                ns_string(PLAIN_TEXT_UTI),
            );
            if s.is_null() {
                return None;
            }
            let utf16_len = msg0_usize(s, sel(c"length"));
            if utf16_len == 0 || utf16_len > max_bytes {
                return None;
            }
            let utf8_len = msg1_usize_usize(
                s,
                sel(c"lengthOfBytesUsingEncoding:"),
                NS_UTF8_STRING_ENCODING,
            );
            if utf8_len > max_bytes {
                return None;
            }
            let text = string_from_ns(s);
            if text.is_empty() || text.len() > max_bytes {
                return None;
            }
            Some(text)
        }
    }

    struct HotKeyState {
        callback: Box<dyn Fn(u32) + Send + 'static>,
    }

    unsafe extern "C" fn on_hot_key(
        _next_handler: *mut c_void,
        event: *mut c_void,
        user_data: *mut c_void,
    ) -> i32 {
        if event.is_null() || user_data.is_null() {
            return 0;
        }
        let mut id = EventHotKeyId {
            signature: 0,
            id: 0,
        };
        let mut actual_kind: u32 = 0;
        let mut actual_size: usize = 0;
        // SAFETY: reads `EventHotKeyId` parameter from Carbon event and invokes boxed callback.
        unsafe {
            if GetEventParameter(
                event,
                CARBON_DIRECT_OBJECT,
                CARBON_HOT_KEY_ID_TYPE,
                &mut actual_kind,
                std::mem::size_of::<EventHotKeyId>(),
                &mut actual_size,
                (&mut id as *mut EventHotKeyId).cast::<c_void>(),
            ) != 0
            {
                return 0;
            }
            if actual_kind != CARBON_HOT_KEY_ID_TYPE
                || actual_size != std::mem::size_of::<EventHotKeyId>()
                || id.signature != HOTKEY_SIGNATURE
            {
                return 0;
            }
            if id.id != HOTKEY_SEARCH_ID && id.id != HOTKEY_BOARD_ID {
                return 0;
            }
            let state = &*(user_data.cast::<HotKeyState>());
            let _ = catch_unwind(AssertUnwindSafe(|| (state.callback)(id.id)));
        }
        0
    }

    /// Carbon HIToolbox global hotkey registration (Option-Space and Option-Shift-C).
    pub struct HotKeyHandle {
        handler_ref: *mut c_void,
        hotkey_refs: [*mut c_void; 2],
        hotkey_count: usize,
        user_data: *mut HotKeyState,
    }

    impl HotKeyHandle {
        pub fn register(on_hotkey: impl Fn(u32) + Send + 'static) -> Option<HotKeyHandle> {
            let user_data = Box::into_raw(Box::new(HotKeyState {
                callback: Box::new(on_hotkey),
            }));
            // SAFETY: installs Carbon event handler on the application target and registers both hotkeys.
            unsafe {
                let target = GetApplicationEventTarget();
                if target.is_null() {
                    drop(Box::from_raw(user_data));
                    return None;
                }
                let spec = EventTypeSpec {
                    class: CARBON_KEYBOARD_CLASS,
                    kind: CARBON_HOT_KEY_PRESSED,
                };
                let mut handler_ref: *mut c_void = ptr::null_mut();
                if InstallEventHandler(
                    target,
                    on_hot_key,
                    1,
                    &spec,
                    user_data.cast::<c_void>(),
                    &mut handler_ref,
                ) != 0
                    || handler_ref.is_null()
                {
                    drop(Box::from_raw(user_data));
                    return None;
                }
                let keys = [
                    (HOTKEY_SEARCH_ID, CARBON_SPACE_KEY, CARBON_OPTION_KEY),
                    (
                        HOTKEY_BOARD_ID,
                        CARBON_C_KEY,
                        CARBON_OPTION_KEY | CARBON_SHIFT_KEY,
                    ),
                ];
                let mut hotkey_refs = [ptr::null_mut(); 2];
                let mut hotkey_count = 0usize;
                for (id, key_code, mods) in keys {
                    let mut hk_ref: *mut c_void = ptr::null_mut();
                    let hk_id = EventHotKeyId {
                        signature: HOTKEY_SIGNATURE,
                        id,
                    };
                    if RegisterEventHotKey(key_code, mods, hk_id, target, 0, &mut hk_ref) == 0
                        && !hk_ref.is_null()
                    {
                        hotkey_refs[hotkey_count] = hk_ref;
                        hotkey_count += 1;
                    }
                }
                if hotkey_count == 0 {
                    let _ = RemoveEventHandler(handler_ref);
                    drop(Box::from_raw(user_data));
                    return None;
                }
                Some(HotKeyHandle {
                    handler_ref,
                    hotkey_refs,
                    hotkey_count,
                    user_data,
                })
            }
        }
    }

    impl Drop for HotKeyHandle {
        fn drop(&mut self) {
            // SAFETY: unregister hotkeys and remove the handler before freeing `user_data`.
            unsafe {
                for &hk in &self.hotkey_refs[..self.hotkey_count] {
                    if !hk.is_null() {
                        let _ = UnregisterEventHotKey(hk);
                    }
                }
                if !self.handler_ref.is_null() {
                    let _ = RemoveEventHandler(self.handler_ref);
                }
                if !self.user_data.is_null() {
                    drop(Box::from_raw(self.user_data));
                }
            }
        }
    }

    fn cocoa_to_top_left(rect: CGRect, primary_h: f64) -> ScreenRect {
        let top_left_y = primary_h - (rect.origin.y + rect.size.height);
        ScreenRect {
            x: rect.origin.x as f32,
            y: top_left_y as f32,
            w: rect.size.width as f32,
            h: rect.size.height as f32,
        }
    }

    pub fn pointer_screen_visible_frame() -> ScreenRect {
        let _pool = AutoreleasePool::new();
        // SAFETY: NSScreen and NSEvent queries inside an active autorelease pool.
        unsafe {
            let screens = msg0_id(class(c"NSScreen"), sel(c"screens"));
            let count = if screens.is_null() {
                0
            } else {
                msg0_usize(screens, sel(c"count"))
            };
            let primary_h = if count > 0 {
                let first = msg1_id_usize(screens, sel(c"objectAtIndex:"), 0);
                msg0_rect(first, sel(c"frame")).size.height
            } else {
                900.0
            };
            let mouse = msg0_point(class(c"NSEvent"), sel(c"mouseLocation"));
            for i in 0..count.min(32) {
                let screen = msg1_id_usize(screens, sel(c"objectAtIndex:"), i);
                let frame = msg0_rect(screen, sel(c"frame"));
                let inside = mouse.x >= frame.origin.x
                    && mouse.x < frame.origin.x + frame.size.width
                    && mouse.y >= frame.origin.y
                    && mouse.y < frame.origin.y + frame.size.height;
                if inside {
                    let visible = msg0_rect(screen, sel(c"visibleFrame"));
                    return cocoa_to_top_left(visible, primary_h);
                }
            }
            let main = msg0_id(class(c"NSScreen"), sel(c"mainScreen"));
            if !main.is_null() {
                let visible = msg0_rect(main, sel(c"visibleFrame"));
                return cocoa_to_top_left(visible, primary_h);
            }
            ScreenRect {
                x: 0.0,
                y: 0.0,
                w: 1440.0,
                h: 900.0,
            }
        }
    }

    pub fn has_glass_effect_view() -> bool {
        // SAFETY: runtime class lookup.
        unsafe { !class(c"NSGlassEffectView").is_null() }
    }

    pub fn reduce_transparency() -> bool {
        let _pool = AutoreleasePool::new();
        // SAFETY: NSWorkspace accessibility property query inside an autorelease pool.
        unsafe {
            msg0_bool(
                workspace(),
                sel(c"accessibilityDisplayShouldReduceTransparency"),
            )
        }
    }

    unsafe extern "C" fn glass_hit_test(_this: Id, _sel: Sel, _point: CGPoint) -> Id {
        NIL
    }

    unsafe fn glass_view_class() -> Id {
        static CLASS: OnceLock<usize> = OnceLock::new();
        *CLASS.get_or_init(|| {
            // SAFETY: registers a click-through subclass of NSGlassEffectView once per process.
            unsafe {
                let existing = class(GLASS_VIEW_CLASS);
                if !existing.is_null() {
                    return existing as usize;
                }
                let super_cls = class(c"NSGlassEffectView");
                if super_cls.is_null() {
                    return 0;
                }
                let cls = objc_allocateClassPair(super_cls, GLASS_VIEW_CLASS.as_ptr(), 0);
                if cls.is_null() {
                    return 0;
                }
                let _ = class_addMethod(
                    cls,
                    sel(c"hitTest:"),
                    glass_hit_test as *const c_void,
                    c"@@:{CGPoint=dd}".as_ptr(),
                );
                objc_registerClassPair(cls);
                cls as usize
            }
        }) as Id
    }

    unsafe fn collect_material_views(
        view: Id,
        depth: usize,
        glass_cls: Id,
        effect_cls: Id,
        glass_views: &mut Vec<Id>,
        effect_views: &mut Vec<Id>,
    ) {
        if view.is_null() || depth > 4 {
            return;
        }
        // SAFETY: inspects live NSView hierarchy on the main thread.
        unsafe {
            if !glass_cls.is_null() && msg1_bool_id(view, sel(c"isKindOfClass:"), glass_cls) {
                glass_views.push(view);
                return;
            }
            if !effect_cls.is_null() && msg1_bool_id(view, sel(c"isKindOfClass:"), effect_cls) {
                effect_views.push(view);
                return;
            }
            let subviews = msg0_id(view, sel(c"subviews"));
            if subviews.is_null() {
                return;
            }
            let count = msg0_usize(subviews, sel(c"count"));
            for i in 0..count {
                let sub = msg1_id_usize(subviews, sel(c"objectAtIndex:"), i);
                collect_material_views(
                    sub,
                    depth + 1,
                    glass_cls,
                    effect_cls,
                    glass_views,
                    effect_views,
                );
            }
        }
    }

    /// Configures a Coffee `NSWindow` as a translucent floating panel.
    ///
    /// Preserves Coffee's `contentView` so `coffee_view_in(window.contentView)`
    /// continues to locate the Metal `CoffeeView`. When `NSGlassEffectView` is
    /// available and Reduce Transparency is off, styles any existing glass view
    /// (such as Coffee's `CoffeeGlass`) or inserts a click-through sibling glass
    /// view below the Metal view inside Coffee's plain `NSView` container, and
    /// hides the underlying `NSVisualEffectView`.
    #[allow(clippy::not_unsafe_ptr_arg_deref)]
    pub fn configure_panel_window(
        ns_window: *mut c_void,
        level: isize,
        corner_radius: f64,
        clear_glass: bool,
    ) {
        if ns_window.is_null() {
            return;
        }
        let radius = if corner_radius.is_finite() {
            corner_radius.max(0.0)
        } else {
            0.0
        };
        let _pool = AutoreleasePool::new();
        // SAFETY: AppKit window and view hierarchy configuration on the main thread.
        unsafe {
            let win = ns_window;
            msg1_void_bool(win, sel(c"setOpaque:"), false);
            let clear = msg0_id(class(c"NSColor"), sel(c"clearColor"));
            msg1_void_id(win, sel(c"setBackgroundColor:"), clear);
            msg1_void_bool(win, sel(c"setHasShadow:"), true);
            msg1_void_isize(win, sel(c"setLevel:"), level);
            msg1_void_isize(
                win,
                sel(c"setAnimationBehavior:"),
                NS_WINDOW_ANIMATION_BEHAVIOR_NONE,
            );
            msg1_void_bool(win, sel(c"setHidesOnDeactivate:"), false);
            msg1_void_usize(
                win,
                sel(c"setCollectionBehavior:"),
                NS_WINDOW_COLLECTION_BEHAVIOR_PANEL,
            );

            let content = msg0_id(win, sel(c"contentView"));
            if content.is_null() {
                return;
            }
            let glass_cls = class(c"NSGlassEffectView");
            let effect_cls = class(c"NSVisualEffectView");
            let mut glass_views = Vec::new();
            let mut effect_views = Vec::new();
            collect_material_views(
                content,
                0,
                glass_cls,
                effect_cls,
                &mut glass_views,
                &mut effect_views,
            );

            let use_glass = !glass_cls.is_null() && !reduce_transparency();
            if use_glass {
                // Only insert a sibling glass view into a plain NSView container (e.g. Coffee's
                // vibrancy container or wrap_content wrapper), never inside CoffeeView itself.
                let is_plain_container =
                    msg1_bool_id(content, sel(c"isMemberOfClass:"), class(c"NSView"));
                if glass_views.is_empty() && is_plain_container {
                    let custom_cls = glass_view_class();
                    if !custom_cls.is_null() {
                        let bounds = msg0_rect(content, sel(c"bounds"));
                        let alloc = msg0_id(custom_cls, sel(c"alloc"));
                        if let Some(glass) =
                            ObjcOwned::new(msg1_id_rect(alloc, sel(c"initWithFrame:"), bounds))
                        {
                            msg1_void_usize(
                                glass.as_id(),
                                sel(c"setAutoresizingMask:"),
                                NS_VIEW_RESIZE_BOTH,
                            );
                            let add_fn: unsafe extern "C" fn(Id, Sel, Id, isize, Id) =
                                std::mem::transmute(objc_msgSend as *const ());
                            add_fn(
                                content,
                                sel(c"addSubview:positioned:relativeTo:"),
                                glass.as_id(),
                                NS_WINDOW_BELOW,
                                NIL,
                            );
                            glass_views.push(glass.as_id());
                        }
                    }
                }
                if !glass_views.is_empty() {
                    let style = if clear_glass {
                        NS_GLASS_STYLE_CLEAR
                    } else {
                        NS_GLASS_STYLE_REGULAR
                    };
                    let set_style = sel(c"setStyle:");
                    let set_radius = sel(c"setCornerRadius:");
                    for &glass in &glass_views {
                        msg1_void_bool(glass, sel(c"setHidden:"), false);
                        if responds_to(glass, set_style) {
                            msg1_void_isize(glass, set_style, style);
                        }
                        if responds_to(glass, set_radius) {
                            msg1_void_f64(glass, set_radius, radius);
                        }
                    }
                    for &fx in &effect_views {
                        msg1_void_bool(fx, sel(c"setHidden:"), true);
                    }
                    return;
                }
            }

            let own_glass_cls = class(GLASS_VIEW_CLASS);
            if !own_glass_cls.is_null() {
                for &glass in &glass_views {
                    if msg1_bool_id(glass, sel(c"isKindOfClass:"), own_glass_cls) {
                        msg1_void_bool(glass, sel(c"setHidden:"), true);
                    }
                }
            }
            for &fx in &effect_views {
                msg1_void_bool(fx, sel(c"setHidden:"), false);
                msg1_void_isize(
                    fx,
                    sel(c"setMaterial:"),
                    NS_VISUAL_EFFECT_MATERIAL_HUD_WINDOW,
                );
                msg1_void_isize(
                    fx,
                    sel(c"setBlendingMode:"),
                    NS_VISUAL_EFFECT_BLENDING_BEHIND_WINDOW,
                );
                msg1_void_isize(fx, sel(c"setState:"), NS_VISUAL_EFFECT_STATE_ACTIVE);
                msg1_void_bool(fx, sel(c"setWantsLayer:"), true);
                let layer = msg0_id(fx, sel(c"layer"));
                if !layer.is_null() {
                    msg1_void_f64(layer, sel(c"setCornerRadius:"), radius);
                    msg1_void_bool(layer, sel(c"setMasksToBounds:"), true);
                }
            }
        }
    }

    /// Sets the window's Aqua/DarkAqua appearance (`None` restores system default).
    #[allow(clippy::not_unsafe_ptr_arg_deref)]
    pub fn set_window_appearance(ns_window: *mut c_void, dark: Option<bool>) {
        if ns_window.is_null() {
            return;
        }
        let _pool = AutoreleasePool::new();
        // SAFETY: `ns_window` must be a live NSWindow on the main thread.
        unsafe {
            let appearance = match dark {
                Some(true) => msg1_id(
                    class(c"NSAppearance"),
                    sel(c"appearanceNamed:"),
                    NSAppearanceNameDarkAqua,
                ),
                Some(false) => msg1_id(
                    class(c"NSAppearance"),
                    sel(c"appearanceNamed:"),
                    NSAppearanceNameAqua,
                ),
                None => NIL,
            };
            msg1_void_id(ns_window, sel(c"setAppearance:"), appearance);
        }
    }

    /// Sets the window alpha value clamped to `0.0..=1.0`.
    #[allow(clippy::not_unsafe_ptr_arg_deref)]
    pub fn set_window_alpha(ns_window: *mut c_void, alpha: f64) {
        if ns_window.is_null() || !alpha.is_finite() {
            return;
        }
        let _pool = AutoreleasePool::new();
        // SAFETY: `ns_window` must be a live NSWindow on the main thread.
        unsafe {
            msg1_void_f64(ns_window, sel(c"setAlphaValue:"), alpha.clamp(0.0, 1.0));
        }
    }

    /// Orders the window out of the screen list.
    #[allow(clippy::not_unsafe_ptr_arg_deref)]
    pub fn order_out_window(ns_window: *mut c_void) {
        if ns_window.is_null() {
            return;
        }
        let _pool = AutoreleasePool::new();
        // SAFETY: `ns_window` must be a live NSWindow on the main thread.
        unsafe {
            msg1_void_id(ns_window, sel(c"orderOut:"), NIL);
        }
    }

    /// Sets alpha (if finite) and calls `makeKeyAndOrderFront:nil`.
    #[allow(clippy::not_unsafe_ptr_arg_deref)]
    pub fn order_front_window(ns_window: *mut c_void, alpha: f64) {
        if ns_window.is_null() {
            return;
        }
        let _pool = AutoreleasePool::new();
        // SAFETY: `ns_window` must be a live NSWindow on the main thread.
        unsafe {
            if alpha.is_finite() {
                msg1_void_f64(ns_window, sel(c"setAlphaValue:"), alpha.clamp(0.0, 1.0));
            }
            msg1_void_id(ns_window, sel(c"makeKeyAndOrderFront:"), NIL);
        }
    }

    /// Orders the window front without making it key.
    #[allow(clippy::not_unsafe_ptr_arg_deref)]
    pub fn order_front_regardless(ns_window: *mut c_void) {
        if ns_window.is_null() {
            return;
        }
        let _pool = AutoreleasePool::new();
        // SAFETY: `ns_window` must be a live NSWindow on the main thread.
        unsafe {
            msg0_void(ns_window, sel(c"orderFrontRegardless"));
        }
    }

    struct FsEventsState {
        on_events: Box<dyn Fn(Vec<PathBuf>, bool) + Send>,
    }

    unsafe extern "C" fn fsevents_drained(_ctx: *mut c_void) {}

    unsafe extern "C" fn fsevents_callback(
        _stream: *const c_void,
        info: *mut c_void,
        num_events: usize,
        raw_paths: *mut c_void,
        flags: *const u32,
        _event_ids: *const u64,
    ) {
        if info.is_null() {
            return;
        }
        let _ = catch_unwind(AssertUnwindSafe(|| {
            // SAFETY: `info` stays alive until after `dispatch_sync_f` drains this queue in Drop.
            unsafe {
                let state = &*(info.cast::<FsEventsState>());
                let mut rescan = false;
                let mut paths = Vec::with_capacity(num_events);
                if num_events > 0 && !raw_paths.is_null() && !flags.is_null() {
                    let c_paths = raw_paths.cast::<*const c_char>();
                    for i in 0..num_events {
                        if (*flags.add(i) & FS_RESCAN_FLAGS) != 0 {
                            rescan = true;
                        }
                        let c_ptr = *c_paths.add(i);
                        if !c_ptr.is_null() {
                            let bytes = CStr::from_ptr(c_ptr).to_bytes();
                            paths.push(PathBuf::from(OsStr::from_bytes(bytes)));
                        }
                    }
                }
                (state.on_events)(paths, rescan);
            }
        }));
    }

    /// FSEvents stream delivered on a private serial GCD queue.
    pub struct FsEventsStream {
        stream: *mut c_void,
        queue: *mut c_void,
        state: *mut FsEventsState,
    }

    // SAFETY: `stream` and `queue` are only touched in `Drop` via `&mut self`, and `state` is
    // accessed exclusively on the serial GCD queue until `Drop` stops/invalidates/drains it.
    unsafe impl Send for FsEventsStream {}

    impl FsEventsStream {
        pub fn start(
            root: &Path,
            latency_s: f64,
            on_events: Box<dyn Fn(Vec<PathBuf>, bool) + Send>,
        ) -> Option<FsEventsStream> {
            let root_bytes = root.as_os_str().as_bytes();
            if root_bytes.is_empty() {
                return None;
            }
            let latency = if latency_s.is_finite() {
                latency_s.max(0.0)
            } else {
                0.0
            };
            // SAFETY: creates a private serial GCD queue and FSEvents stream with owned CF args.
            unsafe {
                let queue = dispatch_queue_create(
                    c"com.nanospot.coffee.file-index".as_ptr(),
                    ptr::null_mut(),
                );
                if queue.is_null() {
                    return None;
                }
                let root_len = match isize::try_from(root_bytes.len()) {
                    Ok(n) => n,
                    Err(_) => {
                        dispatch_release(queue);
                        return None;
                    }
                };
                let Some(cf_path) = CfRef::new(CFStringCreateWithBytes(
                    ptr::null_mut(),
                    root_bytes.as_ptr(),
                    root_len,
                    CF_STRING_ENCODING_UTF8,
                    0,
                )) else {
                    dispatch_release(queue);
                    return None;
                };
                let values = [cf_path.as_ptr() as *const c_void];
                let Some(cf_array) = CfRef::new(CFArrayCreate(
                    ptr::null_mut(),
                    values.as_ptr(),
                    1,
                    &raw const kCFTypeArrayCallBacks,
                )) else {
                    dispatch_release(queue);
                    return None;
                };
                let state = Box::into_raw(Box::new(FsEventsState { on_events }));
                let context = FSEventStreamContext {
                    version: 0,
                    info: state.cast::<c_void>(),
                    retain: ptr::null(),
                    release: ptr::null(),
                    copy_description: ptr::null(),
                };
                let stream = FSEventStreamCreate(
                    ptr::null_mut(),
                    fsevents_callback,
                    &context,
                    cf_array.as_ptr(),
                    FS_EVENT_ID_SINCE_NOW,
                    latency,
                    FS_CREATE_FLAGS,
                );
                if stream.is_null() {
                    drop(Box::from_raw(state));
                    dispatch_release(queue);
                    return None;
                }
                FSEventStreamSetDispatchQueue(stream, queue);
                if FSEventStreamStart(stream) == 0 {
                    FSEventStreamInvalidate(stream);
                    FSEventStreamRelease(stream);
                    dispatch_sync_f(queue, ptr::null_mut(), fsevents_drained);
                    dispatch_release(queue);
                    drop(Box::from_raw(state));
                    return None;
                }
                Some(FsEventsStream {
                    stream,
                    queue,
                    state,
                })
            }
        }
    }

    impl Drop for FsEventsStream {
        fn drop(&mut self) {
            // SAFETY: stops, invalidates, releases the stream, and drains the serial queue before
            // freeing `self.state` so no callback can run after Drop.
            unsafe {
                FSEventStreamStop(self.stream);
                FSEventStreamInvalidate(self.stream);
                FSEventStreamRelease(self.stream);
                dispatch_sync_f(self.queue, ptr::null_mut(), fsevents_drained);
                dispatch_release(self.queue);
                drop(Box::from_raw(self.state));
            }
        }
    }

    static PREVIEW_URL: AtomicPtr<c_void> = AtomicPtr::new(NIL);

    unsafe extern "C" fn preview_count(_this: Id, _sel: Sel, _panel: Id) -> isize {
        isize::from(!PREVIEW_URL.load(Ordering::Acquire).is_null())
    }

    unsafe extern "C" fn preview_item(_this: Id, _sel: Sel, _panel: Id, _index: isize) -> Id {
        PREVIEW_URL.load(Ordering::Acquire)
    }

    unsafe fn preview_source_instance() -> Id {
        static INSTANCE: OnceLock<usize> = OnceLock::new();
        *INSTANCE.get_or_init(|| {
            // SAFETY: registers a singleton NSObject data source class for QLPreviewPanel.
            unsafe {
                let mut cls = class(PREVIEW_SOURCE_CLASS);
                if cls.is_null() {
                    let super_cls = class(c"NSObject");
                    cls = objc_allocateClassPair(super_cls, PREVIEW_SOURCE_CLASS.as_ptr(), 0);
                    if cls.is_null() {
                        return 0;
                    }
                    let _ = class_addMethod(
                        cls,
                        sel(c"numberOfPreviewItemsInPreviewPanel:"),
                        preview_count as *const c_void,
                        c"q@:@".as_ptr(),
                    );
                    let _ = class_addMethod(
                        cls,
                        sel(c"previewPanel:previewItemAtIndex:"),
                        preview_item as *const c_void,
                        c"@@:@q".as_ptr(),
                    );
                    objc_registerClassPair(cls);
                }
                msg0_id(cls, sel(c"new")) as usize
            }
        }) as Id
    }

    pub fn is_quick_look_visible() -> bool {
        let _pool = AutoreleasePool::new();
        // SAFETY: QLPreviewPanel singleton query on the main thread.
        unsafe {
            let cls = class(c"QLPreviewPanel");
            if cls.is_null() || !msg0_bool(cls, sel(c"sharedPreviewPanelExists")) {
                return false;
            }
            let panel = msg0_id(cls, sel(c"sharedPreviewPanel"));
            !panel.is_null() && msg0_bool(panel, sel(c"isVisible"))
        }
    }

    pub fn close_quick_look() {
        let _pool = AutoreleasePool::new();
        // SAFETY: QLPreviewPanel singleton close on the main thread.
        unsafe {
            let cls = class(c"QLPreviewPanel");
            if cls.is_null() || !msg0_bool(cls, sel(c"sharedPreviewPanelExists")) {
                return;
            }
            let panel = msg0_id(cls, sel(c"sharedPreviewPanel"));
            if !panel.is_null() && msg0_bool(panel, sel(c"isVisible")) {
                msg1_void_id(panel, sel(c"orderOut:"), NIL);
            }
        }
    }

    pub fn toggle_quick_look(path: &Path) -> bool {
        let _pool = AutoreleasePool::new();
        // SAFETY: QLPreviewPanel singleton management on the main thread.
        unsafe {
            let cls = class(c"QLPreviewPanel");
            if cls.is_null() {
                return false;
            }
            let panel = msg0_id(cls, sel(c"sharedPreviewPanel"));
            if panel.is_null() {
                return false;
            }
            if msg0_bool(panel, sel(c"isVisible")) {
                msg1_void_id(panel, sel(c"orderOut:"), NIL);
                return false;
            }
            let url = file_url(path);
            if url.is_null() {
                return false;
            }
            let retained = objc_retain(url);
            let old = PREVIEW_URL.swap(retained, Ordering::AcqRel);
            if !old.is_null() {
                objc_release(old);
            }
            let source = preview_source_instance();
            if source.is_null() {
                return false;
            }
            msg1_void_id(panel, sel(c"setDataSource:"), source);
            msg0_void(panel, sel(c"reloadData"));
            msg1_void_id(panel, sel(c"makeKeyAndOrderFront:"), NIL);
            true
        }
    }

    pub fn full_disk_access_granted() -> bool {
        std::fs::File::open(FULL_DISK_ACCESS_PROBE).is_ok()
    }

    pub fn open_full_disk_access_settings() -> bool {
        let _pool = AutoreleasePool::new();
        const URLS: [&str; 2] = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles",
        ];
        // SAFETY: NSWorkspace openURL calls inside an active autorelease pool.
        unsafe {
            for raw in URLS {
                let url = msg1_id(class(c"NSURL"), sel(c"URLWithString:"), ns_string(raw));
                if !url.is_null() && msg1_bool_id(workspace(), sel(c"openURL:"), url) {
                    return true;
                }
            }
        }
        false
    }

    unsafe fn dict_f64(dict: Id, key: &str) -> f64 {
        // SAFETY: NSDictionary lookup and NSNumber doubleValue.
        unsafe {
            let val = msg1_id(dict, sel(c"objectForKey:"), ns_string(key));
            if val.is_null() {
                -1.0
            } else {
                msg0_f64(val, sel(c"doubleValue"))
            }
        }
    }

    pub fn system_settings_window_frame() -> Option<ScreenRect> {
        let _pool = AutoreleasePool::new();
        // SAFETY: CGWindowListCopyWindowInfo returns a +1 owned CFArray wrapped in CfRef.
        unsafe {
            let list = CfRef::new(CGWindowListCopyWindowInfo(
                CG_WINDOW_LIST_OPT_ON_SCREEN_NO_DESKTOP,
                0,
            ))?;
            let count = msg0_usize(list.as_ptr(), sel(c"count")).min(512);
            for i in 0..count {
                let info = msg1_id_usize(list.as_ptr(), sel(c"objectAtIndex:"), i);
                if dict_f64(info, "kCGWindowLayer") != 0.0
                    || dict_f64(info, "kCGWindowAlpha") <= 0.5
                {
                    continue;
                }
                let owner = string_from_ns(msg1_id(
                    info,
                    sel(c"objectForKey:"),
                    ns_string("kCGWindowOwnerName"),
                ));
                if !owner.contains("System Settings") && !owner.contains("System Preferences") {
                    continue;
                }
                let bounds = msg1_id(info, sel(c"objectForKey:"), ns_string("kCGWindowBounds"));
                if bounds.is_null() {
                    continue;
                }
                let mut q = CGRect::default();
                if !CGRectMakeWithDictionaryRepresentation(bounds, &mut q)
                    || q.size.width <= 100.0
                    || q.size.height <= 100.0
                {
                    continue;
                }
                // `kCGWindowBounds` is already in Quartz top-left coordinates matching Coffee.
                return Some(ScreenRect {
                    x: q.origin.x as f32,
                    y: q.origin.y as f32,
                    w: q.size.width as f32,
                    h: q.size.height as f32,
                });
            }
            None
        }
    }

    unsafe fn drag_path_slot(obj: Id) -> *mut *mut c_void {
        // SAFETY: looks up the pointer ivar on `NanospotCoffeeFileDragSource`.
        unsafe {
            let cls = class(DRAG_VIEW_CLASS);
            let ivar = class_getInstanceVariable(cls, DRAG_PATH_IVAR.as_ptr());
            if ivar.is_null() {
                return ptr::null_mut();
            }
            let offset = ivar_getOffset(ivar);
            obj.cast::<u8>().offset(offset).cast::<*mut c_void>()
        }
    }

    unsafe extern "C" fn drag_dealloc(this: Id, _sel: Sel) {
        // SAFETY: frees the owned `Box<PathBuf>` stored in the ivar before chaining `[super dealloc]`.
        unsafe {
            let slot = drag_path_slot(this);
            if !slot.is_null() {
                let raw = *slot;
                if !raw.is_null() {
                    *slot = ptr::null_mut();
                    drop(Box::from_raw(raw.cast::<PathBuf>()));
                }
            }
            let sup = ObjcSuper {
                receiver: this,
                super_class: class(c"NSView"),
            };
            msg_super0_void(&sup, sel(c"dealloc"));
        }
    }

    unsafe extern "C" fn drag_mouse_down(_this: Id, _sel: Sel, _event: Id) {}

    unsafe extern "C" fn drag_accepts_first_mouse(_this: Id, _sel: Sel, _event: Id) -> bool {
        true
    }

    unsafe extern "C" fn drag_can_move_window(_this: Id, _sel: Sel) -> bool {
        false
    }

    unsafe extern "C" fn drag_source_mask(
        _this: Id,
        _sel: Sel,
        _session: Id,
        _context: isize,
    ) -> usize {
        NS_DRAG_OPERATION_COPY
    }

    unsafe extern "C" fn drag_reset_cursor_rects(this: Id, _sel: Sel) {
        // SAFETY: AppKit cursor rect registration on a live NSView.
        unsafe {
            let bounds = msg0_rect(this, sel(c"bounds"));
            let cursor = msg0_id(class(c"NSCursor"), sel(c"openHandCursor"));
            let f: unsafe extern "C" fn(Id, Sel, CGRect, Id) =
                std::mem::transmute(objc_msgSend as *const ());
            f(this, sel(c"addCursorRect:cursor:"), bounds, cursor);
        }
    }

    unsafe extern "C" fn drag_mouse_dragged(this: Id, _sel: Sel, event: Id) {
        let _pool = AutoreleasePool::new();
        // SAFETY: starts an AppKit file-URL dragging session from the stored `PathBuf`.
        unsafe {
            let slot = drag_path_slot(this);
            if slot.is_null() {
                return;
            }
            let raw = *slot;
            if raw.is_null() {
                return;
            }
            let path = &*(raw.cast::<PathBuf>());
            let url = file_url(path);
            if url.is_null() {
                return;
            }
            let icon = msg1_id(workspace(), sel(c"iconForFile:"), ns_path_string(path));
            if !icon.is_null() {
                msg1_void_size(
                    icon,
                    sel(c"setSize:"),
                    CGSize {
                        width: 32.0,
                        height: 32.0,
                    },
                );
            }
            let alloc = msg0_id(class(c"NSDraggingItem"), sel(c"alloc"));
            let Some(item) = ObjcOwned::new(msg1_id(alloc, sel(c"initWithPasteboardWriter:"), url))
            else {
                return;
            };
            let loc = msg0_point(event, sel(c"locationInWindow"));
            let convert_fn: unsafe extern "C" fn(Id, Sel, CGPoint, Id) -> CGPoint =
                std::mem::transmute(objc_msgSend as *const ());
            let at = convert_fn(this, sel(c"convertPoint:fromView:"), loc, NIL);
            let frame = CGRect {
                origin: CGPoint {
                    x: at.x - 16.0,
                    y: at.y - 16.0,
                },
                size: CGSize {
                    width: 32.0,
                    height: 32.0,
                },
            };
            let set_frame_fn: unsafe extern "C" fn(Id, Sel, CGRect, Id) =
                std::mem::transmute(objc_msgSend as *const ());
            set_frame_fn(
                item.as_id(),
                sel(c"setDraggingFrame:contents:"),
                frame,
                icon,
            );
            let items = msg1_id(class(c"NSArray"), sel(c"arrayWithObject:"), item.as_id());
            let begin_fn: unsafe extern "C" fn(Id, Sel, Id, Id, Id) -> Id =
                std::mem::transmute(objc_msgSend as *const ());
            let _ = begin_fn(
                this,
                sel(c"beginDraggingSessionWithItems:event:source:"),
                items,
                event,
                this,
            );
        }
    }

    unsafe fn drag_view_class() -> Id {
        static CLASS: OnceLock<usize> = OnceLock::new();
        *CLASS.get_or_init(|| {
            // SAFETY: registers `NanospotCoffeeFileDragSource` subclass of `NSView` once.
            unsafe {
                let existing = class(DRAG_VIEW_CLASS);
                if !existing.is_null() {
                    return existing as usize;
                }
                let super_cls = class(c"NSView");
                if super_cls.is_null() {
                    return 0;
                }
                let cls = objc_allocateClassPair(super_cls, DRAG_VIEW_CLASS.as_ptr(), 0);
                if cls.is_null() {
                    return 0;
                }
                let align_shift = std::mem::align_of::<*mut c_void>().trailing_zeros() as u8;
                let _ = class_addIvar(
                    cls,
                    DRAG_PATH_IVAR.as_ptr(),
                    std::mem::size_of::<*mut c_void>(),
                    align_shift,
                    c"^v".as_ptr(),
                );
                let methods: [(&CStr, *const c_void, &CStr); 7] = [
                    (c"dealloc", drag_dealloc as *const c_void, c"v@:"),
                    (c"mouseDown:", drag_mouse_down as *const c_void, c"v@:@"),
                    (
                        c"mouseDragged:",
                        drag_mouse_dragged as *const c_void,
                        c"v@:@",
                    ),
                    (
                        c"acceptsFirstMouse:",
                        drag_accepts_first_mouse as *const c_void,
                        c"B@:@",
                    ),
                    (
                        c"mouseDownCanMoveWindow",
                        drag_can_move_window as *const c_void,
                        c"B@:",
                    ),
                    (
                        c"resetCursorRects",
                        drag_reset_cursor_rects as *const c_void,
                        c"v@:",
                    ),
                    (
                        c"draggingSession:sourceOperationMaskForDraggingContext:",
                        drag_source_mask as *const c_void,
                        c"Q@:@q",
                    ),
                ];
                for (name, imp, types) in methods {
                    let _ = class_addMethod(cls, sel(name), imp, types.as_ptr());
                }
                objc_registerClassPair(cls);
                cls as usize
            }
        }) as Id
    }

    /// Creates a retained (+1) `NSView` subclass ready for `coffee::native::view`.
    ///
    /// Coffee retains the view while mounted and releases it on unmount; the caller
    /// owns the returned +1 reference and should release it when finished.
    pub fn create_file_drag_view(bundle_path: &Path) -> *mut c_void {
        let _pool = AutoreleasePool::new();
        // SAFETY: allocates and initializes a retained +1 `NanospotCoffeeFileDragSource`.
        unsafe {
            let cls = drag_view_class();
            if cls.is_null() {
                return ptr::null_mut();
            }
            let alloc = msg0_id(cls, sel(c"alloc"));
            let view = msg1_id_rect(alloc, sel(c"initWithFrame:"), CGRect::default());
            if view.is_null() {
                return ptr::null_mut();
            }
            let slot = drag_path_slot(view);
            if !slot.is_null() {
                let boxed = Box::into_raw(Box::new(bundle_path.to_path_buf())).cast::<c_void>();
                *slot = boxed;
            }
            view
        }
    }

    pub fn main_bundle_path() -> Option<PathBuf> {
        let _pool = AutoreleasePool::new();
        // SAFETY: NSBundle mainBundle query inside an active autorelease pool.
        unsafe {
            let bundle = msg0_id(class(c"NSBundle"), sel(c"mainBundle"));
            if bundle.is_null() {
                return None;
            }
            let s = string_from_ns(msg0_id(bundle, sel(c"bundlePath")));
            (!s.is_empty()).then(|| PathBuf::from(s))
        }
    }

    pub fn defaults_get_string(key: &str) -> Option<String> {
        let _pool = AutoreleasePool::new();
        // SAFETY: NSUserDefaults query inside an active autorelease pool.
        unsafe {
            let defaults = msg0_id(class(c"NSUserDefaults"), sel(c"standardUserDefaults"));
            if defaults.is_null() {
                return None;
            }
            let val = msg1_id(defaults, sel(c"stringForKey:"), ns_string(key));
            if val.is_null() {
                return None;
            }
            Some(string_from_ns(val))
        }
    }

    pub fn defaults_set_string(key: &str, val: &str) {
        let _pool = AutoreleasePool::new();
        // SAFETY: NSUserDefaults write inside an active autorelease pool.
        unsafe {
            let defaults = msg0_id(class(c"NSUserDefaults"), sel(c"standardUserDefaults"));
            if defaults.is_null() {
                return;
            }
            msg2_void_id(
                defaults,
                sel(c"setObject:forKey:"),
                ns_string(val),
                ns_string(key),
            );
        }
    }

    pub fn defaults_get_f64(key: &str) -> Option<f64> {
        let _pool = AutoreleasePool::new();
        // SAFETY: NSUserDefaults query inside an active autorelease pool.
        unsafe {
            let defaults = msg0_id(class(c"NSUserDefaults"), sel(c"standardUserDefaults"));
            if defaults.is_null() {
                return None;
            }
            let ns_key = ns_string(key);
            if msg1_id(defaults, sel(c"objectForKey:"), ns_key).is_null() {
                return None;
            }
            let raw = msg1_f64_id(defaults, sel(c"doubleForKey:"), ns_key);
            raw.is_finite().then_some(raw)
        }
    }

    pub fn open_login_items_settings() {
        let _pool = AutoreleasePool::new();
        // SAFETY: SMAppService class lookup (macOS 13+) inside an active autorelease pool.
        unsafe {
            let cls = class(c"SMAppService");
            if !cls.is_null() {
                msg0_void(cls, sel(c"openSystemSettingsLoginItems"));
            }
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod imp {
    use super::{FrontApp, ScreenRect};
    use std::ffi::c_void;
    use std::path::{Path, PathBuf};

    pub struct HotKeyHandle {
        _priv: (),
    }

    impl HotKeyHandle {
        pub fn register(on_hotkey: impl Fn(u32) + Send + 'static) -> Option<HotKeyHandle> {
            let _ = on_hotkey;
            None
        }
    }

    pub struct FsEventsStream {
        _priv: (),
    }

    impl FsEventsStream {
        pub fn start(
            root: &Path,
            latency_s: f64,
            on_events: Box<dyn Fn(Vec<PathBuf>, bool) + Send>,
        ) -> Option<FsEventsStream> {
            let _ = (root, latency_s, on_events);
            None
        }
    }

    pub fn set_thread_qos(qos: u32) {
        let _ = qos;
    }

    pub fn malloc_pressure_relief() {}

    pub fn sha256(bytes: &[u8]) -> [u8; 32] {
        let _ = bytes;
        [0u8; 32]
    }

    pub fn icon_bgra(path: &Path, px: u32) -> Option<(u32, u32, Vec<u8>)> {
        let _ = (path, px);
        None
    }

    pub fn image_dimensions_and_thumbnail_png(
        bytes: &[u8],
        max_px: u32,
    ) -> Option<(u32, u32, Vec<u8>)> {
        let _ = (bytes, max_px);
        None
    }

    pub fn tiff_to_png(tiff: &[u8]) -> Option<Vec<u8>> {
        let _ = tiff;
        None
    }

    pub fn image_to_png(bytes: &[u8]) -> Option<Vec<u8>> {
        let _ = bytes;
        None
    }

    pub fn compress_opaque_png_to_avif(png: &[u8]) -> Option<Vec<u8>> {
        let _ = png;
        None
    }

    pub fn relative_date(epoch_secs: i64) -> String {
        let _ = epoch_secs;
        String::new()
    }

    pub fn detailed_date(epoch_secs: f64) -> String {
        let _ = epoch_secs;
        String::new()
    }

    pub fn open_target(target: &str) {
        let _ = target;
    }

    pub fn reveal_in_finder(path: &Path) {
        let _ = path;
    }

    pub fn frontmost_app() -> Option<FrontApp> {
        None
    }

    pub fn own_pid() -> i32 {
        std::process::id() as i32
    }

    pub fn activate_pid(pid: i32) -> bool {
        let _ = pid;
        false
    }

    pub fn is_pid_active(pid: i32) -> bool {
        let _ = pid;
        false
    }

    pub fn is_accessibility_trusted(prompt: bool) -> bool {
        let _ = prompt;
        false
    }

    pub fn is_secure_event_input_enabled() -> bool {
        false
    }

    pub fn post_cmd_v() -> bool {
        false
    }

    pub fn copy_target_to_pasteboard(target: &str) {
        let _ = target;
    }

    pub fn write_text_with_marker(text: &str) {
        let _ = text;
    }

    pub fn write_file_with_marker(path: &Path) {
        let _ = path;
    }

    pub fn write_png_with_marker(png: &[u8]) {
        let _ = png;
    }

    pub fn pasteboard_change_count() -> isize {
        0
    }

    pub fn pasteboard_types() -> Vec<String> {
        Vec::new()
    }

    pub fn pasteboard_files(max_count: usize) -> Vec<PathBuf> {
        let _ = max_count;
        Vec::new()
    }

    pub fn pasteboard_image_bytes(max_bytes: usize) -> Option<(Vec<u8>, bool)> {
        let _ = max_bytes;
        None
    }

    pub fn pasteboard_text(max_bytes: usize) -> Option<String> {
        let _ = max_bytes;
        None
    }

    pub fn pointer_screen_visible_frame() -> ScreenRect {
        ScreenRect {
            x: 0.0,
            y: 0.0,
            w: 1440.0,
            h: 900.0,
        }
    }

    pub fn has_glass_effect_view() -> bool {
        false
    }

    pub fn reduce_transparency() -> bool {
        false
    }

    pub fn configure_panel_window(
        ns_window: *mut c_void,
        level: isize,
        corner_radius: f64,
        clear_glass: bool,
    ) {
        let _ = (ns_window, level, corner_radius, clear_glass);
    }

    pub fn set_window_appearance(ns_window: *mut c_void, dark: Option<bool>) {
        let _ = (ns_window, dark);
    }

    pub fn set_window_alpha(ns_window: *mut c_void, alpha: f64) {
        let _ = (ns_window, alpha);
    }

    pub fn order_out_window(ns_window: *mut c_void) {
        let _ = ns_window;
    }

    pub fn order_front_window(ns_window: *mut c_void, alpha: f64) {
        let _ = (ns_window, alpha);
    }

    pub fn order_front_regardless(ns_window: *mut c_void) {
        let _ = ns_window;
    }

    pub fn toggle_quick_look(path: &Path) -> bool {
        let _ = path;
        false
    }

    pub fn is_quick_look_visible() -> bool {
        false
    }

    pub fn close_quick_look() {}

    pub fn full_disk_access_granted() -> bool {
        false
    }

    pub fn open_full_disk_access_settings() -> bool {
        false
    }

    pub fn system_settings_window_frame() -> Option<ScreenRect> {
        None
    }

    pub fn create_file_drag_view(bundle_path: &Path) -> *mut c_void {
        let _ = bundle_path;
        std::ptr::null_mut()
    }

    pub fn main_bundle_path() -> Option<PathBuf> {
        None
    }

    pub fn defaults_get_string(key: &str) -> Option<String> {
        let _ = key;
        None
    }

    pub fn defaults_set_string(key: &str, val: &str) {
        let _ = (key, val);
    }

    pub fn defaults_get_f64(key: &str) -> Option<f64> {
        let _ = key;
        None
    }

    pub fn open_login_items_settings() {}
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hex_sha256_formats_lowercase_64_chars() {
        assert_eq!(hex_sha256(&[0u8; 32]), "0".repeat(64));
        let mut digest = [0u8; 32];
        digest[0] = 0x0a;
        digest[1] = 0xbc;
        digest[31] = 0xff;
        let hex = hex_sha256(&digest);
        assert_eq!(hex.len(), 64);
        assert!(hex.starts_with("0abc"));
        assert!(hex.ends_with("ff"));
    }

    #[test]
    fn source_name_matches_system_zig_rules() {
        assert_eq!(source_name("", "Ignored"), "Clipboard");
        assert_eq!(
            source_name("com.apple.screencaptureui", "Screen Capture"),
            "Screenshot"
        );
        assert_eq!(source_name("com.apple.finder", "Finder App"), "Finder");
        assert_eq!(source_name("com.apple.Safari", "Safari"), "Safari");
        assert_eq!(source_name("com.example.Notes", ""), "Notes");
        assert_eq!(source_name("standalone", ""), "standalone");
    }

    #[test]
    fn pure_helpers_handle_edge_cases() {
        assert!(is_png(b"\x89PNG\r\n\x1a\nrest"));
        assert!(!is_png(b"not png"));
        assert!(!is_png(b"\x89PNG"));

        assert!(is_web_url("https://example.com"));
        assert!(is_web_url("http://example.com"));
        assert!(!is_web_url("file:///tmp/a"));
        assert!(!is_web_url("/tmp/a"));

        assert!(all_pixels_opaque(&[1, 2, 3, 255, 4, 5, 6, 255]));
        assert!(!all_pixels_opaque(&[1, 2, 3, 254]));
        assert!(!all_pixels_opaque(&[]));
        assert!(!all_pixels_opaque(&[255, 255, 255]));
    }
}

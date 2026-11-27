//! Thin Rust staticlib bridge connecting PDFCraft's upstream engine and egui UI
//! to an iOS/iPadOS Swift/UIKit + Metal host.
//!
//! Kept isolated in `bridge/` with its own `[workspace]` so upstream crates remain untouched.

#![allow(clippy::missing_safety_doc)]
#![allow(dead_code)]

use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Once};
use std::time::{Duration, Instant};

use craft::host::{FileError, Files, Host, PickId, PickKind, PickRequest, Picked, Wake, WriteIntent};
use craft::platform::clipboard::{Clipboard, ClipboardError, EventClipboard, Flavor, TEXT};
use craft::platform::open::{FileIntake, IntakeSender};
use pdfcraft_ui_egui::comments::CommentTool;
use pdfcraft_ui_egui::{APP_INFO, AppServices, PdfCraftApp, QuickTool};

// ---------------------------------------------------------------------------------------------
// Callbacks into Swift (must match bridge/include/pdfcraft_ios.h)
// ---------------------------------------------------------------------------------------------

#[repr(C)]
#[derive(Clone, Copy)]
pub struct PdfCraftCallbacks {
    pub user: *mut c_void,
    pub open_files: Option<unsafe extern "C" fn(*mut c_void, c_int, c_int)>,
    pub save_file: Option<unsafe extern "C" fn(*mut c_void, *const c_char, *const u8, usize, c_int)>,
    pub write_file: Option<unsafe extern "C" fn(*mut c_void, *const c_char, *const u8, usize) -> c_int>,
    pub open_url: Option<unsafe extern "C" fn(*mut c_void, *const c_char)>,
    pub copy_text: Option<unsafe extern "C" fn(*mut c_void, *const c_char)>,
    pub print_pdf: Option<unsafe extern "C" fn(*mut c_void, *const u8, usize)>,
}

unsafe impl Send for PdfCraftCallbacks {}
unsafe impl Sync for PdfCraftCallbacks {}

// ---------------------------------------------------------------------------------------------
// Paths, logging, FFI utilities
// ---------------------------------------------------------------------------------------------

fn home_dir() -> Option<PathBuf> {
    std::env::var_os("HOME").map(PathBuf::from)
}

fn documents_dir() -> Option<PathBuf> {
    home_dir().map(|h| h.join("Documents"))
}

fn recents_dir() -> Option<PathBuf> {
    documents_dir().map(|d| d.join("Recents"))
}

fn system_fonts_dir() -> Option<PathBuf> {
    home_dir().map(|h| h.join("Library/Caches/SystemFonts"))
}

fn user_fonts_dir() -> Option<PathBuf> {
    documents_dir().map(|d| d.join("Fonts"))
}

fn configure_font_catalog(rescan: bool) {
    let mut dirs = Vec::new();
    if let Some(d) = system_fonts_dir() {
        let _ = std::fs::create_dir_all(&d);
        dirs.push(d);
    }
    if let Some(d) = user_fonts_dir() {
        let _ = std::fs::create_dir_all(&d);
        dirs.push(d);
    }
    let catalog = craft::font_catalog::Catalog::global();
    catalog.set_app_dirs(dirs);
    if rescan {
        let _ = catalog.rescan();
    } else {
        catalog.scan_in_background();
    }
}

fn export_staging_dir() -> PathBuf {
    std::env::temp_dir().join("pdfcraft-ios-export")
}

fn append_log(msg: &str) {
    use std::io::Write;
    let Some(dir) = documents_dir() else {
        return;
    };
    if let Ok(mut file) = std::fs::OpenOptions::new().create(true).append(true).open(dir.join("PDFCraft-log.txt")) {
        let _ = writeln!(file, "[rust] {msg}");
    }
}

struct FileLogger;

impl log::Log for FileLogger {
    fn enabled(&self, meta: &log::Metadata) -> bool {
        let target = meta.target();
        if target.starts_with("pdfcraft") || target.starts_with("craft") {
            meta.level() <= log::Level::Info
        } else {
            meta.level() <= log::Level::Warn
        }
    }

    fn log(&self, record: &log::Record) {
        if self.enabled(record.metadata()) {
            append_log(&format!("{} {}: {}", record.level(), record.target(), record.args()));
        }
    }

    fn flush(&self) {}
}

static LOGGER: FileLogger = FileLogger;

fn guard<R>(default: R, f: impl FnOnce() -> R) -> R {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(default)
}

fn cstring(s: &str) -> CString {
    CString::new(s.replace('\0', "")).unwrap_or_default()
}

unsafe fn str_from_c(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    Some(unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned())
}

unsafe fn bytes_from(data: *const u8, len: usize) -> Vec<u8> {
    if data.is_null() || len == 0 { Vec::new() } else { unsafe { std::slice::from_raw_parts(data, len) }.to_vec() }
}

// ---------------------------------------------------------------------------------------------
// Keyboard / modifier mapping
// ---------------------------------------------------------------------------------------------

fn to_mods(m: u32) -> egui::Modifiers {
    let cmd = m & 8 != 0;
    egui::Modifiers { alt: m & 4 != 0, ctrl: m & 2 != 0, shift: m & 1 != 0, mac_cmd: cmd, command: cmd }
}

fn hid_to_key(hid: u32) -> Option<egui::Key> {
    use egui::Key;
    const LETTERS: [Key; 26] = [
        Key::A,
        Key::B,
        Key::C,
        Key::D,
        Key::E,
        Key::F,
        Key::G,
        Key::H,
        Key::I,
        Key::J,
        Key::K,
        Key::L,
        Key::M,
        Key::N,
        Key::O,
        Key::P,
        Key::Q,
        Key::R,
        Key::S,
        Key::T,
        Key::U,
        Key::V,
        Key::W,
        Key::X,
        Key::Y,
        Key::Z,
    ];
    const DIGITS: [Key; 9] = [Key::Num1, Key::Num2, Key::Num3, Key::Num4, Key::Num5, Key::Num6, Key::Num7, Key::Num8, Key::Num9];
    const FKEYS: [Key; 12] = [Key::F1, Key::F2, Key::F3, Key::F4, Key::F5, Key::F6, Key::F7, Key::F8, Key::F9, Key::F10, Key::F11, Key::F12];
    match hid {
        0x04..=0x1D => Some(LETTERS[(hid - 0x04) as usize]),
        0x1E..=0x26 => Some(DIGITS[(hid - 0x1E) as usize]),
        0x27 => Some(Key::Num0),
        0x28 | 0x58 => Some(Key::Enter),
        0x29 => Some(Key::Escape),
        0x2A => Some(Key::Backspace),
        0x2B => Some(Key::Tab),
        0x2C => Some(Key::Space),
        0x2D => Some(Key::Minus),
        0x2E => Some(Key::Equals),
        0x2F => Some(Key::OpenBracket),
        0x30 => Some(Key::CloseBracket),
        0x31 => Some(Key::Backslash),
        0x33 => Some(Key::Semicolon),
        0x34 => Some(Key::Quote),
        0x35 => Some(Key::Backtick),
        0x36 => Some(Key::Comma),
        0x37 => Some(Key::Period),
        0x38 => Some(Key::Slash),
        0x3A..=0x45 => Some(FKEYS[(hid - 0x3A) as usize]),
        0x49 => Some(Key::Insert),
        0x4A => Some(Key::Home),
        0x4B => Some(Key::PageUp),
        0x4C => Some(Key::Delete),
        0x4D => Some(Key::End),
        0x4E => Some(Key::PageDown),
        0x4F => Some(Key::ArrowRight),
        0x50 => Some(Key::ArrowLeft),
        0x51 => Some(Key::ArrowDown),
        0x52 => Some(Key::ArrowUp),
        0x55 => Some(Key::Period),
        0x56 => Some(Key::Minus),
        0x57 => Some(Key::Plus),
        _ => None,
    }
}

// ---------------------------------------------------------------------------------------------
// iOS Files service implementing craft::host::Files
// ---------------------------------------------------------------------------------------------

#[derive(Default)]
struct DialogCollector {
    files: Vec<(String, Vec<u8>)>,
    paths: Vec<String>,
}

#[derive(Default)]
struct FilesState {
    next_id: u64,
    active_pick: Option<PickId>,
    collector: DialogCollector,
    forgotten: Vec<PickId>,
    answered: Vec<(PickId, Picked)>,
}

impl FilesState {
    fn issue(&mut self) -> PickId {
        self.next_id = self.next_id.wrapping_add(1);
        PickId(self.next_id)
    }

    fn finish(&mut self, id: PickId, picked: Picked) {
        if self.active_pick == Some(id) {
            self.active_pick = None;
        }
        if let Some(pos) = self.forgotten.iter().position(|f| *f == id) {
            self.forgotten.swap_remove(pos);
            return;
        }
        self.answered.push((id, picked));
    }
}

struct IosFiles {
    state: Mutex<FilesState>,
    wake: Wake,
    cb: PdfCraftCallbacks,
}

impl IosFiles {
    fn new(wake: Wake, cb: PdfCraftCallbacks) -> Self {
        Self { state: Mutex::new(FilesState::default()), wake, cb }
    }

    fn push_file(&self, name: String, bytes: Vec<u8>) {
        if let Some(dir) = recents_dir() {
            let _ = std::fs::create_dir_all(&dir);
            let safe_name = Path::new(&name).file_name().unwrap_or_else(|| std::ffi::OsStr::new("document.pdf"));
            let _ = std::fs::write(dir.join(safe_name), &bytes);
        }
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.collector.files.push((name, bytes));
    }

    fn push_path(&self, path: String) {
        if let Ok(bytes) = std::fs::read(&path)
            && let Some(dir) = recents_dir()
            && let Some(file_name) = Path::new(&path).file_name()
        {
            let _ = std::fs::create_dir_all(&dir);
            let _ = std::fs::write(dir.join(file_name), bytes);
        }
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.collector.paths.push(path);
    }

    fn end_dialog(&self, ok: bool) {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let collected = std::mem::take(&mut st.collector);
        let Some(id) = st.active_pick.take() else {
            return;
        };
        let picked = if !ok || (collected.files.is_empty() && collected.paths.is_empty()) {
            Picked::Cancelled
        } else if !collected.paths.is_empty() {
            Picked::Paths(collected.paths.into_iter().map(PathBuf::from).collect())
        } else {
            Picked::Contents(collected.files)
        };
        st.finish(id, picked);
        drop(st);
        self.wake.wake();
    }
}

fn looks_like_image_pick(request: &PickRequest) -> bool {
    request
        .filters
        .iter()
        .any(|f| f.extensions.iter().any(|e| matches!(e.as_str(), "png" | "jpg" | "jpeg" | "heic" | "webp" | "tif" | "tiff" | "gif" | "bmp")))
}

impl Files for IosFiles {
    fn pick(&self, request: PickRequest) -> PickId {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let id = st.issue();
        match request.kind {
            PickKind::Open | PickKind::OpenMany => {
                if st.active_pick.is_some() {
                    st.finish(id, Picked::Unavailable("Another file picker is already open".into()));
                    return id;
                }
                st.active_pick = Some(id);
                st.collector = DialogCollector::default();
                let multiple = matches!(request.kind, PickKind::OpenMany) as c_int;
                let allow_images = looks_like_image_pick(&request) as c_int;
                drop(st);
                if let Some(f) = self.cb.open_files {
                    unsafe { f(self.cb.user, multiple, allow_images) };
                } else {
                    self.end_dialog(false);
                }
                id
            }
            PickKind::Save => {
                // Stage export into our sandboxed export folder; `write()` hands the completed bytes
                // straight to Swift's UIDocumentPickerViewController(forExporting:).
                let dir = export_staging_dir();
                let _ = std::fs::create_dir_all(&dir);
                let base = request.file_name.as_deref().unwrap_or("Document.pdf");
                let safe = Path::new(base).file_name().and_then(|n| n.to_str()).unwrap_or("Document.pdf");
                let path = dir.join(safe);
                st.finish(id, Picked::Paths(vec![path]));
                drop(st);
                self.wake.wake();
                id
            }
            PickKind::Folder => {
                st.finish(id, Picked::Unavailable("Folder picking is not supported on iOS".into()));
                drop(st);
                self.wake.wake();
                id
            }
        }
    }

    fn take_answer(&self, id: PickId) -> Option<Picked> {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let pos = st.answered.iter().position(|(a, _)| *a == id)?;
        Some(st.answered.remove(pos).1)
    }

    fn forget(&self, id: PickId) {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.answered.retain(|(a, _)| *a != id);
        if st.active_pick == Some(id) && !st.forgotten.contains(&id) {
            st.forgotten.push(id);
        }
    }

    fn pick_pending(&self) -> bool {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).active_pick.is_some()
    }

    fn read(&self, path: &Path) -> Result<Vec<u8>, FileError> {
        match std::fs::read(path) {
            Ok(bytes) => Ok(bytes),
            Err(orig) => {
                if let Some(dir) = recents_dir()
                    && let Some(name) = path.file_name()
                    && let Ok(bytes) = std::fs::read(dir.join(name))
                {
                    return Ok(bytes);
                }
                Err(FileError::from(orig))
            }
        }
    }

    fn write(&self, path: &Path, bytes: &[u8], intent: WriteIntent) -> Result<bool, FileError> {
        if let Some(dir) = recents_dir()
            && let Some(name) = path.file_name()
        {
            let _ = std::fs::create_dir_all(&dir);
            let _ = std::fs::write(dir.join(name), bytes);
        }
        if path.starts_with(export_staging_dir()) {
            let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("Document.pdf");
            if let Some(f) = self.cb.save_file {
                let c_name = cstring(name);
                let save_as = matches!(intent, WriteIntent::SaveAs) as c_int;
                unsafe { f(self.cb.user, c_name.as_ptr(), bytes.as_ptr(), bytes.len(), save_as) };
            }
            return Ok(true);
        }
        if let Some(f) = self.cb.write_file {
            let c_path = cstring(&path.to_string_lossy());
            let ok = unsafe { f(self.cb.user, c_path.as_ptr(), bytes.as_ptr(), bytes.len()) };
            if ok != 0 {
                return Ok(false);
            }
        }
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let tmp = path.with_extension("pdfcraft.tmp");
        std::fs::write(&tmp, bytes).map_err(FileError::from)?;
        std::fs::rename(&tmp, path).map_err(FileError::from)?;
        Ok(false)
    }

    fn exists(&self, path: &Path) -> bool {
        if path.exists() {
            return true;
        }
        recents_dir().and_then(|dir| path.file_name().map(|name| dir.join(name).exists())).unwrap_or(false)
    }

    fn last_folder(&self, _purpose: &str) -> Option<PathBuf> {
        None
    }

    fn save(&self, request: PickRequest, bytes: Vec<u8>) -> PickId {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let id = st.issue();
        let name = request.file_name.as_deref().unwrap_or("Document.pdf");
        if let Some(f) = self.cb.save_file {
            let c_name = cstring(name);
            let save_as = request.save_as as c_int;
            unsafe { f(self.cb.user, c_name.as_ptr(), bytes.as_ptr(), bytes.len(), save_as) };
        }
        st.finish(id, Picked::Downloaded(name.to_string()));
        drop(st);
        self.wake.wake();
        id
    }

    fn can_pick(&self) -> bool {
        true
    }

    fn browser_saves(&self) -> bool {
        false
    }
}

// ---------------------------------------------------------------------------------------------
// Host state: wgpu Metal surface + egui + PdfCraftApp
// ---------------------------------------------------------------------------------------------

fn wake_at(deadline: &Arc<Mutex<Option<Instant>>>, at: Instant) {
    let mut d = deadline.lock().unwrap_or_else(|e| e.into_inner());
    if d.is_none_or(|cur| at < cur) {
        *d = Some(at);
    }
}

struct DummyStorage;

impl eframe::Storage for DummyStorage {
    fn get_string(&self, _key: &str) -> Option<String> {
        None
    }
    fn set_string(&mut self, _key: &str, _value: String) {}
    fn remove_string(&mut self, _key: &str) {}
    fn flush(&mut self) {}
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum GMode {
    Pending,
    Pointer,
    Scroll,
    Pan,
}

#[derive(Clone, Copy)]
struct Gesture {
    start: (f32, f32),
    last: (f32, f32),
    t0: Instant,
    since: Instant,
    mode: GMode,
    on_canvas: bool,
    consumed: bool,
    adaptive: bool,
    mods: egui::Modifiers,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum PenMode {
    Pending,
    CanvasStroke,
    Pointer,
    Scroll,
}

#[derive(Clone, Copy)]
struct PenGesture {
    start: (f32, f32),
    last: (f32, f32),
    mode: PenMode,
}

struct IosHost {
    app: PdfCraftApp,
    frame: eframe::Frame,
    ctx: egui::Context,
    rs: egui_wgpu::RenderState,
    surface: wgpu::Surface<'static>,
    config: wgpu::SurfaceConfiguration,
    needs_reconfigure: bool,
    scale: f32,
    events: Vec<egui::Event>,
    posts: Vec<(u8, egui::Event)>,
    modifiers: egui::Modifiers,
    cursor: egui::CursorIcon,
    gesture: Option<Gesture>,
    pen_gesture: Option<PenGesture>,
    finger_active: bool,
    pencil_down: bool,
    pencil_tilt: (f32, f32),
    pencil_roll: f32,
    prev_non_eraser_cmd: &'static str,
    dark: bool,
    focused: bool,
    start: Instant,
    deadline: Arc<Mutex<Option<Instant>>>,
    pass_nr: Arc<AtomicU64>,
    cb: PdfCraftCallbacks,
    files: Arc<IosFiles>,
    intake_sender: IntakeSender,
    wants_keyboard: bool,
}

impl IosHost {
    #[allow(unreachable_code)]
    fn new(layer: *mut c_void, width: u32, height: u32, scale: f32, cb: PdfCraftCallbacks) -> Result<Self, String> {
        if let Some(home) = home_dir() {
            let _ = std::fs::create_dir_all(home.join("Library/Application Support/PdfCraft"));
        }
        if let Some(docs) = documents_dir() {
            let _ = std::fs::create_dir_all(docs.join("Fonts"));
            let _ = std::fs::create_dir_all(docs.join("Recents"));
            let _ = std::fs::create_dir_all(docs.join("Recovery"));
        }

        let instance = wgpu::Instance::default();
        #[cfg(any(target_os = "ios", target_os = "macos"))]
        let surface: wgpu::Surface<'static> =
            unsafe { instance.create_surface_unsafe(wgpu::SurfaceTargetUnsafe::CoreAnimationLayer(layer)) }.map_err(|e| format!("surface: {e}"))?;
        #[cfg(not(any(target_os = "ios", target_os = "macos")))]
        let surface: wgpu::Surface<'static> = {
            let _ = (layer, width, height, scale, cb, &instance);
            return Err("CoreAnimationLayer is only available on Apple targets".into());
        };

        let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::HighPerformance,
            compatible_surface: Some(&surface),
            force_fallback_adapter: false,
            apply_limit_buckets: false,
        }))
        .map_err(|e| format!("adapter: {e}"))?;
        let info = adapter.get_info();
        append_log(&format!("gpu: {} ({:?})", info.name, info.backend));
        let limits = adapter.limits();
        let (device, queue) = pollster::block_on(adapter.request_device(&wgpu::DeviceDescriptor {
            label: Some("pdfcraft"),
            required_limits: limits,
            ..Default::default()
        }))
        .map_err(|e| format!("device: {e}"))?;

        let caps = surface.get_capabilities(&adapter);
        let format = egui_wgpu::preferred_framebuffer_format(&caps.formats).map_err(|e| format!("format: {e}"))?;
        let mut config =
            surface.get_default_config(&adapter, width.max(1), height.max(1)).ok_or_else(|| "this surface is not supported".to_string())?;
        config.format = format;
        config.view_formats = vec![format];
        config.present_mode = wgpu::PresentMode::AutoVsync;
        config.desired_maximum_frame_latency = 1;
        surface.configure(&device, &config);

        let renderer = egui_wgpu::Renderer::new(&device, format, egui_wgpu::RendererOptions::default());
        let rs = egui_wgpu::RenderState {
            adapter: adapter.clone(),
            available_adapters: Vec::new(),
            instance,
            device,
            queue,
            target_format: format,
            renderer: Arc::new(egui::mutex::RwLock::new(renderer)),
        };

        let ctx = egui::Context::default();
        ctx.set_os(egui::os::OperatingSystem::Mac);
        ctx.set_embed_viewports(true);

        let deadline: Arc<Mutex<Option<Instant>>> = Arc::new(Mutex::new(Some(Instant::now())));
        {
            let dl = deadline.clone();
            ctx.set_request_repaint_callback(move |info| {
                let now = Instant::now();
                let at = now.checked_add(info.delay).unwrap_or(now + Duration::from_secs(3600));
                wake_at(&dl, at);
            });
        }

        let settings = pdfcraft_ui_egui::settings::open();
        let lang = {
            use pdfcraft_ui_egui::i18n::{AUTO, Lang, normalize_pref};
            Lang::from_pref(settings.get().behavior.language.as_deref().and_then(normalize_pref).unwrap_or(AUTO))
        };

        {
            use craft::host::target::ShellInfo;
            use craft::ui::InstallSpec;
            use craft::window::system::SystemWindows;
            let system_ctx = ctx.clone();
            let system = craft::ui::runtime::env::SystemReader::start(move || system_ctx.request_repaint());
            let spec = InstallSpec::new(ShellInfo::default(), Arc::new(SystemWindows)).system(system).app_id("ai.storyteller.pdfcraft");
            craft::ui::shell::embed::install(&ctx, spec, &pdfcraft_ui_egui::fonts::ui_fonts(lang))
                .map(drop)
                .map_err(|e| format!("install runtime: {e}"))?;
        }

        let dl_wake = deadline.clone();
        let wake = Wake::new(move || wake_at(&dl_wake, Instant::now()));
        let (intake, intake_sender) = FileIntake::new(wake.clone());
        let files = Arc::new(IosFiles::new(wake.clone(), cb));
        let host = Arc::new(Host::builder(APP_INFO).files(files.clone()).build());

        let pass_nr = Arc::new(AtomicU64::new(0));
        let pass_clock = pass_nr.clone();
        let copy_cb = cb;
        let clipboard_wake = wake.clone();
        let event_clipboard = EventClipboard::new(
            move || pass_clock.load(Ordering::Relaxed),
            move |flavors: &[Flavor]| {
                let copy_cb = copy_cb;
                let (index, text) = flavors.iter().enumerate().find(|(_, f)| f.mime == TEXT).ok_or(ClipboardError::NoFormat)?;
                if let Some(f) = copy_cb.copy_text {
                    let s = String::from_utf8_lossy(&text.data);
                    let c = cstring(&s);
                    unsafe { f(copy_cb.user, c.as_ptr()) };
                }
                Ok(index)
            },
        )
        .with_wake(move || clipboard_wake.wake());

        let recovery_dir = documents_dir().map(|d| d.join("Recovery"));
        let watch = craft::platform::watch::FileWatch::new(wake.clone());
        let services = AppServices::new(wake, Clipboard::new(event_clipboard), recovery_dir, None, intake, watch);

        let mut app = PdfCraftApp::with_host(host, services);
        app.units = pdfcraft_ui_egui::units::Unit::system();
        app.apply_settings(settings.get());
        app.attach_settings(settings);
        app.ocr_verify.dictionary_dir = pdfcraft_ui_egui::settings::dictionary_dir();
        configure_font_catalog(false);
        app.printer_source = Some(Arc::new(|| {
            vec![pdfcraft_engine::print::spool::Printer {
                name: "AirPrint".into(),
                description: "iPad / iPhone AirPrint".into(),
                default: true,
                two_sided: Some(true),
            }]
        }));
        app.two_sided_source = Some(Arc::new(|_| Some(true)));
        let print_cb = cb;
        app.spooler = Some(Arc::new(move |bytes, _job| {
            let print_cb = print_cb;
            let Some(f) = print_cb.print_pdf else {
                return Err("AirPrint is unavailable".into());
            };
            unsafe { f(print_cb.user, bytes.as_ptr(), bytes.len()) };
            Ok("Sent to AirPrint".into())
        }));

        Ok(Self {
            app,
            frame: eframe::Frame::_new_kittest(),
            ctx,
            rs,
            surface,
            config,
            needs_reconfigure: false,
            scale: scale.max(1.0),
            events: Vec::new(),
            posts: Vec::new(),
            modifiers: egui::Modifiers::NONE,
            cursor: egui::CursorIcon::Default,
            gesture: None,
            pen_gesture: None,
            finger_active: false,
            pencil_down: false,
            pencil_tilt: (0.0, 0.0),
            pencil_roll: 0.0,
            prev_non_eraser_cmd: "comment.ink",
            dark: true,
            focused: true,
            start: Instant::now(),
            deadline,
            pass_nr,
            cb,
            files,
            intake_sender,
            wants_keyboard: false,
        })
    }

    fn wake(&self) {
        wake_at(&self.deadline, Instant::now());
    }

    fn push(&mut self, ev: egui::Event) {
        self.events.push(ev);
        self.wake();
    }

    fn post(&mut self, frames: u8, ev: egui::Event) {
        self.posts.push((frames, ev));
        self.wake();
    }

    fn pt(&self, x: f32, y: f32) -> egui::Pos2 {
        let z = self.ctx.zoom_factor().max(0.1);
        egui::pos2(x / z, y / z)
    }

    fn on_canvas(&self, x: f32, y: f32) -> bool {
        let p = self.pt(x, y);
        let Some(rect) = self.app.active.and_then(|i| self.app.views.get(i)).and_then(|v| v.canvas_view()).map(|cv| cv.rect) else {
            return false;
        };
        rect.contains(p) && self.ctx.layer_id_at(p).is_none_or(|l| l.order == egui::Order::Background)
    }

    fn over_overlay(&self, x: f32, y: f32) -> bool {
        let p = self.pt(x, y);
        self.ctx.layer_id_at(p).is_some_and(|l| l.order != egui::Order::Background)
            || craft::ui::contract::overlay::any_open(&self.ctx, craft::ui::contract::overlay::OpenFilter::Keys)
    }

    fn is_drag_handle_cursor(&self) -> bool {
        use egui::CursorIcon as C;
        matches!(
            self.cursor,
            C::ResizeHorizontal
                | C::ResizeVertical
                | C::ResizeNeSw
                | C::ResizeNwSe
                | C::ResizeEast
                | C::ResizeWest
                | C::ResizeNorth
                | C::ResizeSouth
                | C::ResizeNorthEast
                | C::ResizeNorthWest
                | C::ResizeSouthEast
                | C::ResizeSouthWest
                | C::ResizeColumn
                | C::ResizeRow
                | C::Grab
                | C::Grabbing
                | C::Move
                | C::AllScroll
        )
    }

    fn click(&mut self, x: f32, y: f32, button: egui::PointerButton, mods: egui::Modifiers, keep_pointer: bool) {
        let pos = self.pt(x, y);
        self.set_mods(mods);
        self.push(egui::Event::PointerMoved(pos));
        self.push(egui::Event::PointerButton { pos, button, pressed: true, modifiers: mods });
        self.post(1, egui::Event::PointerButton { pos, button, pressed: false, modifiers: mods });
        if !keep_pointer {
            self.post(2, egui::Event::PointerGone);
        }
    }

    fn wheel(&mut self, dx: f32, dy: f32, mods: egui::Modifiers, by_lines: bool) {
        self.set_mods(mods);
        let z = self.ctx.zoom_factor().max(0.1);
        let unit = if by_lines { egui::MouseWheelUnit::Line } else { egui::MouseWheelUnit::Point };
        self.push(egui::Event::MouseWheel {
            unit,
            delta: egui::vec2(dx / z, dy / z),
            phase: egui::TouchPhase::Move,
            source: egui::MouseWheelSource::Unknown,
            modifiers: mods,
        });
    }

    fn finger_begin(&mut self, x: f32, y: f32, mods: egui::Modifiers) {
        self.finger_active = true;
        self.set_mods(mods);
        let p = self.pt(x, y);
        let on_canvas = self.on_canvas(x, y);
        // Let egui update hover cursor underneath so drags on splitters or handles stay pointer drags.
        self.push(egui::Event::PointerMoved(p));
        self.gesture = Some(Gesture {
            start: (x, y),
            last: (x, y),
            t0: Instant::now(),
            since: Instant::now(),
            mode: GMode::Pending,
            on_canvas,
            consumed: false,
            adaptive: false,
            mods,
        });
        wake_at(&self.deadline, Instant::now() + Duration::from_millis(455));
    }

    fn finger_move(&mut self, x: f32, y: f32, mods: egui::Modifiers) {
        let Some(mut g) = self.gesture else { return };
        self.set_mods(mods);
        g.mods = mods;
        let last = g.last;
        g.last = (x, y);
        match g.mode {
            GMode::Pending => {
                let (sx, sy) = g.start;
                let (dx, dy) = (x - sx, y - sy);
                let overlay = self.over_overlay(sx, sy);
                let slop2 = if g.on_canvas || overlay { 49.0 } else { 144.0 };
                if dx * dx + dy * dy <= slop2 {
                    self.gesture = Some(g);
                    return;
                }
                let handle = self.is_drag_handle_cursor();
                // On canvas or open menus/popups, drag handles stay pointer drags while touch movement scrolls cleanly.
                // On panels/bars, handles or horizontal slider drags stay pointer drags (adaptive falls back to scroll).
                let pointer = handle || (!g.on_canvas && !overlay && dy.abs() <= dx.abs() * 1.2);
                if pointer {
                    g.mode = GMode::Pointer;
                    g.since = Instant::now();
                    g.adaptive = !g.on_canvas && !handle;
                    let sp = self.pt(sx, sy);
                    let cp = self.pt(x, y);
                    self.push(egui::Event::PointerMoved(sp));
                    self.push(egui::Event::PointerButton { pos: sp, button: egui::PointerButton::Primary, pressed: true, modifiers: g.mods });
                    self.push(egui::Event::PointerMoved(cp));
                } else {
                    g.mode = if g.on_canvas { GMode::Pan } else { GMode::Scroll };
                    // Keep hover anchored inside the scrollable menu/panel so wheel routing never drifts off-target
                    // and hovering over submenu rows doesn't trigger submenus while scrolling.
                    if g.mode == GMode::Pan {
                        let cp = self.pt(x, y);
                        self.push(egui::Event::PointerMoved(cp));
                    }
                    self.wheel(dx, dy, g.mods, false);
                }
            }
            GMode::Pointer => {
                let cp = self.pt(x, y);
                self.push(egui::Event::PointerMoved(cp));
            }
            GMode::Pan => {
                let cp = self.pt(x, y);
                self.push(egui::Event::PointerMoved(cp));
                self.wheel(x - last.0, y - last.1, g.mods, false);
            }
            GMode::Scroll => {
                self.wheel(x - last.0, y - last.1, g.mods, false);
            }
        }
        self.gesture = Some(g);
    }

    fn finger_end(&mut self, x: f32, y: f32, mods: egui::Modifiers, cancelled: bool) {
        self.finger_active = false;
        self.set_mods(mods);
        let Some(g) = self.gesture.take() else { return };
        if cancelled {
            if g.mode == GMode::Pointer {
                let pos = self.pt(x, y);
                self.push(egui::Event::PointerButton { pos, button: egui::PointerButton::Primary, pressed: false, modifiers: g.mods });
            }
            self.post(1, egui::Event::PointerGone);
            return;
        }
        match g.mode {
            GMode::Pending => {
                if !g.consumed && g.t0.elapsed() < Duration::from_millis(500) {
                    self.click(g.start.0, g.start.1, egui::PointerButton::Primary, g.mods, false);
                }
            }
            GMode::Pointer => {
                let pos = self.pt(x, y);
                self.push(egui::Event::PointerButton { pos, button: egui::PointerButton::Primary, pressed: false, modifiers: g.mods });
                self.post(1, egui::Event::PointerGone);
            }
            GMode::Scroll | GMode::Pan => {
                self.post(1, egui::Event::PointerGone);
            }
        }
    }

    fn long_press(&mut self, x: f32, y: f32) {
        if let Some(mut g) = self.gesture {
            if g.consumed {
                return;
            }
            if g.mode == GMode::Pointer {
                let pos = self.pt(g.last.0, g.last.1);
                self.push(egui::Event::PointerButton { pos, button: egui::PointerButton::Primary, pressed: false, modifiers: g.mods });
            }
            g.consumed = true;
            g.mode = GMode::Pending;
            self.gesture = Some(g);
        }
        self.click(x, y, egui::PointerButton::Secondary, self.modifiers, true);
    }

    fn set_mods(&mut self, m: egui::Modifiers) {
        if m != self.modifiers {
            self.modifiers = m;
            self.push(egui::Event::ModifiersChanged(m));
        }
    }

    fn handle_output(&self, out: &egui::PlatformOutput) {
        for cmd in &out.commands {
            match cmd {
                egui::OutputCommand::CopyText(text) => {
                    if let Some(f) = self.cb.copy_text {
                        let c = cstring(text);
                        unsafe { f(self.cb.user, c.as_ptr()) };
                    }
                }
                egui::OutputCommand::OpenUrl(open) => {
                    if let Some(f) = self.cb.open_url {
                        let c = cstring(&open.url);
                        unsafe { f(self.cb.user, c.as_ptr()) };
                    }
                }
                _ => {}
            }
        }
    }

    fn flags(&self, drew: bool) -> c_int {
        (drew as c_int) | ((self.wants_keyboard as c_int) << 1)
    }

    fn frame(&mut self) -> c_int {
        let now = Instant::now();
        let due = self.deadline.lock().unwrap_or_else(|e| e.into_inner()).is_some_and(|t| now >= t);
        if !due {
            return self.flags(false);
        }
        *self.deadline.lock().unwrap_or_else(|e| e.into_inner()) = None;

        self.pass_nr.fetch_add(1, Ordering::Relaxed);
        if let Some(mut g) = self.gesture
            && g.mode == GMode::Pending
            && !g.consumed
            && g.t0.elapsed() >= Duration::from_millis(450)
        {
            g.consumed = true;
            self.gesture = Some(g);
            self.click(g.start.0, g.start.1, egui::PointerButton::Secondary, g.mods, true);
        }
        let mut due_posts = Vec::new();
        self.posts.retain_mut(|(n, ev)| {
            if *n == 0 {
                due_posts.push(ev.clone());
                false
            } else {
                *n -= 1;
                true
            }
        });
        self.events.extend(due_posts);
        if !self.posts.is_empty() {
            self.wake();
        }
        let ppp = self.scale * self.ctx.zoom_factor().max(0.1);
        let rect = egui::Rect::from_min_size(egui::Pos2::ZERO, egui::vec2(self.config.width as f32 / ppp, self.config.height as f32 / ppp));
        let mut raw = egui::RawInput {
            time: Some(self.start.elapsed().as_secs_f64()),
            screen_rect: Some(rect),
            focused: self.focused,
            system_theme: Some(if self.dark { egui::Theme::Dark } else { egui::Theme::Light }),
            max_texture_side: Some(self.rs.device.limits().max_texture_dimension_2d as usize),
            events: std::mem::take(&mut self.events),
            ..Default::default()
        };
        if let Some(vp) = raw.viewports.get_mut(&egui::ViewportId::ROOT) {
            vp.native_pixels_per_point = Some(self.scale);
            vp.inner_rect = Some(rect);
        }

        let ctx = self.ctx.clone();
        let finger_active = self.finger_active;
        eframe::App::raw_input_hook(&mut self.app, &ctx, &mut raw);
        let mut full = ctx.run_ui(raw, |ui| {
            if finger_active {
                let sctx = ui.ctx().clone();
                let theme = sctx.theme();
                if sctx.style_of(theme).interaction.resize_grab_radius_side < 14.0 {
                    sctx.style_mut_of(theme, |s| {
                        s.interaction.resize_grab_radius_side = 14.0;
                        s.interaction.resize_grab_radius_corner = 18.0;
                    });
                }
            }
            eframe::App::logic(&mut self.app, ui.ctx(), &mut self.frame);
            eframe::App::ui(&mut self.app, ui, &mut self.frame);
        });

        self.cursor = full.platform_output.cursor_icon;
        if let Some(mut g) = self.gesture
            && g.mode == GMode::Pointer
            && g.adaptive
            && g.since.elapsed() >= Duration::from_millis(70)
            && ctx.dragged_id().is_none()
        {
            let pos = self.pt(g.last.0, g.last.1);
            self.push(egui::Event::PointerButton { pos, button: egui::PointerButton::Primary, pressed: false, modifiers: g.mods });
            g.mode = GMode::Scroll;
            g.adaptive = false;
            self.gesture = Some(g);
        }
        self.handle_output(&full.platform_output);
        self.wants_keyboard = full.platform_output.ime.is_some();

        if let Some(vo) = full.viewport_output.get(&egui::ViewportId::ROOT)
            && let Some(at) = Instant::now().checked_add(vo.repaint_delay)
        {
            wake_at(&self.deadline, at);
        }

        let ppp_out = full.pixels_per_point;
        let shapes = std::mem::take(&mut full.shapes);
        let screen = egui_wgpu::ScreenDescriptor { size_in_pixels: [self.config.width, self.config.height], pixels_per_point: ppp_out };
        let prims = ctx.tessellate(shapes, ppp_out);

        let rs = self.rs.clone();
        {
            let mut renderer = rs.renderer.write();
            for (id, deltas) in full.textures_delta.set.drain() {
                for d in deltas {
                    renderer.update_texture(&rs.device, &rs.queue, id, &d);
                }
            }
        }

        if self.needs_reconfigure {
            self.surface.configure(&rs.device, &self.config);
            self.needs_reconfigure = false;
        }
        let surface_frame = if prims.is_empty() {
            None
        } else {
            match self.surface.get_current_texture() {
                wgpu::CurrentSurfaceTexture::Success(f) => Some(f),
                wgpu::CurrentSurfaceTexture::Suboptimal(f) => {
                    self.needs_reconfigure = true;
                    Some(f)
                }
                _ => {
                    self.surface.configure(&rs.device, &self.config);
                    wake_at(&self.deadline, Instant::now());
                    None
                }
            }
        };

        if let Some(surface_frame) = surface_frame {
            let view = surface_frame.texture.create_view(&wgpu::TextureViewDescriptor::default());
            let mut encoder = rs.device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("pdfcraft") });
            let extra = {
                let mut renderer = rs.renderer.write();
                renderer.update_buffers(&rs.device, &rs.queue, &mut encoder, &prims, &screen)
            };
            {
                let pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                    label: Some("pdfcraft"),
                    color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                        view: &view,
                        resolve_target: None,
                        ops: wgpu::Operations {
                            load: wgpu::LoadOp::Clear(wgpu::Color { r: 0.11, g: 0.11, b: 0.12, a: 1.0 }),
                            store: wgpu::StoreOp::Store,
                        },
                        depth_slice: None,
                    })],
                    depth_stencil_attachment: None,
                    timestamp_writes: None,
                    occlusion_query_set: None,
                    multiview_mask: None,
                });
                let renderer = rs.renderer.read();
                renderer.render(&mut pass.forget_lifetime(), &prims, &screen);
            }
            rs.queue.submit(extra.into_iter().chain(std::iter::once(encoder.finish())));
            rs.queue.present(surface_frame);
        }

        {
            let mut renderer = rs.renderer.write();
            for id in full.textures_delta.free.drain() {
                renderer.free_texture(&id);
            }
        }

        self.flags(true)
    }
}

// ---------------------------------------------------------------------------------------------
// C FFI exports
// ---------------------------------------------------------------------------------------------

unsafe fn host<'a>(h: *mut c_void) -> Option<&'a mut IosHost> {
    unsafe { (h as *mut IosHost).as_mut() }
}

#[unsafe(no_mangle)]
pub extern "C" fn pdfcraft_ios_version() -> *const c_char {
    static VERSION: std::sync::OnceLock<CString> = std::sync::OnceLock::new();
    VERSION.get_or_init(|| CString::new(APP_INFO.version).unwrap_or_default()).as_ptr()
}

#[unsafe(no_mangle)]
pub extern "C" fn pdfcraft_ios_init_logging() {
    static INIT: Once = Once::new();
    guard((), || {
        INIT.call_once(|| {
            if let Some(dir) = documents_dir() {
                let log = dir.join("PDFCraft-log.txt");
                if std::fs::metadata(&log).map(|m| m.len() > 3_000_000).unwrap_or(false) {
                    let _ = std::fs::remove_file(&log);
                }
            }
            let _ = log::set_logger(&LOGGER);
            log::set_max_level(log::LevelFilter::Info);
            let prev = std::panic::take_hook();
            std::panic::set_hook(Box::new(move |info| {
                append_log(&format!("PANIC: {info}\n{}", std::backtrace::Backtrace::force_capture()));
                prev(info);
            }));
            append_log(&format!("PDFCraft iOS bridge initialized (v{})", APP_INFO.version));
        });
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_create(layer: *mut c_void, width_px: u32, height_px: u32, scale: f32, cb: PdfCraftCallbacks) -> *mut c_void {
    pdfcraft_ios_init_logging();
    guard(std::ptr::null_mut(), || match IosHost::new(layer, width_px, height_px, scale, cb) {
        Ok(h) => {
            append_log("host started");
            Box::into_raw(Box::new(h)) as *mut c_void
        }
        Err(e) => {
            append_log(&format!("host start failed: {e}"));
            std::ptr::null_mut()
        }
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_destroy(handle: *mut c_void) {
    guard((), || {
        if !handle.is_null() {
            let mut boxed = unsafe { Box::from_raw(handle as *mut IosHost) };
            let mut storage = DummyStorage;
            eframe::App::save(&mut boxed.app, &mut storage);
            append_log("host destroyed");
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_resize(handle: *mut c_void, width_px: u32, height_px: u32, scale: f32) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            let w = width_px.max(1);
            let h_px = height_px.max(1);
            if h.config.width != w || h.config.height != h_px || (h.scale - scale).abs() > 1e-3 {
                h.config.width = w;
                h.config.height = h_px;
                h.scale = scale.max(1.0);
                h.needs_reconfigure = true;
                h.wake();
            }
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_set_ui_scale(handle: *mut c_void, scale: f32) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) }
            && scale.is_finite()
        {
            let clamped = scale.clamp(0.75, 1.75);
            h.ctx.data_mut(|d| d.insert_temp(egui::Id::unique("pdfcraft_ios_ui_scale"), clamped));
            h.ctx.set_zoom_factor(clamped);
            h.wake();
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_cursor_icon(handle: *mut c_void) -> u32 {
    guard(0, || {
        let Some(h) = (unsafe { host(handle) }) else {
            return 0;
        };
        match h.cursor {
            egui::CursorIcon::Default => 0,
            egui::CursorIcon::PointingHand => 1,
            egui::CursorIcon::Text => 2,
            egui::CursorIcon::VerticalText => 3,
            egui::CursorIcon::Crosshair => 4,
            egui::CursorIcon::Grab => 5,
            egui::CursorIcon::Grabbing => 6,
            egui::CursorIcon::Move => 7,
            egui::CursorIcon::AllScroll => 8,
            egui::CursorIcon::ResizeHorizontal | egui::CursorIcon::ResizeEast | egui::CursorIcon::ResizeWest => 9,
            egui::CursorIcon::ResizeVertical | egui::CursorIcon::ResizeNorth | egui::CursorIcon::ResizeSouth => 10,
            egui::CursorIcon::ResizeNwSe | egui::CursorIcon::ResizeNorthWest | egui::CursorIcon::ResizeSouthEast => 11,
            egui::CursorIcon::ResizeNeSw | egui::CursorIcon::ResizeNorthEast | egui::CursorIcon::ResizeSouthWest => 12,
            egui::CursorIcon::ResizeColumn => 13,
            egui::CursorIcon::ResizeRow => 14,
            egui::CursorIcon::ZoomIn => 15,
            egui::CursorIcon::ZoomOut => 16,
            egui::CursorIcon::NotAllowed => 17,
            egui::CursorIcon::NoDrop => 18,
            egui::CursorIcon::Copy => 19,
            egui::CursorIcon::Alias => 20,
            egui::CursorIcon::Wait => 21,
            egui::CursorIcon::Progress => 22,
            egui::CursorIcon::Help => 23,
            egui::CursorIcon::ContextMenu => 24,
            egui::CursorIcon::Cell => 25,
            egui::CursorIcon::None => 26,
        }
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_set_dark(handle: *mut c_void, dark: c_int) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            h.dark = dark != 0;
            h.wake();
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_set_focused(handle: *mut c_void, focused: c_int) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            h.focused = focused != 0;
            h.wake();
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_frame(handle: *mut c_void) -> c_int {
    guard(0, || match unsafe { host(handle) } {
        Some(h) => h.frame(),
        None => 0,
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_save_state(handle: *mut c_void) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            let mut storage = DummyStorage;
            eframe::App::save(&mut h.app, &mut storage);
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_memory_warning(handle: *mut c_void) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            h.ctx.memory_mut(|m| m.caches = Default::default());
            h.wake();
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_pointer_moved(handle: *mut c_void, x: f32, y: f32) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            let p = h.pt(x, y);
            h.push(egui::Event::PointerMoved(p));
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_pointer_gone(handle: *mut c_void) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            h.push(egui::Event::PointerGone);
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_pointer_button(handle: *mut c_void, x: f32, y: f32, button: c_int, pressed: c_int, mods: u32) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            let m = to_mods(mods);
            h.set_mods(m);
            let pos = h.pt(x, y);
            let btn = match button {
                1 => egui::PointerButton::Secondary,
                2 => egui::PointerButton::Middle,
                _ => egui::PointerButton::Primary,
            };
            h.push(egui::Event::PointerMoved(pos));
            h.push(egui::Event::PointerButton { pos, button: btn, pressed: pressed != 0, modifiers: m });
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_scroll(handle: *mut c_void, dx: f32, dy: f32, mods: u32, by_lines: c_int) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            let m = to_mods(mods);
            h.wheel(dx, dy, m, by_lines != 0);
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_pinch(handle: *mut c_void, factor: f32) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) }
            && factor.is_finite()
            && factor > 0.0
        {
            h.push(egui::Event::Zoom(factor));
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_zoom(handle: *mut c_void, factor: f32, x: f32, y: f32) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) }
            && factor.is_finite()
            && factor > 0.0
        {
            let pos = h.pt(x, y);
            h.push(egui::Event::PointerMoved(pos));
            h.push(egui::Event::Zoom(factor));
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_rotate_view(handle: *mut c_void, clockwise: c_int) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            let ctx = h.ctx.clone();
            let cmd = if clockwise != 0 { "view.rotate.cw" } else { "view.rotate.ccw" };
            h.app.run_command(&ctx, cmd);
            h.wake();
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_over_canvas(handle: *mut c_void, x: f32, y: f32) -> c_int {
    guard(0, || match unsafe { host(handle) } {
        Some(h) => i32::from(h.on_canvas(x, y)),
        None => 0,
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_finger(handle: *mut c_void, phase: c_int, x: f32, y: f32, mods: u32) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            let m = to_mods(mods);
            match phase {
                0 => h.finger_begin(x, y, m),
                1 => h.finger_move(x, y, m),
                2 => h.finger_end(x, y, m, false),
                _ => h.finger_end(x, y, m, true),
            }
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_long_press(handle: *mut c_void, x: f32, y: f32) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            h.long_press(x, y);
        }
    });
}

fn quick_tool_command(tool: QuickTool) -> Option<&'static str> {
    match tool {
        QuickTool::Select => Some("view.select_tool"),
        QuickTool::Hand => Some("view.hand_tool"),
        QuickTool::Comment(c) => Some(c.command()),
        QuickTool::Crop => Some("pages.crop"),
        QuickTool::Redact => Some("redact.mark"),
        QuickTool::AddText => Some("edit.add_text"),
        QuickTool::EditText => Some("edit.edit_text"),
        QuickTool::Link => Some("edit.link"),
        _ => None,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_pen(handle: *mut c_void, phase: c_int, x: f32, y: f32, force: f32, tx: f32, ty: f32, roll: f32, mods: u32) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            let m = to_mods(mods);
            h.set_mods(m);
            h.pencil_tilt = (tx, ty);
            h.pencil_roll = roll;
            let pos = h.pt(x, y);
            let device_id = egui::TouchDeviceId(1);
            let id = egui::TouchId(1);
            let force_opt = (force.is_finite() && force > 0.0).then_some(force.clamp(0.0009765625, 1.0));
            match phase {
                0 => {
                    h.pencil_down = true;
                    let on_canvas = h.on_canvas(x, y);
                    if on_canvas {
                        h.pen_gesture = Some(PenGesture { start: (x, y), last: (x, y), mode: PenMode::CanvasStroke });
                        h.push(egui::Event::Touch { device_id, id, phase: egui::TouchPhase::Start, pos, force: force_opt });
                        h.push(egui::Event::PointerMoved(pos));
                        h.push(egui::Event::PointerButton { pos, button: egui::PointerButton::Primary, pressed: true, modifiers: m });
                    } else {
                        h.pen_gesture = Some(PenGesture { start: (x, y), last: (x, y), mode: PenMode::Pending });
                        h.push(egui::Event::Touch { device_id, id, phase: egui::TouchPhase::Start, pos, force: force_opt });
                        h.push(egui::Event::PointerMoved(pos));
                    }
                }
                1 => {
                    let Some(mut pg) = h.pen_gesture else {
                        h.push(egui::Event::Touch { device_id, id, phase: egui::TouchPhase::Move, pos, force: force_opt });
                        h.push(egui::Event::PointerMoved(pos));
                        return;
                    };
                    let last = pg.last;
                    pg.last = (x, y);
                    match pg.mode {
                        PenMode::CanvasStroke | PenMode::Pointer => {
                            h.push(egui::Event::Touch { device_id, id, phase: egui::TouchPhase::Move, pos, force: force_opt });
                            h.push(egui::Event::PointerMoved(pos));
                        }
                        PenMode::Pending => {
                            let (sx, sy) = pg.start;
                            let (dx, dy) = (x - sx, y - sy);
                            if dx * dx + dy * dy > 49.0 {
                                let handle = h.is_drag_handle_cursor();
                                let overlay = h.over_overlay(sx, sy);
                                let pointer = handle || (!overlay && dy.abs() <= dx.abs() * 1.2);
                                let sp = h.pt(sx, sy);
                                if pointer {
                                    pg.mode = PenMode::Pointer;
                                    h.push(egui::Event::PointerMoved(sp));
                                    h.push(egui::Event::PointerButton { pos: sp, button: egui::PointerButton::Primary, pressed: true, modifiers: m });
                                    h.push(egui::Event::Touch { device_id, id, phase: egui::TouchPhase::Move, pos, force: force_opt });
                                    h.push(egui::Event::PointerMoved(pos));
                                } else {
                                    pg.mode = PenMode::Scroll;
                                    h.push(egui::Event::Touch { device_id, id, phase: egui::TouchPhase::Cancel, pos: sp, force: None });
                                    h.wheel(dx, dy, m, false);
                                }
                            }
                        }
                        PenMode::Scroll => {
                            h.wheel(x - last.0, y - last.1, m, false);
                        }
                    }
                    h.pen_gesture = Some(pg);
                }
                _ => {
                    h.pencil_down = false;
                    let pg = h.pen_gesture.take();
                    let tphase = if phase == 2 { egui::TouchPhase::End } else { egui::TouchPhase::Cancel };
                    match pg.map(|g| (g.mode, g.start)) {
                        Some((PenMode::Pending, (sx, sy))) => {
                            if phase == 2 {
                                let sp = h.pt(sx, sy);
                                h.push(egui::Event::Touch { device_id, id, phase: egui::TouchPhase::End, pos: sp, force: force_opt });
                                h.click(sx, sy, egui::PointerButton::Primary, m, false);
                            } else {
                                h.push(egui::Event::Touch { device_id, id, phase: egui::TouchPhase::Cancel, pos, force: force_opt });
                                h.post(1, egui::Event::PointerGone);
                            }
                        }
                        Some((PenMode::Scroll, _)) => {
                            h.push(egui::Event::PointerGone);
                        }
                        _ => {
                            h.push(egui::Event::Touch { device_id, id, phase: tphase, pos, force: force_opt });
                            h.push(egui::Event::PointerButton { pos, button: egui::PointerButton::Primary, pressed: false, modifiers: m });
                            h.post(1, egui::Event::PointerGone);
                        }
                    }
                }
            }
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_pen_hover(handle: *mut c_void, x: f32, y: f32, tx: f32, ty: f32, roll: f32) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            h.pencil_tilt = (tx, ty);
            h.pencil_roll = roll;
            let pos = h.pt(x, y);
            h.push(egui::Event::PointerMoved(pos));
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_pen_hover_end(handle: *mut c_void) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) }
            && !h.pencil_down
        {
            h.push(egui::Event::PointerGone);
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_run_command(handle: *mut c_void, command: *const c_char) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) }
            && let Some(cmd) = unsafe { str_from_c(command) }
            && !cmd.is_empty()
        {
            if let Some(prev) = quick_tool_command(h.app.quick_tool)
                && prev != "comment.eraser"
                && cmd == "comment.eraser"
            {
                h.prev_non_eraser_cmd = prev;
            }
            let ctx = h.ctx.clone();
            h.app.run_command(&ctx, &cmd);
            if cmd != "comment.eraser"
                && let Some(active_cmd) = quick_tool_command(h.app.quick_tool)
                && active_cmd != "comment.eraser"
            {
                h.prev_non_eraser_cmd = active_cmd;
            }
            h.wake();
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_toggle_eraser(handle: *mut c_void) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            let ctx = h.ctx.clone();
            if matches!(h.app.quick_tool, QuickTool::Comment(CommentTool::Eraser)) {
                let target = h.prev_non_eraser_cmd;
                h.app.run_command(&ctx, target);
            } else {
                if let Some(cur) = quick_tool_command(h.app.quick_tool) {
                    h.prev_non_eraser_cmd = cur;
                }
                h.app.run_command(&ctx, "comment.eraser");
            }
            h.wake();
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_touch(handle: *mut c_void, kind: c_int, touch_id: u64, phase: c_int, x: f32, y: f32, force: f32, mods: u32) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            let m = to_mods(mods);
            h.set_mods(m);
            let pos = h.pt(x, y);
            let device_id = egui::TouchDeviceId(if kind == 1 { 1 } else { 2 });
            let id = egui::TouchId(touch_id);
            let tphase = match phase {
                0 => egui::TouchPhase::Start,
                1 => egui::TouchPhase::Move,
                2 => egui::TouchPhase::End,
                _ => egui::TouchPhase::Cancel,
            };
            h.push(egui::Event::Touch { device_id, id, phase: tphase, pos, force: force.is_finite().then_some(force) });
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_mods(handle: *mut c_void, mods: u32) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            h.set_mods(to_mods(mods));
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_key(handle: *mut c_void, hid: u32, pressed: c_int, repeat: c_int, mods: u32) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            let m = to_mods(mods);
            h.set_mods(m);
            if let Some(key) = hid_to_key(hid) {
                h.push(egui::Event::Key { key, physical_key: Some(key), pressed: pressed != 0, repeat: repeat != 0, modifiers: m });
            }
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_text(handle: *mut c_void, utf8: *const c_char) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) }
            && let Some(text) = unsafe { str_from_c(utf8) }
            && !text.is_empty()
        {
            h.push(egui::Event::Text(text));
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_clipboard_action(handle: *mut c_void, action: c_int, utf8_or_null: *const c_char) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            match action {
                0 => h.push(egui::Event::Copy),
                1 => h.push(egui::Event::Cut),
                2 => {
                    let text = unsafe { str_from_c(utf8_or_null) }.unwrap_or_default();
                    h.push(egui::Event::Paste(text));
                }
                _ => {}
            }
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_dialog_file(handle: *mut c_void, name: *const c_char, data: *const u8, len: usize) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) }
            && let Some(name) = unsafe { str_from_c(name) }
        {
            let bytes = unsafe { bytes_from(data, len) };
            h.files.push_file(name, bytes);
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_dialog_path(handle: *mut c_void, path: *const c_char) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) }
            && let Some(path) = unsafe { str_from_c(path) }
        {
            h.files.push_path(path);
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_dialog_end(handle: *mut c_void, ok: c_int) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) } {
            h.files.end_dialog(ok != 0);
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_open_bytes(handle: *mut c_void, name: *const c_char, data: *const u8, len: usize) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) }
            && let Some(name) = unsafe { str_from_c(name) }
        {
            let bytes = unsafe { bytes_from(data, len) };
            h.intake_sender.open_bytes(name, Arc::from(bytes));
            h.wake();
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_open_path(handle: *mut c_void, path: *const c_char) {
    guard((), || {
        if let Some(h) = unsafe { host(handle) }
            && let Some(path) = unsafe { str_from_c(path) }
        {
            h.intake_sender.open(vec![PathBuf::from(path)]);
            h.wake();
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdfcraft_ios_rescan_fonts(handle: *mut c_void) {
    guard((), || {
        configure_font_catalog(true);
        if let Some(h) = unsafe { host(handle) } {
            h.wake();
        }
    });
}

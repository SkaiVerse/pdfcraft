#!/usr/bin/env python3
"""
Apply or revert minimal iOS compatibility patches to upstream PDFCraft files
at CI build time only, keeping the git working tree clean afterward.

Every replacement records its exact match count to logs/patch-result.txt.
"""

from __future__ import annotations

import argparse
import pathlib
import sys


PATCHES: list[tuple[str, list[tuple[str, str]]]] = [
    (
        "crates/ui-egui/Cargo.toml",
        [
            (
                'eframe = { workspace = true, features = ["default_fonts", "wgpu", "glow", "accesskit", "persistence", "links", "clipboard"] }',
                'eframe = { workspace = true, features = ["default_fonts", "wgpu", "accesskit", "persistence", "links", "clipboard"] }',
            ),
            (
                "[target.'cfg(target_os = \"macos\")'.dependencies]",
                "[target.'cfg(not(target_os = \"ios\"))'.dependencies]\neframe = { workspace = true, features = [\"glow\"] }\n\n[target.'cfg(target_os = \"macos\")'.dependencies]",
            ),
            (
                'craft = { workspace = true, features = ["update", "platform-clipboard-system", "dialogs"] }\n# Control-channel tokens.\ngetrandom = "0.4"\n# Create ▸ Clipboard (images; already in the tree through egui-winit).\narboard = { version = "3.6", default-features = false, features = ["image-data"] }',
                'craft = { workspace = true, features = ["update", "dialogs"] }\n# Control-channel tokens.\ngetrandom = "0.4"\n\n[target.\'cfg(not(any(target_arch = "wasm32", target_os = "ios")))\'.dependencies]\ncraft = { workspace = true, features = ["platform-clipboard-system"] }\narboard = { version = "3.6", default-features = false, features = ["image-data"] }',
            ),
        ],
    ),
    (
        "crates/ui-egui/src/app.rs",
        [
            (
                "    /// Starts an update that waits for the exit. On macOS the process ends before the app is dropped.\n    fn on_exit(&mut self, _gl: Option<&eframe::glow::Context>) {\n        #[cfg(not(target_arch = \"wasm32\"))]\n        self.updater.start_pending_update();\n    }",
                "    /// Starts an update that waits for the exit. On macOS the process ends before the app is dropped.\n    #[cfg(not(target_os = \"ios\"))]\n    fn on_exit(&mut self, _gl: Option<&eframe::glow::Context>) {\n        #[cfg(not(target_arch = \"wasm32\"))]\n        self.updater.start_pending_update();\n    }\n\n    #[cfg(target_os = \"ios\")]\n    fn on_exit(&mut self) {\n        #[cfg(not(target_arch = \"wasm32\"))]\n        self.updater.start_pending_update();\n    }",
            ),
            (
                "        #[cfg(not(target_arch = \"wasm32\"))]\n        {\n            let clipboard = Clipboard::new(craft::platform::clipboard::SystemClipboard::new());\n            let watch = craft::platform::watch::FileWatch::new(wake.clone());\n            Self::new(wake, clipboard, recovery::prepare_platform_recovery_dir(), None, intake, watch)\n        }\n        #[cfg(target_arch = \"wasm32\")]\n        {\n            Self::new(wake, clipboard::web_clipboard(ctx), None, intake)\n        }",
                "        #[cfg(not(any(target_arch = \"wasm32\", target_os = \"ios\")))]\n        {\n            let clipboard = Clipboard::new(craft::platform::clipboard::SystemClipboard::new());\n            let watch = craft::platform::watch::FileWatch::new(wake.clone());\n            Self::new(wake, clipboard, recovery::prepare_platform_recovery_dir(), None, intake, watch)\n        }\n        #[cfg(target_os = \"ios\")]\n        {\n            let clipboard = Clipboard::new(craft::platform::clipboard::MemoryClipboard::default());\n            let watch = craft::platform::watch::FileWatch::new(wake.clone());\n            Self::new(wake, clipboard, recovery::prepare_platform_recovery_dir(), None, intake, watch)\n        }\n        #[cfg(target_arch = \"wasm32\")]\n        {\n            Self::new(wake, clipboard::web_clipboard(ctx), None, intake)\n        }",
            ),
            (
                "    #[cfg(test)]\n    #[cfg(not(target_arch = \"wasm32\"))]\n    pub(crate) fn for_unit_tests_on(host: Arc<Host>) -> Self {\n        let services = AppServices::new(\n            Wake::none(),\n            Clipboard::new(craft::platform::clipboard::SystemClipboard::new()),\n            None,\n            None,\n            FileIntake::new(Wake::none()).0,\n            craft::platform::watch::FileWatch::new(Wake::none()).inline(),\n        );\n        Self::with_host(host, services)\n    }",
                "    #[cfg(test)]\n    #[cfg(not(any(target_arch = \"wasm32\", target_os = \"ios\")))]\n    pub(crate) fn for_unit_tests_on(host: Arc<Host>) -> Self {\n        let services = AppServices::new(\n            Wake::none(),\n            Clipboard::new(craft::platform::clipboard::SystemClipboard::new()),\n            None,\n            None,\n            FileIntake::new(Wake::none()).0,\n            craft::platform::watch::FileWatch::new(Wake::none()).inline(),\n        );\n        Self::with_host(host, services)\n    }",
            ),
        ],
    ),
    (
        "crates/render/src/system_font.rs",
        [
            (
                '} else if cfg!(target_os = "macos") {',
                '} else if cfg!(any(target_os = "macos", target_os = "ios")) {',
            ),
        ],
    ),
    (
        "crates/ui-egui/src/canvas/scroll_speed.rs",
        [
            (
                '} else if cfg!(target_os = "macos") {',
                '} else if cfg!(any(target_os = "macos", target_os = "ios")) {',
            ),
        ],
    ),
    (
        "crates/ui-egui/src/canvas/image_pick.rs",
        [
            (
                'if cfg!(target_os = "macos") {',
                'if cfg!(any(target_os = "macos", target_os = "ios")) {',
            ),
            (
                "    /// Writes `bytes` to PdfCraft's private clipboard folder ([`clipboard_dir`]), replacing the\n    /// previous copy, and puts that file on the system clipboard.\n    #[cfg(not(target_arch = \"wasm32\"))]\n    fn put_file_on_clipboard(&mut self, name: &str, bytes: &[u8]) -> Result<(), String> {\n        let dir = clipboard_dir().ok_or(\"there is no folder for the copied file\")?;\n        let path = write_clipboard_file(&dir, name, bytes)?;\n        // PLAN: assumed `PdfCraftApp.clipboard: craft::platform::clipboard::Clipboard` (pdf-hub-w1, the services given to `with_host`)\n        self.clipboard.write(&[Flavor::files(&[path])]).map(|_| ()).map_err(|e| e.to_string())\n    }",
                "    /// Writes `bytes` to PdfCraft's private clipboard folder ([`clipboard_dir`]), replacing the\n    /// previous copy, and puts that file on the system clipboard.\n    #[cfg(not(any(target_arch = \"wasm32\", target_os = \"ios\")))]\n    fn put_file_on_clipboard(&mut self, name: &str, bytes: &[u8]) -> Result<(), String> {\n        let dir = clipboard_dir().ok_or(\"there is no folder for the copied file\")?;\n        let path = write_clipboard_file(&dir, name, bytes)?;\n        // PLAN: assumed `PdfCraftApp.clipboard: craft::platform::clipboard::Clipboard` (pdf-hub-w1, the services given to `with_host`)\n        self.clipboard.write(&[Flavor::files(&[path])]).map(|_| ()).map_err(|e| e.to_string())\n    }\n\n    /// On iOS, file clipboard is handled natively by the Swift bridge; not via Flavor::files.\n    #[cfg(target_os = \"ios\")]\n    fn put_file_on_clipboard(&mut self, _name: &str, _bytes: &[u8]) -> Result<(), String> {\n        Err(\"file clipboard on iOS goes through the Swift share sheet\".to_string())\n    }",
            ),
        ],
    ),
    (
        "crates/ui-egui/src/persist/recovery.rs",
        [
            (
                'if cfg!(target_os = "macos") {',
                'if cfg!(any(target_os = "macos", target_os = "ios")) {',
            ),
        ],
    ),
    (
        "crates/ui-egui/src/app/settings.rs",
        [
            (
                '#[cfg(not(any(windows, target_os = "macos")))]',
                '#[cfg(not(any(windows, target_os = "macos", target_os = "ios")))]',
            ),
        ],
    ),
    (
        "crates/ui-egui/src/tools/calc_order_ui.rs",
        [
            (
                'let (up, down) = if cfg!(target_os = "macos") { ("⌥↑", "⌥↓") } else { ("Alt+↑", "Alt+↓") };',
                'let (up, down) = if cfg!(any(target_os = "macos", target_os = "ios")) { ("⌥↑", "⌥↓") } else { ("Alt+↑", "Alt+↓") };',
            ),
        ],
    ),
    (
        "crates/ui-egui/src/control/host.rs",
        [
            (
                'c.shortcut_for(cfg!(target_os = "macos")).map(|s| s.label(cfg!(target_os = "macos")))',
                'c.shortcut_for(cfg!(any(target_os = "macos", target_os = "ios"))).map(|s| s.label(cfg!(any(target_os = "macos", target_os = "ios"))))',
            ),
        ],
    ),
    (
        "crates/ui-egui/src/viewer_prefs.rs",
        [
            (
                '.and_then(|c| c.shortcut_for(cfg!(target_os = "macos")))\n            .map(|s| s.label(cfg!(target_os = "macos")))',
                '.and_then(|c| c.shortcut_for(cfg!(any(target_os = "macos", target_os = "ios"))))\n            .map(|s| s.label(cfg!(any(target_os = "macos", target_os = "ios"))))',
            ),
        ],
    ),
]


def run(root: pathlib.Path, revert: bool, dry_run: bool) -> int:
    report: list[str] = []
    missing = False

    for rel, pairs in PATCHES:
        path = root / rel
        if not path.exists():
            report.append(f"{rel}: FILE NOT FOUND")
            missing = True
            continue
        text = path.read_bytes().decode("utf-8")
        for old, new in pairs:
            src, dst = (new, old) if revert else (old, new)
            count = text.count(src)
            report.append(f"{rel}: {count} match(es) for {src[:64]!r}")
            if count == 0:
                missing = True
            text = text.replace(src, dst)
        if not dry_run:
            path.write_bytes(text.encode("utf-8"))

    if not dry_run:
        logs_dir = root / "logs"
        logs_dir.mkdir(exist_ok=True)
        (logs_dir / "patch-result.txt").write_text("\n".join(report) + "\n", encoding="utf-8")

    for line in report:
        print(line)
    return 1 if missing else 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Apply or revert upstream iOS build patches.")
    parser.add_argument("--root", type=pathlib.Path, default=pathlib.Path(__file__).resolve().parent.parent)
    parser.add_argument("--revert", action="store_true", help="Revert previously applied patches")
    parser.add_argument("--dry-run", action="store_true", help="Verify exact patch matches without modifying files")
    args = parser.parse_args()
    return run(args.root, revert=args.revert, dry_run=args.dry_run)


if __name__ == "__main__":
    sys.exit(main())

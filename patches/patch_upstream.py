#!/usr/bin/env python3
"""
Apply or revert minimal iOS compatibility patches to upstream PDFCraft files
at CI build time only, keeping the git working tree clean afterward.

Every replacement records its exact match count to logs/patch-result.txt.
"""

from __future__ import annotations

import argparse
import glob
import os
import pathlib
import subprocess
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
            (
                "        let mut root = RootEnv::new()\n            .mode(self.theme_preference)\n            .density(craft::theme::Size::Comfortable)\n            .direction(direction)\n            .scale(Scale::new(crate::ui_scale::zoom(self.ui_scale, system, native)));",
                "        let ios_scale = if cfg!(target_os = \"ios\") {\n            ctx.data(|d| d.get_temp::<f32>(egui::Id::unique(\"pdfcraft_ios_ui_scale\"))).unwrap_or(1.0)\n        } else {\n            1.0\n        };\n        let mut root = RootEnv::new()\n            .mode(self.theme_preference)\n            .density(craft::theme::Size::Comfortable)\n            .direction(direction)\n            .scale(Scale::new(crate::ui_scale::zoom(self.ui_scale, system, native) * ios_scale));",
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
        "crates/ui-egui/src/chrome/view_rail.rs",
        [
            (
                "    let field_size = {\n        let env = Env::of(ui);\n        egui::vec2(env.tokens.size.rail.button, env.tokens.size.control.md)\n    };\n    // Taken once, in the pass that shows the field, also while the field is not focused.\n    let reselect = std::mem::take(&mut view.page_input_reselect);\n    let input_id = view.page_input_id();\n    let (field_rect, _) = ui.allocate_exact_size(field_size, egui::Sense::hover());\n    let edit = TextField::new(\"Current page\", Bind::bound(&mut view.page_input))",
                "    let (field_size, pad_x) = {\n        let env = Env::of(ui);\n        (egui::vec2(env.tokens.size.rail.button, env.tokens.size.control.md), env.tokens.space.gap.tight)\n    };\n    let centered_rect = |ui: &mut Ui, width: f32, height: f32| {\n        let avail = ui.available_width();\n        let w = width.min(avail);\n        let inset = ((avail - w) * 0.5).max(0.0);\n        let (row, _) = ui.allocate_exact_size(egui::vec2(avail, height), egui::Sense::hover());\n        egui::Rect::from_min_size(egui::pos2(row.min.x + inset, row.min.y), egui::vec2(w, height))\n    };\n    // Taken once, in the pass that shows the field, also while the field is not focused.\n    let reselect = std::mem::take(&mut view.page_input_reselect);\n    let input_id = view.page_input_id();\n    let field_rect = centered_rect(ui, field_size.x, field_size.y);\n    let edit = TextField::new(\"Current page\", Bind::bound(&mut view.page_input))",
            ),
            (
                "    Text::new(super::page_position(current, page_count, label)).role(TypeRole::Caption).tooltip(of).show(ui);\n\n    IconButton::command(IconId::new(\"chevron_left\"), \"view.previous_view\").show(ui);\n    IconButton::command(IconId::new(\"chevron_right\"), \"view.next_view\").show(ui);\n    IconButton::command(IconId::new(\"chevron_up\"), \"view.previous_page\").show(ui);\n    IconButton::command(IconId::new(\"chevron_down\"), \"view.next_page\").show(ui);\n\n    // The percent suffix and three digits need the rail's full width, not an icon button's width.\n    let zoom_size = egui::vec2(ui.available_width(), field_size.y);\n    let (zoom_rect, _) = ui.allocate_exact_size(zoom_size, egui::Sense::hover());\n    let field = ZoomField::new(\"Zoom\", view.canvas_view(), page_size).scale(ZoomScale::Points).show_at(ui, zoom_rect);\n    if let Some(edited) = field.view.committed() {\n        view.apply_canvas_view(edited);\n    }\n\n    IconButton::command(IconId::new(\"zoom_in\"), \"view.zoom.in\").show(ui);\n    IconButton::command(IconId::new(\"zoom_out\"), \"view.zoom.out\").show(ui);\n    IconButton::command(IconId::new(\"maximize_2\"), \"view.fit_toggle\").show(ui);\n    IconButton::command(IconId::new(\"rotate_cw\"), \"view.rotate.cw\").show(ui);\n\n    // The rows' marks come from the commands' checked state (the catalog), not from here.\n    let display_icon = if view.view.display == PageDisplay::Single { \"file-text\" } else { \"columns-2\" };\n    let display = IconButton::new(IconId::new(display_icon)).label(\"Page display\").popup(PopupKind::Menu).show(ui);",
                "    let center_item = |ui: &mut Ui, add: &mut dyn FnMut(&mut Ui)| {\n        ui.allocate_ui_with_layout(egui::vec2(ui.available_width(), 0.0), egui::Layout::top_down(egui::Align::Center), |ui| {\n            add(ui);\n        });\n    };\n    center_item(ui, &mut |ui| {\n        Text::new(super::page_position(current, page_count, label)).role(TypeRole::Caption).tooltip(of.clone()).show(ui);\n    });\n\n    for (icon, cmd) in [\n        (\"chevron_left\", \"view.previous_view\"),\n        (\"chevron_right\", \"view.next_view\"),\n        (\"chevron_up\", \"view.previous_page\"),\n        (\"chevron_down\", \"view.next_page\"),\n    ] {\n        center_item(ui, &mut |ui| {\n            IconButton::command(IconId::new(icon), cmd).show(ui);\n        });\n    }\n\n    // Keep symmetric rail padding around the zoom box while giving three digits + % room.\n    let avail = ui.available_width();\n    let zoom_w = (avail - pad_x).max(field_size.x.min(avail));\n    let zoom_rect = centered_rect(ui, zoom_w, field_size.y);\n    let field = ZoomField::new(\"Zoom\", view.canvas_view(), page_size).scale(ZoomScale::Points).show_at(ui, zoom_rect);\n    if let Some(edited) = field.view.committed() {\n        view.apply_canvas_view(edited);\n    }\n\n    for (icon, cmd) in [\n        (\"zoom_in\", \"view.zoom.in\"),\n        (\"zoom_out\", \"view.zoom.out\"),\n        (\"maximize_2\", \"view.fit_toggle\"),\n        (\"rotate_cw\", \"view.rotate.cw\"),\n    ] {\n        center_item(ui, &mut |ui| {\n            IconButton::command(IconId::new(icon), cmd).show(ui);\n        });\n    }\n\n    // The rows' marks come from the commands' checked state (the catalog), not from here.\n    let display_icon = if view.view.display == PageDisplay::Single { \"file-text\" } else { \"columns-2\" };\n    let display = ui\n        .allocate_ui_with_layout(egui::vec2(ui.available_width(), 0.0), egui::Layout::top_down(egui::Align::Center), |ui| {\n            IconButton::new(IconId::new(display_icon)).label(\"Page display\").popup(PopupKind::Menu).show(ui)\n        })\n        .inner;",
            ),
            (
                "    if rail_on_right {\n        IconButton::command(IconId::new(\"panel_left\"), \"view.rail.left\").show(ui);\n    } else {\n        IconButton::command(IconId::new(\"panel_right\"), \"view.rail.right\").show(ui);\n    }",
                "    let (rail_icon, rail_cmd) = if rail_on_right { (\"panel_left\", \"view.rail.left\") } else { (\"panel_right\", \"view.rail.right\") };\n    center_item(ui, &mut |ui| {\n        IconButton::command(IconId::new(rail_icon), rail_cmd).show(ui);\n    });",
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


CRAFT_LIBS_PATCHES: list[tuple[str, list[tuple[str, str]]]] = [
    (
        "crates/ui-panels/src/docking/group.rs",
        [
            (
                "        let flow = craft_behavior::Flow::new(slot, cx.flow.is_rtl());\n        let (band, rest) = flow.take_start(grip_width(cx.tokens));\n        let sense = if self.movable { Sense::CLICK | Sense::DRAG | Sense::FOCUS } else { Sense::CLICK | Sense::FOCUS };\n        let _ = cx.header_part(HeaderEdge::End, GRIP, band).sense(sense).focusable();\n        if self.shows_menu_button() {\n            // An icon button is square: its side is the slot's room past the band and the gap.\n            let side = (slot.width() - grip_width(cx.tokens) - cx.tokens.space.gap.item).max(0.0);\n            let end = rest.take_end(side).0;\n            let button = Rect::from_min_size(egui::Pos2::new(end.left(), slot.top()), Vec2::new(end.width(), side.min(slot.height())));\n            let _ = cx\n                .header_part(HeaderEdge::End, MENU, button)\n                .sense(Sense::CLICK | Sense::FOCUS)\n                .focusable()\n                .toggles(\"panel_menu\")\n                .tooltip(words.panel_menu.clone());\n        }",
                "        let flow = craft_behavior::Flow::new(slot, cx.flow.is_rtl());\n        if self.titled {\n            if self.shows_menu_button() {\n                let side = slot.width().min(slot.height()).max(0.0);\n                let button = Rect::from_min_size(egui::Pos2::new(slot.left(), slot.top()), Vec2::new(slot.width(), side));\n                let _ = cx\n                    .header_part(HeaderEdge::End, MENU, button)\n                    .sense(Sense::CLICK | Sense::FOCUS)\n                    .focusable()\n                    .toggles(\"panel_menu\")\n                    .tooltip(words.panel_menu.clone());\n            }\n            return;\n        }\n        let (band, rest) = flow.take_start(grip_width(cx.tokens));\n        let sense = if self.movable { Sense::CLICK | Sense::DRAG | Sense::FOCUS } else { Sense::CLICK | Sense::FOCUS };\n        let _ = cx.header_part(HeaderEdge::End, GRIP, band).sense(sense).focusable();\n        if self.shows_menu_button() {\n            // An icon button is square: its side is the slot's room past the band and the gap.\n            let side = (slot.width() - grip_width(cx.tokens) - cx.tokens.space.gap.item).max(0.0);\n            let end = rest.take_end(side).0;\n            let button = Rect::from_min_size(egui::Pos2::new(end.left(), slot.top()), Vec2::new(end.width(), side.min(slot.height())));\n            let _ = cx\n                .header_part(HeaderEdge::End, MENU, button)\n                .sense(Sense::CLICK | Sense::FOCUS)\n                .focusable()\n                .toggles(\"panel_menu\")\n                .tooltip(words.panel_menu.clone());\n        }",
            ),
            (
                "    fn header_parts(&self, cx: &MeasureCx<'_, Self>) -> HeaderParts {\n        let band = grip_width(cx.tokens);\n        let button = if self.shows_menu_button() {\n            cx.tokens.space.gap.item + cx.face(Self::menu_face(cx.words::<DockWords>().panel_menu.clone())).x\n        } else {\n            0.0\n        };\n        HeaderParts::NONE.end(band + button)\n    }",
                "    fn header_parts(&self, cx: &MeasureCx<'_, Self>) -> HeaderParts {\n        let button = if self.shows_menu_button() {\n            cx.tokens.space.gap.item + cx.face(Self::menu_face(cx.words::<DockWords>().panel_menu.clone())).x\n        } else {\n            0.0\n        };\n        if self.titled {\n            return if self.shows_menu_button() {\n                HeaderParts::NONE.end((button - cx.tokens.space.gap.item).max(0.0))\n            } else {\n                HeaderParts::NONE\n            };\n        }\n        let band = grip_width(cx.tokens);\n        HeaderParts::NONE.end(band + button)\n    }",
            ),
            (
                "                if titled && let Some(panel) = shown {\n                    Text::new(panel.title.clone()).role(TypeRole::Title).show(ui);\n                    if let Some(count) = panel.count {\n                        let count = env.format().integer(u64::try_from(count).unwrap_or(u64::MAX));\n                        Text::new(count).role(TypeRole::Caption).shade(Shade::Faint).show(ui);\n                    }\n                }\n                if let Some(hook) = extra.as_mut() {\n                    hook.run(ui, cx);\n                }\n                if titled {\n                    let close_name = cx.words::<DockWords>().close_panel.clone();\n                    if let Some(panel) = shown.filter(|panel| self.closable && panel.closable) {\n                        let name = Label::from(close_name.fill(&[(\"name\", panel.title.as_str())]));\n                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {\n                            if crate::contract::clicked(&IconButton::new(IconId::new(\"close\")).size(ControlSize::Sm).label(name).show(ui)) {\n                                sent.push(TabEvent::Closed(panel.key));\n                            }\n                        });\n                    }",
                "                if titled && let Some(panel) = shown {\n                    ui.add_space(env.tokens.space.pad.regular);\n                    Text::new(panel.title.clone()).role(TypeRole::Title).show(ui);\n                    if let Some(count) = panel.count {\n                        let count = env.format().integer(u64::try_from(count).unwrap_or(u64::MAX));\n                        Text::new(count).role(TypeRole::Caption).shade(Shade::Faint).show(ui);\n                    }\n                }\n                if let Some(hook) = extra.as_mut() {\n                    hook.run(ui, cx);\n                }\n                if titled {\n                    let close_name = cx.words::<DockWords>().close_panel.clone();\n                    if let Some(panel) = shown.filter(|panel| self.closable && panel.closable) {\n                        let name = Label::from(close_name.fill(&[(\"name\", panel.title.as_str())]));\n                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {\n                            ui.add_space(env.tokens.space.pad.control);\n                            if crate::contract::clicked(&IconButton::new(IconId::new(\"close\")).size(ControlSize::Sm).label(name).show(ui)) {\n                                sent.push(TabEvent::Closed(panel.key));\n                            }\n                        });\n                    }",
            ),
        ],
    ),
    (
        "crates/ui-panels/src/docking/dock_column.rs",
        [
            (
                "            let plan = column_plan(column, spec, body.rect, own, &sizes, drags);\n            if own == ColumnBar::Own {\n                let band = bar_band(ui, plan.bar, edge);\n                *shown = show_bar(ui, band, true, auto_collapse, arrow, false, column_grip(column, spec, body));\n            }",
                "            let show_column_bar = own == ColumnBar::Own && (arrow.shown() || column.groups.len() > 1);\n            let plan = column_plan(column, spec, body.rect, if show_column_bar { own } else { ColumnBar::Window }, &sizes, drags);\n            if show_column_bar {\n                let band = bar_band(ui, plan.bar, edge);\n                *shown = show_bar(ui, band, true, auto_collapse, arrow, false, column_grip(column, spec, body));\n            }",
            ),
            (
                "        let sizes = cx.style.sizes;\n        let plan = column_plan(self.column, self.spec, rect, self.bar, &sizes, |_, _| None);\n        if self.bar == ColumnBar::Own && self.arrow.shown() {",
                "        let sizes = cx.style.sizes;\n        let show_column_bar = self.bar == ColumnBar::Own && (self.arrow.shown() || self.column.groups.len() > 1);\n        let plan = column_plan(self.column, self.spec, rect, if show_column_bar { self.bar } else { ColumnBar::Window }, &sizes, |_, _| None);\n        if show_column_bar && self.arrow.shown() {",
            ),
            (
                "        let own = self.bar == ColumnBar::Own;\n        self.collapse = own && self.arrow.shown() && cx.part_activated(CHEVRON).is_some();\n        let Some(base) = self.laid.take() else { return };\n        let mut plan = column_plan(self.column, self.spec, rect, self.bar, &sizes, |key, divider| divider::pointer(cx, DIVIDER, key, divider));",
                "        let own = self.bar == ColumnBar::Own;\n        let show_column_bar = own && (self.arrow.shown() || self.column.groups.len() > 1);\n        self.collapse = show_column_bar && self.arrow.shown() && cx.part_activated(CHEVRON).is_some();\n        let Some(base) = self.laid.take() else { return };\n        let mut plan = column_plan(self.column, self.spec, rect, if show_column_bar { self.bar } else { ColumnBar::Window }, &sizes, |key, divider| divider::pointer(cx, DIVIDER, key, divider));",
            ),
            (
                "        if self.bar == ColumnBar::Own {\n            ui.draw().surface(plan.bar, SurfaceKind::Background, Corners::None);\n            if self.arrow.shown() {\n                paint_chevron(ui, self.edge, self.arrow, true, cx.flow.is_rtl(), &cx.words::<DockWords>());\n            }\n        }",
                "        if self.bar == ColumnBar::Own && (self.arrow.shown() || self.column.groups.len() > 1) {\n            ui.draw().surface(plan.bar, SurfaceKind::Background, Corners::None);\n            if self.arrow.shown() {\n                paint_chevron(ui, self.edge, self.arrow, true, cx.flow.is_rtl(), &cx.words::<DockWords>());\n            }\n        }",
            ),
        ],
    ),
    (
        "crates/ui-widgets/src/menu/popup.rs",
        [
            (
                "            .scroll(Scroll::vertical().strips())\n            .mount(Mount::Layer(layer(false)));",
                "            .scroll(Scroll::vertical())\n            .mount(Mount::Layer(layer(false)));",
            ),
            (
                "            .scroll(Scroll::vertical().strips());",
                "            .scroll(Scroll::vertical());",
            ),
        ],
    ),
]


def find_craft_libs_checkout() -> pathlib.Path | None:
    cargo_home = pathlib.Path(os.environ.get("CARGO_HOME", pathlib.Path.home() / ".cargo"))
    matches = sorted(glob.glob(str(cargo_home / "git" / "checkouts" / "craft-libs-*" / "0a6e42b*")))
    return pathlib.Path(matches[-1]) if matches else None


def apply_pairs(base: pathlib.Path, entries: list[tuple[str, list[tuple[str, str]]]], revert: bool, dry_run: bool, report: list[str], prefix: str = "") -> bool:
    missing = False
    for rel, pairs in entries:
        path = base / rel
        tag = f"{prefix}{rel}"
        if not path.exists():
            report.append(f"{tag}: FILE NOT FOUND")
            missing = True
            continue
        text = path.read_bytes().decode("utf-8")
        for old, new in pairs:
            src, dst = (new, old) if revert else (old, new)
            count = text.count(src)
            report.append(f"{tag}: {count} match(es) for {src[:64]!r}")
            if count == 0:
                missing = True
            text = text.replace(src, dst)
        if not dry_run:
            path.write_bytes(text.encode("utf-8"))
    return missing


def clean_craft_libs_artifacts(root: pathlib.Path) -> None:
    manifest = str(root / "bridge" / "Cargo.toml")
    pkgs = ["-p", "craft-ui-panels", "-p", "craft-ui-widgets"]
    subprocess.run(["cargo", "clean", "--manifest-path", manifest, *pkgs], check=False)
    subprocess.run(["cargo", "clean", "--manifest-path", manifest, "--release", *pkgs], check=False)


def run(root: pathlib.Path, revert: bool, dry_run: bool) -> int:
    report: list[str] = []
    missing = apply_pairs(root, PATCHES, revert=revert, dry_run=dry_run, report=report)

    craft_libs = find_craft_libs_checkout()
    if craft_libs is None and not dry_run and not revert:
        subprocess.run(["cargo", "fetch", "--manifest-path", str(root / "bridge" / "Cargo.toml")], check=False)
        craft_libs = find_craft_libs_checkout()

    if craft_libs is not None:
        if apply_pairs(craft_libs, CRAFT_LIBS_PATCHES, revert=revert, dry_run=dry_run, report=report, prefix="[craft-libs] "):
            missing = True
        if not dry_run:
            clean_craft_libs_artifacts(root)
    else:
        report.append("[craft-libs] checkout not found (skipping)")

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

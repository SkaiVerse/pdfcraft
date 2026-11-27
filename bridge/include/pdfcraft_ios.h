#ifndef PDFCRAFT_IOS_H
#define PDFCRAFT_IOS_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct PdfCraftCallbacks {
    void *user;
    void (*open_files)(void *user, int32_t multiple, int32_t allow_images);
    void (*save_file)(void *user, const char *name, const uint8_t *data, size_t len, int32_t save_as);
    int32_t (*write_file)(void *user, const char *path, const uint8_t *data, size_t len);
    void (*open_url)(void *user, const char *url);
    void (*copy_text)(void *user, const char *text);
    void (*print_pdf)(void *user, const uint8_t *data, size_t len);
} PdfCraftCallbacks;

const char *pdfcraft_ios_version(void);
void pdfcraft_ios_init_logging(void);

void *pdfcraft_ios_create(void *layer, uint32_t width_px, uint32_t height_px, float scale, PdfCraftCallbacks cb);
void pdfcraft_ios_destroy(void *handle);
void pdfcraft_ios_resize(void *handle, uint32_t width_px, uint32_t height_px, float scale);
void pdfcraft_ios_set_ui_scale(void *handle, float scale);
uint32_t pdfcraft_ios_cursor_icon(void *handle);
void pdfcraft_ios_set_dark(void *handle, int32_t dark);
void pdfcraft_ios_set_focused(void *handle, int32_t focused);

/// Called every display refresh. Bit 0 = frame drawn, bit 1 = wants on-screen keyboard.
int32_t pdfcraft_ios_frame(void *handle);
void pdfcraft_ios_save_state(void *handle);
void pdfcraft_ios_memory_warning(void *handle);

void pdfcraft_ios_pointer_moved(void *handle, float x, float y);
void pdfcraft_ios_pointer_gone(void *handle);
void pdfcraft_ios_pointer_button(void *handle, float x, float y, int32_t button, int32_t pressed, uint32_t mods);
void pdfcraft_ios_scroll(void *handle, float dx, float dy, uint32_t mods, int32_t by_lines);
void pdfcraft_ios_pinch(void *handle, float factor);
void pdfcraft_ios_zoom(void *handle, float factor, float x, float y);
void pdfcraft_ios_rotate_view(void *handle, int32_t clockwise);
/// Returns 1 if (x, y) lies on the active PDF canvas (not covered by UI panels/modals), else 0.
int32_t pdfcraft_ios_over_canvas(void *handle, float x, float y);
/// Single-finger touch arbitration; phase: 0 = begin, 1 = move, 2 = end, 3 = cancel.
void pdfcraft_ios_finger(void *handle, int32_t phase, float x, float y, uint32_t mods);
/// Synthesizes a secondary (right-mouse) click at (x, y) for touch long-press.
void pdfcraft_ios_long_press(void *handle, float x, float y);
/// Apple Pencil input; phase: 0 = begin, 1 = move (240 Hz coalesced), 2 = end, 3 = cancel.
void pdfcraft_ios_pen(void *handle, int32_t phase, float x, float y, float force, float tx, float ty, float roll, uint32_t mods);
void pdfcraft_ios_pen_hover(void *handle, float x, float y, float tx, float ty, float roll);
void pdfcraft_ios_pen_hover_end(void *handle);
void pdfcraft_ios_run_command(void *handle, const char *command);
void pdfcraft_ios_toggle_eraser(void *handle);
/// kind: 0 = finger, 1 = pencil; phase: 0 = start, 1 = move, 2 = end, 3 = cancel.
void pdfcraft_ios_touch(void *handle, int32_t kind, uint64_t touch_id, int32_t phase, float x, float y, float force, uint32_t mods);

void pdfcraft_ios_mods(void *handle, uint32_t mods);
void pdfcraft_ios_key(void *handle, uint32_t hid, int32_t pressed, int32_t repeat, uint32_t mods);
void pdfcraft_ios_text(void *handle, const char *utf8);
/// action: 0 = copy, 1 = cut, 2 = paste.
void pdfcraft_ios_clipboard_action(void *handle, int32_t action, const char *utf8_or_null);

void pdfcraft_ios_dialog_file(void *handle, const char *name, const uint8_t *data, size_t len);
void pdfcraft_ios_dialog_path(void *handle, const char *path);
void pdfcraft_ios_dialog_end(void *handle, int32_t ok);
void pdfcraft_ios_open_bytes(void *handle, const char *name, const uint8_t *data, size_t len);
void pdfcraft_ios_open_path(void *handle, const char *path);
void pdfcraft_ios_rescan_fonts(void *handle);

#ifdef __cplusplus
}
#endif

#endif /* PDFCRAFT_IOS_H */

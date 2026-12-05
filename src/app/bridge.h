#ifndef ATTYX_BRIDGE_H
#define ATTYX_BRIDGE_H

#include <stdint.h>

#define ATTYX_REX_ICON 0xF0000
void attyx_rasterize_rex_icon(uint8_t* pixels, int width, int height);

#define ATTYX_MAX_ROWS 256
#define ATTYX_MAX_COLS 512

typedef struct {
    uint32_t character;
    uint32_t combining[2]; // combining marks (0 = none)
    uint8_t fg_r, fg_g, fg_b;
    uint8_t bg_r, bg_g, bg_b;
    uint8_t flags; // bit 0 = bold, bit 1 = underline, bit 2 = default bg (apply opacity), bit 3 = dim, bit 4 = italic, bit 5 = strikethrough
    uint32_t link_id; // hyperlink ID (0 = none), maps to engine's link table
} AttyxCell;

// Blocks until the window is closed. Reads cells each frame (live).
void attyx_run(AttyxCell* cells, int cols, int rows);

// Update cursor position (called from PTY thread).
void attyx_set_cursor(int row, int col);
extern volatile int g_cursor_row;
extern volatile int g_cursor_col;

// Number of grid rows to shift terminal content down (for search bar padding).
// Overlays are NOT shifted — they render at the original offY.
extern volatile int g_grid_top_offset;
extern volatile int g_grid_bottom_offset;
// Number of grid columns reserved on each side for the vertical tab bar.
// When non-zero, the engine grid is narrower than the window grid and
// content is shifted right by g_grid_left_offset cells.  Overlays are NOT
// shifted — they render at the original offX.
extern volatile int g_grid_left_offset;
extern volatile int g_grid_right_offset;
extern volatile int g_statusbar_visible;
extern volatile int g_statusbar_position; // 0=top, 1=bottom
extern volatile int g_tab_bar_visible;
extern volatile int g_tab_side; // 0=top (default), 1=left, 2=right
// User-resized side bar width in cells. 0 = use built-in default.
// Written by the input thread during a sidebar drag.
extern volatile int g_tab_side_width;

// Spawn a new attyx window (new instance via NSWorkspace, or fork for Linux/dev).
void attyx_spawn_new_window(void);

// Signal the window to close (called from PTY thread on child exit).
void attyx_request_quit(void);

// Clean up IPC sockets and resources before exit.
// Called from applicationWillTerminate on macOS, where [NSApp terminate:]
// calls exit() and Zig defer blocks never run.
void attyx_cleanup(void);

// Check if the window has been closed (polled by PTY thread).
int attyx_should_quit(void);

// Send keyboard input to the PTY (called from main/Cocoa thread).
// Implemented in Zig (terminal.zig).
void attyx_send_input(const uint8_t* bytes, int len);
void attyx_paste(const uint8_t* bytes, int len);

// Clear screen and scrollback (Cmd+K / Ctrl+Shift+K).
// Signals the PTY thread to clear the engine state directly and send
// a form feed to the shell for prompt redraw.
void attyx_clear_screen(void);

// Copy text to system clipboard (callable from any thread).
void attyx_clipboard_copy(const char* text, int len);

// Copy the current mouse selection to clipboard (scrollback-aware).
void attyx_copy_selection(void);

// Handle a key event from the platform layer. Encodes using xterm or Kitty
// protocol depending on terminal state, then writes to PTY.
// key: KeyCode enum value, mods: modifier bitmask (bit0=shift,1=alt,2=ctrl,3=super),
// event_type: 1=press,2=repeat,3=release, codepoint: Unicode codepoint (for KeyCode.codepoint)
void attyx_handle_key(uint16_t key, uint8_t mods, uint8_t event_type, uint32_t codepoint);

// Update terminal mode flags (called from PTY thread after engine.feed).
void attyx_set_mode_flags(int bracketed_paste, int cursor_keys_app);

// Update mouse mode flags (called from PTY thread after engine.feed).
// tracking: 0=off, 1=x10, 2=button_event, 3=any_event
// sgr: 1 if SGR 1006 encoding is enabled
void attyx_set_mouse_mode(int tracking, int sgr);

// Mark rows dirty (atomic OR). Called from PTY thread; renderer reads + clears.
// dirty is a 4-element uint64_t array (256-row bitset).
void attyx_set_dirty(const uint64_t dirty[4]);

// Update the active grid dimensions (called from PTY thread after resize).
void attyx_set_grid_size(int cols, int rows);

// Check for a pending resize request from the renderer (window resize).
// Returns 1 if a resize is pending (writing new dimensions into out_rows/out_cols),
// 0 otherwise. Called from PTY thread.
int attyx_check_resize(int* out_rows, int* out_cols);

// Seqlock for cell buffer: PTY thread calls begin/end around cell updates.
// Renderer checks the generation to detect torn reads.
void attyx_begin_cell_update(void);
void attyx_end_cell_update(void);

// Viewport scrollback: 0 = pinned to bottom (live screen), >0 = scrolled up.
// Called from main thread (scroll wheel / keyboard); PTY thread reads and bumps.
extern volatile int g_viewport_offset;
extern volatile int g_scrollback_count;
extern volatile int g_alt_screen;

// Adjust viewport offset by delta lines. Clamps to [0, g_scrollback_count].
// Marks all rows dirty so the renderer redraws.
void attyx_scroll_viewport(int delta);

// Route a wheel-scroll delta to the pane under the cursor. (col, row) are in
// engine-column / grid-row space (the split-click convention); the PTY thread
// subtracts the top offset and resolves the pane via the split layout.
void attyx_scroll_at(int col, int row, int delta);

// Mark all rows dirty (used after viewport changes).
void attyx_mark_all_dirty(void);

// Force the renderer to rebuild all vertex buffers on the next frame,
// ignoring incremental dirty tracking.  Set by PTY thread on tab switch;
// cleared by the renderer after one full redraw.
extern volatile int g_renderer_full_redraw;

// Clear URL hover state (link underline). Called on tab/pane switch.
void attyx_clear_hover(void);

// Selection bounds (viewport-relative, 0-indexed). -1 = no selection.
extern volatile int g_sel_start_row, g_sel_start_col;
extern volatile int g_sel_end_row, g_sel_end_col;
extern volatile int g_sel_active;
extern volatile int g_sel_block;        // 1 = rectangular (block) selection

// Cell buffer pointer (set by attyx_run, read by renderer and input threads)
extern AttyxCell* g_cells;

// ---------------------------------------------------------------------------
// Copy/Visual mode (keyboard-driven selection, tmux-style)
// ---------------------------------------------------------------------------
extern volatile int g_copy_mode;        // 0=off,1=nav,2=vchar,3=vline,4=vblock
extern volatile int g_copy_cursor_row;  // visual cursor row (viewport-relative)
extern volatile int g_copy_cursor_col;  // visual cursor col
void attyx_copy_mode_enter(void);
uint8_t attyx_copy_mode_key(uint16_t key, uint8_t mods, uint32_t codepoint);
void attyx_copy_mode_exit(int keep_selection);
extern volatile int g_copy_search_active;   // 1 while search input is open
extern volatile int g_copy_search_dir;      // 1=forward(/), -1=backward(?)
extern volatile uint8_t g_copy_search_buf[128];
extern volatile int g_copy_search_len;
extern volatile int g_copy_search_dirty;    // 1 = statusbar needs refresh for search

// Per-row soft-wrap flag (viewport-relative, updated inside seqlock).
// 1 = row was soft-wrapped (auto-wrap at right edge), 0 = hard newline.
extern volatile uint8_t g_row_wrapped[ATTYX_MAX_ROWS];

// Kitty keyboard protocol flags (written by PTY thread, read by main thread).
extern volatile int g_kitty_kbd_flags;

// Cursor shape and visibility (written by PTY thread, read by renderer).
// shape: 0=blinking_block, 1=steady_block, 2=blinking_underline,
//        3=steady_underline, 4=blinking_bar, 5=steady_bar
extern volatile int g_cursor_shape;
extern volatile int g_cursor_visible;   // 1=visible, 0=hidden
extern volatile int g_cursor_trail;     // 1=trail enabled, 0=disabled
extern volatile int g_font_ligatures;   // 1=ligatures enabled, 0=disabled

// Window title (written by PTY thread, read by renderer).
#define ATTYX_TITLE_MAX 256
extern char          g_title_buf[ATTYX_TITLE_MAX];
extern volatile int  g_title_len;
extern volatile int  g_title_changed;   // set to 1 by PTY thread; renderer clears to 0

// Hyperlink URI lookup (implemented in Zig, called from renderer thread).
// Copies the URI for the given link_id into buf. Returns byte count, or 0 if not found.
int attyx_get_link_uri(uint32_t link_id, char* buf, int buf_len);

// IME composition state (written by main/Cocoa thread, read by renderer).
#define ATTYX_IME_MAX_BYTES 256

extern volatile int  g_ime_composing;      // 1 while IME preedit is active
extern volatile int  g_ime_cursor_index;   // byte offset of caret within preedit (-1 = end)
extern volatile int  g_ime_anchor_row;     // grid row where composition started
extern volatile int  g_ime_anchor_col;     // grid col where composition started
extern char          g_ime_preedit[ATTYX_IME_MAX_BYTES]; // current preedit UTF-8 (not volatile — guarded by g_ime_composing)
extern volatile int  g_ime_preedit_len;    // byte length of preedit text

// ---------------------------------------------------------------------------
// Font config (written by Zig at startup, read by renderer)
// ---------------------------------------------------------------------------

#define ATTYX_FONT_FAMILY_MAX 128
extern char          g_font_family[ATTYX_FONT_FAMILY_MAX];
extern volatile int  g_font_family_len;
extern volatile int  g_font_size;       // points
extern volatile int  g_default_font_size; // config default (for Cmd+0 reset)
extern volatile int  g_cell_width;      // 0=auto, >0=fixed pts, <0=(-N)% of font-derived
extern volatile int  g_cell_height;     // 0=auto, >0=fixed pts, <0=(-N)% of font-derived

#define ATTYX_FONT_FALLBACK_MAX 8
extern char          g_font_fallback[ATTYX_FONT_FALLBACK_MAX][ATTYX_FONT_FAMILY_MAX];
extern volatile int  g_font_fallback_count;

// ---------------------------------------------------------------------------
// In-terminal search state
// ---------------------------------------------------------------------------

#define ATTYX_SEARCH_QUERY_MAX 256
#define ATTYX_SEARCH_VIS_MAX   512

typedef struct { int row; int col_start; int col_end; } AttyxSearchVis;

// UI thread -> PTY thread
extern char          g_search_query[ATTYX_SEARCH_QUERY_MAX];
extern volatile int  g_search_query_len;
extern volatile int  g_search_active;       // 1 = search bar open
extern volatile int  g_search_gen;          // bumped on each query change

// Navigation: UI thread atomically adds +1 (next) or -1 (prev); PTY thread
// atomically reads-and-resets to 0 after processing.
extern volatile int  g_search_nav_delta;

// PTY thread -> UI thread (results for rendering)
extern volatile int  g_search_total;        // total match count
extern volatile int  g_search_current;      // 0-based current match index
extern AttyxSearchVis g_search_vis[ATTYX_SEARCH_VIS_MAX];
extern volatile int  g_search_vis_count;    // matches visible in viewport
extern volatile int  g_search_cur_vis_row;  // viewport-row of current match (-1 = off-screen)
extern volatile int  g_search_cur_vis_cs;   // current match col_start (viewport)
extern volatile int  g_search_cur_vis_ce;   // current match col_end (viewport)

// Grid-based search input: input thread -> PTY thread (Zig-side)
void attyx_search_insert_char(uint32_t codepoint);
void attyx_search_cmd(int cmd);  // 1=backspace 2=delete 3=left 4=right 5=home 6=end 7=dismiss 8=next 9=prev

// AI edit prompt input: input thread -> PTY thread (Zig-side)
extern volatile int g_ai_prompt_active;  // 1 = AI edit prompt has focus (Zig-owned)
void attyx_ai_prompt_insert_char(uint32_t codepoint);
void attyx_ai_prompt_cmd(int cmd);  // 1=backspace 2=delete 3=left 4=right 5=home 6=end 7=cancel 8=submit

// Command palette: input thread -> PTY thread (Zig-side)
extern volatile int g_command_palette_active;  // 1 = command palette overlay has focus
void attyx_toggle_command_palette(void);

// Theme picker: input thread -> PTY thread (Zig-side)
extern volatile int g_theme_picker_active;  // 1 = theme picker overlay has focus
void attyx_toggle_theme_picker(void);

// Shell picker: input thread -> PTY thread (Zig-side)
extern volatile int g_shell_picker_active;  // 1 = shell picker overlay has focus
void attyx_toggle_shell_picker(void);

// Tab picker: input thread -> PTY thread (Zig-side)
extern volatile int g_tab_picker_active;  // 1 = tab picker overlay has focus
void attyx_toggle_tab_picker(void);

// Agent dashboard: token/cost/context overlay
extern volatile int g_agent_dashboard_active;  // 1 = dashboard overlay is open
void attyx_toggle_agent_dashboard(void);

// Move-tab-to-session: reuses the session picker overlay in "move" mode
void attyx_toggle_move_to_session(void);

// Session picker input: input thread -> PTY thread (Zig-side)
extern volatile int g_session_picker_active;  // 1 = session picker overlay has focus
void attyx_picker_insert_char(uint32_t codepoint);
void attyx_picker_cmd(int cmd);  // 1=bs 7=esc 8=enter 9=up 10=down 11=ctrl_r 12=ctrl_x 13=ctrl_u 14=ctrl_d 15=ctrl_w

// ---------------------------------------------------------------------------
// Config reload
// ---------------------------------------------------------------------------

// Set to 1 (atomically) to trigger a config reload on the next PTY thread tick.
// Also written by SIGUSR1 handler. Read-and-reset by PTY thread.
extern volatile int g_needs_reload_config;

// Set g_needs_reload_config = 1. Safe to call from any thread (signal-safe).
// Implemented in Zig (terminal.zig).
void attyx_trigger_config_reload(void);

// Set to 1 by PTY thread when font config changes (family, size, fallbacks, cell dims).
// Main render thread reads, rebuilds the glyph cache + resizes window, then clears.
extern volatile int g_needs_font_rebuild;

// Set to 1 by PTY thread when window properties change (opacity, blur, decorations, padding).
// Main render thread reads, applies updates via attyx_apply_window_update(), then clears.
extern volatile int g_needs_window_update;
void attyx_apply_window_update(void);

// ---------------------------------------------------------------------------
// App icon (PNG bytes embedded at build time via @embedFile)
// ---------------------------------------------------------------------------

extern const uint8_t* g_icon_png;
extern int            g_icon_png_len;

extern const uint8_t* g_app_version;
extern int            g_app_version_len;

// ---------------------------------------------------------------------------
// Background transparency and blur (written by Zig at startup)
// ---------------------------------------------------------------------------

extern volatile float g_background_opacity; // 0.0 = transparent, 1.0 = opaque
extern volatile int   g_background_blur;    // >0 = blur enabled (macOS: NSVisualEffectView)
extern volatile int   g_window_decorations; // 1 = show title bar, 0 = hide title bar
extern volatile int   g_window_scrollbar;   // 1 = show scrollbar, 0 = hide scrollbar

// ---------------------------------------------------------------------------
// Theme colors (written by Zig at startup and on config reload)
// ---------------------------------------------------------------------------

// Cursor color components (0–255). g_theme_cursor_r < 0 means "use foreground color".
extern volatile int g_theme_cursor_r;
extern volatile int g_theme_cursor_g;
extern volatile int g_theme_cursor_b;

// Selection highlight background. g_theme_sel_bg_set=0 means use renderer default.
extern volatile int g_theme_sel_bg_set;
extern volatile int g_theme_sel_bg_r;
extern volatile int g_theme_sel_bg_g;
extern volatile int g_theme_sel_bg_b;

// Selection highlight foreground. g_theme_sel_fg_set=0 means use cell foreground.
extern volatile int g_theme_sel_fg_set;
extern volatile int g_theme_sel_fg_r;
extern volatile int g_theme_sel_fg_g;
extern volatile int g_theme_sel_fg_b;

// Theme background color (0–255), used for gap/padding quads.
extern volatile int g_theme_bg_r;
extern volatile int g_theme_bg_g;
extern volatile int g_theme_bg_b;

// Window padding in logical pixels (written by Zig at startup)
extern volatile int g_padding_left;
extern volatile int g_padding_right;
extern volatile int g_padding_top;
extern volatile int g_padding_bottom;

// Cell dimensions in points (written by renderer after glyph cache creation / font rebuild)
extern volatile float g_cell_w_pts;
extern volatile float g_cell_h_pts;

// ---------------------------------------------------------------------------
// Kitty graphics image placements (written by PTY thread inside seqlock,
// read by renderer thread)
// ---------------------------------------------------------------------------

#define ATTYX_MAX_IMAGE_PLACEMENTS 64

typedef struct {
    uint32_t image_id;
    int      row;          // viewport-relative row
    int      col;          // column
    uint32_t img_width;    // full image pixel width
    uint32_t img_height;   // full image pixel height
    uint32_t cell_x_off, cell_y_off; // pixel offsets within the anchor cell
    uint32_t src_x, src_y; // source rect offset in pixels
    uint32_t src_w, src_h; // source rect size (0 = full image)
    uint32_t display_cols; // display width in cells (0 = auto)
    uint32_t display_rows; // display height in cells (0 = auto)
    int32_t  z_index;
    const uint8_t* pixels; // RGBA8 pixel data pointer (valid during seqlock)
} AttyxImagePlacement;

extern AttyxImagePlacement g_image_placements[ATTYX_MAX_IMAGE_PLACEMENTS];
extern volatile int      g_image_placement_count;
extern volatile uint64_t g_image_gen; // bumped when image placements change

// ---------------------------------------------------------------------------
// Overlay system (written by PTY thread inside seqlock, read by renderer)
// ---------------------------------------------------------------------------

#define ATTYX_OVERLAY_MAX_CELLS  8192
#define ATTYX_OVERLAY_MAX_LAYERS 16

typedef struct {
    uint32_t character;
    uint32_t combining[2]; // combining marks (0 = none)
    uint8_t fg_r, fg_g, fg_b;
    uint8_t bg_r, bg_g, bg_b;
    uint8_t bg_alpha;
    uint8_t flags; // bit 0=bold, 1=underline, 3=dim, 4=italic, 5=strikethrough
} AttyxOverlayCell;

typedef struct {
    int visible;
    int col, row;
    int width, height;
    int cell_count;
    int z_order;
    int backdrop_alpha; // 0 = none, >0 = full-screen dim (0-255)
} AttyxOverlayDesc;

extern AttyxOverlayDesc  g_overlay_descs[ATTYX_OVERLAY_MAX_LAYERS];
extern AttyxOverlayCell  g_overlay_cells[ATTYX_OVERLAY_MAX_LAYERS][ATTYX_OVERLAY_MAX_CELLS];
extern volatile int      g_overlay_count;
extern volatile uint32_t g_overlay_gen;

// Hit-test a point against visible overlay layers.
// Returns 1 if (col, row) is inside any visible overlay, 0 otherwise.
// Defined inline to avoid Zig 0.15.2 MIR codegen bug when accessing
// C structs from Zig on Linux x86_64 Debug builds.
static inline int attyx_overlay_hit_test(int col, int row) {
    int count = g_overlay_count;
    if (count <= 0) return 0;
    if (count > ATTYX_OVERLAY_MAX_LAYERS) count = ATTYX_OVERLAY_MAX_LAYERS;
    for (int i = 0; i < count; i++) {
        AttyxOverlayDesc d = g_overlay_descs[i];
        if (d.visible && col >= d.col && col < d.col + d.width &&
            row >= d.row && row < d.row + d.height)
            return 1;
    }
    return 0;
}

void attyx_toggle_debug_overlay(void);

extern volatile int g_toggle_anchor_demo;
void attyx_toggle_anchor_demo(void);

extern volatile int g_toggle_ai_demo;
void attyx_toggle_ai_demo(void);

extern volatile int g_toggle_session_switcher;
void attyx_toggle_session_switcher(void);

extern volatile int g_create_session_direct;
void attyx_create_session_direct(void);

// Overlay interaction (PTY thread -> input thread: read-only signal)
extern volatile int g_overlay_has_actions;

// Overlay interaction commands (input thread -> PTY thread via Zig functions)
void attyx_overlay_esc(void);
void attyx_overlay_tab(void);
void attyx_overlay_shift_tab(void);
void attyx_overlay_enter(void);

// Overlay mouse interaction: returns 1 if click/scroll was consumed by an overlay.
int attyx_overlay_click(int col, int row);
int attyx_overlay_scroll(int col, int row, int delta);

// ---------------------------------------------------------------------------
// Popup terminal (written by PTY thread, read by renderer)
// ---------------------------------------------------------------------------

#define ATTYX_POPUP_MAX_CELLS 16384
#define ATTYX_POPUP_MAX 32

typedef struct {
    int active;
    int col, row;               // grid position (top-left of border)
    int width, height;          // total dims including border
    int inner_cols, inner_rows; // terminal grid inside popup
    int content_col_off;        // inner content column offset within outer rect
    int content_row_off;        // inner content row offset within outer rect
    int cursor_row, cursor_col;
    int cursor_visible;
    int cursor_shape;
} AttyxPopupDesc;

extern AttyxPopupDesc    g_popup_desc;
extern AttyxOverlayCell  g_popup_cells[ATTYX_POPUP_MAX_CELLS];
extern volatile uint32_t g_popup_gen;
extern volatile int      g_popup_active;        // 1 = popup visible, input routed there
extern volatile int      g_popup_trail_active;  // 1 = popup cursor trail animating
extern volatile int      g_popup_mouse_tracking; // popup engine mouse mode (0/1/2/3)
extern volatile int      g_popup_mouse_sgr;      // popup engine SGR 1006 encoding

#define ATTYX_POPUP_MAX_IMAGE_PLACEMENTS 16
extern AttyxImagePlacement g_popup_image_placements[ATTYX_POPUP_MAX_IMAGE_PLACEMENTS];
extern volatile int        g_popup_image_placement_count;

// ---------------------------------------------------------------------------
// Configurable keybindings (implemented in Zig keybinds.zig)
// ---------------------------------------------------------------------------

#define ATTYX_ACTION_NONE      0

// Returns action ID (0 = no match). For send_sequence actions,
// g_keybind_matched_seq/len are set before returning.
uint8_t attyx_keybind_match(uint16_t key, uint8_t mods, uint32_t codepoint);

// Look up the keybind for an action ID. Returns 1 if found, 0 if unbound.
uint8_t attyx_keybind_for_action(uint8_t action_id, uint16_t *out_key, uint8_t *out_mods, uint32_t *out_codepoint);

// Dispatch an action on the pane at the given grid position (for context menus).
void attyx_context_menu_action(uint8_t action_id, int col, int row);

// Sequence result (valid after attyx_keybind_match returns send_sequence)
extern const uint8_t* g_keybind_matched_seq;
extern volatile int    g_keybind_matched_seq_len;

// ---------------------------------------------------------------------------
// Unified action dispatch (implemented in Zig dispatch.zig)
// ---------------------------------------------------------------------------

// Dispatch a keybind action. Returns 1 if consumed, 0 if key should pass through.
uint8_t attyx_dispatch_action(uint8_t action);

// Platform-specific callbacks (implemented in platform_macos.m / platform_linux.c)
void attyx_platform_close_window(void);

// ---------------------------------------------------------------------------
// Globals used by dispatch (defined in platform C files)
// ---------------------------------------------------------------------------

extern volatile int g_mouse_tracking;
extern int g_rows;
extern int g_cols;

// ---------------------------------------------------------------------------
// Native macOS tabs
// ---------------------------------------------------------------------------

extern volatile int g_native_tabs_enabled;    // Zig-owned: 1 = use native window tabs
extern volatile int g_tab_always_show;         // Zig-owned: 1 = show tab bar with 1 tab
extern volatile int g_native_tab_count;        // PTY→main: current tab count
extern volatile int g_native_tab_active;       // PTY→main: current active index

#define ATTYX_NATIVE_TAB_TITLE_MAX 128
extern char g_native_tab_titles[16][ATTYX_NATIVE_TAB_TITLE_MAX]; // Zig-owned
extern volatile int g_native_tab_titles_changed; // Zig-owned: set to 1 when titles updated
extern volatile int g_native_tab_click;          // Zig-owned: main→PTY (-1=none)
extern volatile int g_native_tab_reorder;        // Zig-owned: main→PTY packed (from<<8)|to (-1=none)

// Session dropdown for native tab bar (Zig→main)
#define ATTYX_MAX_SESSIONS 32
#define ATTYX_SESSION_NAME_MAX 64
extern volatile int g_sessions_active;           // 1 when sessions connected
extern volatile int g_session_count;             // number of sessions in list
extern volatile int g_active_session_idx;        // index of current session in list (-1=unknown)
extern uint32_t    g_session_ids[ATTYX_MAX_SESSIONS];
extern char        g_session_names[ATTYX_MAX_SESSIONS][ATTYX_SESSION_NAME_MAX];
extern volatile int g_session_list_changed;      // set to 1 when list updated
extern volatile int g_session_switch_id;         // main→PTY: session ID to switch to (-1=none)

// Tab management (called from input thread via keybind dispatch)
void attyx_tab_action(int action);
void attyx_tab_bar_click(int col, int grid_cols);
void attyx_statusbar_tab_click(int col, int grid_cols);
// Vertical tab bar click: row is the grid row clicked within the side bar.
void attyx_side_tab_click(int row, int grid_rows);

// Sidebar drag-to-resize: input thread reports the user's drag.
// `width` is the desired sidebar width in cells (engine-clamped on the PTY thread).
void attyx_sidebar_drag_start(void);
void attyx_sidebar_drag_update(int width);
void attyx_sidebar_drag_end(void);

// Split pane management (called from input thread via keybind dispatch)
void attyx_split_action(int action);
void attyx_split_click(int col, int row);
extern volatile int g_split_active; // 1 when active tab has >1 pane
// Focused pane rect in grid coordinates (set by PTY thread)
extern volatile int g_pane_rect_row;
extern volatile int g_pane_rect_col;
extern volatile int g_pane_rect_rows;
extern volatile int g_pane_rect_cols;

// Split pane drag resize (called from input thread mouse handlers)
void attyx_split_drag_start(int col, int row);
void attyx_split_drag_update(int col, int row);
void attyx_split_drag_end(void);
extern volatile int g_split_drag_active;    // 1 while drag in progress
extern volatile int g_split_drag_direction; // 0=vertical, 1=horizontal

// Input routing (called from input thread when g_popup_active)
void attyx_popup_send_input(const uint8_t* bytes, int len);
void attyx_popup_handle_key(uint16_t key, uint8_t mods, uint8_t event_type, uint32_t codepoint);
void attyx_popup_toggle(int index);

// ---------------------------------------------------------------------------
// Desktop notifications (OSC 9 / OSC 777)
// ---------------------------------------------------------------------------

void attyx_platform_notify(const char* title, const char* body);

// Agent-status notification carrying the pane's ipc_id (for click-to-focus).
// `force` posts even while the app is active (used for background tabs).
void attyx_platform_notify_agent(const char* title, const char* body, uint32_t ipc_id, int force);

// Drains a pending notification-click focus request (pane ipc_id; 0 = none).
uint32_t attyx_check_focus_request(void);

// ---------------------------------------------------------------------------
// Logging bridge (implemented in terminal.zig / main.zig stub)
// ---------------------------------------------------------------------------

// Levels: 0=err, 1=warn, 2=info, 3=debug, 4=trace
void attyx_log(int level, const char* scope, const char* msg);

#define ATTYX_LOG_ERR(scope, fmt, ...)   do { char _lb[1024]; snprintf(_lb, sizeof(_lb), fmt, ##__VA_ARGS__); attyx_log(0, scope, _lb); } while(0)
#define ATTYX_LOG_WARN(scope, fmt, ...)  do { char _lb[1024]; snprintf(_lb, sizeof(_lb), fmt, ##__VA_ARGS__); attyx_log(1, scope, _lb); } while(0)
#define ATTYX_LOG_INFO(scope, fmt, ...)  do { char _lb[1024]; snprintf(_lb, sizeof(_lb), fmt, ##__VA_ARGS__); attyx_log(2, scope, _lb); } while(0)
#define ATTYX_LOG_DEBUG(scope, fmt, ...) do { char _lb[1024]; snprintf(_lb, sizeof(_lb), fmt, ##__VA_ARGS__); attyx_log(3, scope, _lb); } while(0)
#define ATTYX_LOG_TRACE(scope, fmt, ...) do { char _lb[1024]; snprintf(_lb, sizeof(_lb), fmt, ##__VA_ARGS__); attyx_log(4, scope, _lb); } while(0)

#endif

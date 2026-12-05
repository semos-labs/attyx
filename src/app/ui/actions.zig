const std = @import("std");
const logging = @import("../../logging/log.zig");
const reload = @import("../../config/reload.zig");
const config_mod = @import("../../config/config.zig");
const keybinds_mod = @import("../../config/keybinds.zig");
const platform = @import("../../platform/platform.zig");
const popup_mod = @import("../popup.zig");
const split_layout_mod = @import("../split_layout.zig");
const SplitLayout = split_layout_mod.SplitLayout;
const split_render = @import("../split_render.zig");

const terminal = @import("../terminal.zig");
const PtyThreadCtx = terminal.PtyThreadCtx;
const c = terminal.c;
const publish = @import("publish.zig");
const input = @import("input.zig");
const session_actions = @import("session_actions.zig");
const split_actions_mod = @import("split_actions.zig");
const statusbar = @import("../statusbar.zig");

/// Set by switchActiveTab to force mark_all_dirty on next main-loop render.
pub var g_force_full_redraw: bool = false;
/// Set by switchActiveTab so the next loop does not copy a stale global
/// viewport offset from the previously active pane/session into the new one.
pub var g_skip_viewport_sync_once: bool = false;

/// Re-exports from session_actions (consumed by other modules).
pub const saveSessionLayout = session_actions.saveSessionLayout;
pub const sendActiveFocusPanes = session_actions.sendActiveFocusPanes;

// ---------------------------------------------------------------------------
// Tab lifecycle helpers
// ---------------------------------------------------------------------------

pub fn processTabActions(ctx: *PtyThreadCtx) void {
    const action_raw = @atomicRmw(i32, &input.g_tab_action_request, .Xchg, 0, .seq_cst);
    if (action_raw == 0) return;

    const Action = keybinds_mod.Action;
    const action: Action = @enumFromInt(@as(u8, @intCast(action_raw)));
    if (@import("rex_ui.zig").handleAction(ctx, action)) return;

    switch (action) {
        .tab_new => {
            // Use full terminal dimensions, not the focused pane's engine
            // dimensions — those are split-adjusted when a split is active.
            const rows: u16 = @intCast(@max(1, @as(i32, ctx.grid_rows) - terminal.g_grid_top_offset - terminal.g_grid_bottom_offset));
            const cols: u16 = @intCast(@max(1, @as(i32, ctx.grid_cols) - terminal.g_grid_left_offset - terminal.g_grid_right_offset));
            var osc7_buf: [statusbar.max_output_len]u8 = undefined;
            const resolved = resolveFocusedCwd(ctx, &osc7_buf);
            defer if (resolved.owned) if (resolved.cwd) |cwd| ctx.allocator.free(cwd);

            if (ctx.sessions_enabled) {
                // Session mode: daemon owns the PTY.
                const sc = ctx.session_client orelse return;
                // Prefer xyron (with --ipc) over default shell.
                var xyron_buf: [4200]u8 = undefined;
                const session_shell: ?[]const u8 = if (ctx.xyron_path) |xp|
                    std.fmt.bufPrint(&xyron_buf, "{s} --ipc", .{xp}) catch @as([]const u8, xp)
                else
                    ctx.default_program;
                if (session_shell) |prog| {
                    sc.sendCreatePaneWithShell(rows, cols, resolved.cwd orelse "", prog) catch {
                        logging.err("tabs", "send create_pane failed", .{});
                        return;
                    };
                } else {
                    sc.sendCreatePane(rows, cols, resolved.cwd orelse "") catch {
                        logging.err("tabs", "send create_pane failed", .{});
                        return;
                    };
                }
                const pane_id = sc.waitForPaneCreated(5000) catch |err| {
                    logging.err("tabs", "create daemon pane failed: {}", .{err});
                    return;
                };
                const new_pane = ctx.tab_mgr.addDaemonTab(rows, cols, ctx.applied_scrollback_lines) catch |err| {
                    logging.err("tabs", "addDaemonTab failed: {}", .{err});
                    return;
                };
                new_pane.daemon_pane_id = pane_id;
                // addDaemonTab assigned a placeholder IPC id before the daemon
                // id was known; re-assign now so ipc_id == daemon_pane_id and
                // the cross-session dashboard can target this tab.
                ctx.tab_mgr.assignIpcId(new_pane);
                logging.info("tabs", "new tab: daemon pane {d}", .{pane_id});
            } else {
                // Non-session mode: spawn a local PTY with foreground CWD.
                const cwd_z: ?[:0]u8 = if (resolved.cwd) |d| ctx.allocator.dupeZ(u8, d) catch null else null;
                defer if (cwd_z) |z| ctx.allocator.free(z);
                if (ctx.xyron_path) |xp| {
                    // Xyron: spawn xyron --ipc as the shell
                    const argv: [2][:0]const u8 = .{ xp, "--ipc" };
                    ctx.tab_mgr.addTabWithArgv(rows, cols, &argv, if (cwd_z) |z| z.ptr else null, ctx.applied_scrollback_lines) catch |err| {
                        logging.err("tabs", "addTab with xyron failed: {}", .{err});
                        return;
                    };
                } else if (ctx.default_program) |prog| {
                    const prog_z = ctx.allocator.dupeZ(u8, prog) catch {
                        logging.err("tabs", "alloc program argv failed", .{});
                        return;
                    };
                    defer ctx.allocator.free(prog_z);
                    const argv: [1][:0]const u8 = .{prog_z};
                    ctx.tab_mgr.addTabWithArgv(rows, cols, &argv, if (cwd_z) |z| z.ptr else null, ctx.applied_scrollback_lines) catch |err| {
                        logging.err("tabs", "addTab with program failed: {}", .{err});
                        return;
                    };
                } else {
                    ctx.tab_mgr.addTab(rows, cols, if (cwd_z) |z| z.ptr else null, ctx.applied_scrollback_lines) catch |err| {
                        logging.err("tabs", "addTab failed: {}", .{err});
                        return;
                    };
                }
            }
            publish.updateGridTopOffset(ctx);
            ctx.tab_mgr.activePane().engine.state.theme_colors = publish.themeToEngineColors(&ctx.active_theme);
            switchActiveTab(ctx);
            saveSessionLayout(ctx);
            logging.info("tabs", "new tab {d}/{d}", .{ ctx.tab_mgr.active + 1, ctx.tab_mgr.count });
        },
        .tab_close => {
            if (ctx.tab_mgr.count <= 1) {
                c.attyx_request_quit();
                return;
            }
            // Tell daemon to close all panes in this tab
            if (ctx.session_client) |sc| {
                if (ctx.tab_mgr.tabs[ctx.tab_mgr.active]) |*lay| {
                    var leaves: [split_layout_mod.max_panes]split_layout_mod.LeafEntry = undefined;
                    const lc = lay.collectLeaves(&leaves);
                    for (leaves[0..lc]) |leaf| {
                        if (leaf.pane.daemon_pane_id) |dpid| {
                            sc.sendClosePane(dpid) catch {};
                        }
                    }
                }
            }
            ctx.tab_mgr.closeTab(ctx.tab_mgr.active);
            publish.updateGridTopOffset(ctx);
            switchActiveTab(ctx);
            saveSessionLayout(ctx);
            logging.info("tabs", "closed tab, now {d}", .{ctx.tab_mgr.count});
        },
        .tab_next => {
            if (ctx.tab_mgr.count <= 1) return;
            ctx.tab_mgr.nextTab();
            switchActiveTab(ctx);
            saveSessionLayout(ctx);
            logging.info("tabs", "switched to tab {d}", .{ctx.tab_mgr.active + 1});
        },
        .tab_prev => {
            if (ctx.tab_mgr.count <= 1) return;
            ctx.tab_mgr.prevTab();
            switchActiveTab(ctx);
            saveSessionLayout(ctx);
            logging.info("tabs", "switched to tab {d}", .{ctx.tab_mgr.active + 1});
        },
        .tab_move_left => {
            if (ctx.tab_mgr.count <= 1) return;
            ctx.tab_mgr.moveTabLeft();
            switchActiveTab(ctx);
            saveSessionLayout(ctx);
            logging.info("tabs", "moved tab left to {d}", .{ctx.tab_mgr.active + 1});
        },
        .tab_move_right => {
            if (ctx.tab_mgr.count <= 1) return;
            ctx.tab_mgr.moveTabRight();
            switchActiveTab(ctx);
            saveSessionLayout(ctx);
            logging.info("tabs", "moved tab right to {d}", .{ctx.tab_mgr.active + 1});
        },
        .tab_select_1, .tab_select_2, .tab_select_3,
        .tab_select_4, .tab_select_5, .tab_select_6,
        .tab_select_7, .tab_select_8, .tab_select_9,
        => {
            const idx = @intFromEnum(action) - @intFromEnum(Action.tab_select_1);
            if (idx < ctx.tab_mgr.count and idx != ctx.tab_mgr.active) {
                ctx.tab_mgr.switchTo(idx);
                switchActiveTab(ctx);
                saveSessionLayout(ctx);
                logging.info("tabs", "switched to tab {d}", .{idx + 1});
            }
        },
        else => {},
    }
}

/// Convert a cell/row count to a ratio delta relative to the total dimension.
fn cellsToRatio(cells: u16, total: u16) f32 {
    if (total == 0) return 0.05;
    return @as(f32, @floatFromInt(cells)) / @as(f32, @floatFromInt(total));
}

pub fn processSplitActions(ctx: *PtyThreadCtx) void {
    const action_raw = @atomicRmw(i32, &input.g_split_action_request, .Xchg, 0, .seq_cst);
    if (action_raw == 0) return;
    if (ctx.tab_mgr.count == 0) return;

    const Action = keybinds_mod.Action;
    const action: Action = @enumFromInt(@as(u8, @intCast(action_raw)));
    if (@import("rex_ui.zig").handleAction(ctx, action)) return;
    const layout = ctx.tab_mgr.activeLayout();

    // When zoomed, only allow zoom toggle and pane close
    if (layout.isZoomed()) {
        switch (action) {
            .pane_zoom_toggle => {},
            .pane_close => {},
            else => return,
        }
    }

    switch (action) {
        .split_vertical => {
            doSplit(ctx, layout, .vertical);
        },
        .split_horizontal => {
            doSplit(ctx, layout, .horizontal);
        },
        .pane_close => {
            if (ctx.session_client) |sc|
                if (layout.focusedPane().daemon_pane_id) |dpid| sc.sendClosePane(dpid) catch {};
            const result = layout.closePane(ctx.allocator);
            if (result == .last_pane) {
                if (ctx.tab_mgr.count <= 1) { c.attyx_request_quit(); return; }
                ctx.tab_mgr.closeTab(ctx.tab_mgr.active);
                publish.updateGridTopOffset(ctx);
            } else {
                const pty_rows: u16 = @intCast(@max(1, @as(i32, ctx.grid_rows) - terminal.g_grid_top_offset - terminal.g_grid_bottom_offset));
                const pty_cols: u16 = @intCast(@max(1, @as(i32, ctx.grid_cols) - terminal.g_grid_left_offset - terminal.g_grid_right_offset));
                layout.layout(pty_rows, pty_cols);
                split_actions_mod.notifyPaneSizes(ctx, layout);
                updateSplitActive(ctx);
            }
            switchActiveTab(ctx);
            saveSessionLayout(ctx);
        },
        .pane_focus_up => { layout.navigate(.up); switchActiveTab(ctx); saveSessionLayout(ctx); },
        .pane_focus_down => { layout.navigate(.down); switchActiveTab(ctx); saveSessionLayout(ctx); },
        .pane_focus_left => { layout.navigate(.left); switchActiveTab(ctx); saveSessionLayout(ctx); },
        .pane_focus_right => { layout.navigate(.right); switchActiveTab(ctx); saveSessionLayout(ctx); },
        .pane_resize_left, .pane_resize_right => {
            const pty_rows: u16 = @intCast(@max(1, @as(i32, ctx.grid_rows) - terminal.g_grid_top_offset - terminal.g_grid_bottom_offset));
            const pty_cols: u16 = @intCast(@max(1, @as(i32, ctx.grid_cols) - terminal.g_grid_left_offset - terminal.g_grid_right_offset));
            if (layout.findResizeTarget(.vertical)) |target| {
                const step = cellsToRatio(ctx.split_resize_step, pty_cols);
                const delta: f32 = if (action == .pane_resize_left) -step else step;
                if (layout.resizeNode(target, delta, pty_rows, pty_cols)) {
                    @import("rex_ui.zig").resizeSplit(ctx, target);
                    split_actions_mod.notifyPaneSizes(ctx, layout);
                    switchActiveTab(ctx);
                }
            }
        },
        .pane_resize_up, .pane_resize_down => {
            const pty_rows: u16 = @intCast(@max(1, @as(i32, ctx.grid_rows) - terminal.g_grid_top_offset - terminal.g_grid_bottom_offset));
            const pty_cols: u16 = @intCast(@max(1, @as(i32, ctx.grid_cols) - terminal.g_grid_left_offset - terminal.g_grid_right_offset));
            if (layout.findResizeTarget(.horizontal)) |target| {
                const step = cellsToRatio(ctx.split_resize_step, pty_rows);
                const delta: f32 = if (action == .pane_resize_up) -step else step;
                if (layout.resizeNode(target, delta, pty_rows, pty_cols)) {
                    @import("rex_ui.zig").resizeSplit(ctx, target);
                    split_actions_mod.notifyPaneSizes(ctx, layout);
                    switchActiveTab(ctx);
                }
            }
        },
        .pane_resize_grow, .pane_resize_shrink => {
            const pty_rows: u16 = @intCast(@max(1, @as(i32, ctx.grid_rows) - terminal.g_grid_top_offset - terminal.g_grid_bottom_offset));
            const pty_cols: u16 = @intCast(@max(1, @as(i32, ctx.grid_cols) - terminal.g_grid_left_offset - terminal.g_grid_right_offset));
            if (layout.findSmartResizeTarget()) |target| {
                const total = if (target.direction == .vertical) pty_cols else pty_rows;
                const step = cellsToRatio(ctx.split_resize_step, total);
                // Grow = increase focused pane's share.
                // If focused is first child (left/top), grow means increase ratio.
                // If focused is second child (right/bottom), grow means decrease ratio.
                const sign: f32 = if (target.is_first_child) 1.0 else -1.0;
                const grow_sign: f32 = if (action == .pane_resize_grow) sign else -sign;
                if (layout.resizeNode(target.branch, step * grow_sign, pty_rows, pty_cols)) {
                    @import("rex_ui.zig").resizeSplit(ctx, target.branch);
                    split_actions_mod.notifyPaneSizes(ctx, layout);
                    switchActiveTab(ctx);
                }
            }
        },
        .pane_rotate => {
            layout.rotatePanes();
            const pty_rows: u16 = @intCast(@max(1, @as(i32, ctx.grid_rows) - terminal.g_grid_top_offset - terminal.g_grid_bottom_offset));
            const pty_cols: u16 = @intCast(@max(1, @as(i32, ctx.grid_cols) - terminal.g_grid_left_offset - terminal.g_grid_right_offset));
            layout.layout(pty_rows, pty_cols);
            split_actions_mod.notifyPaneSizes(ctx, layout);
            switchActiveTab(ctx);
        },
        .pane_zoom_toggle => {
            layout.toggleZoom();
            const pty_rows: u16 = @intCast(@max(1, @as(i32, ctx.grid_rows) - terminal.g_grid_top_offset - terminal.g_grid_bottom_offset));
            const pty_cols: u16 = @intCast(@max(1, @as(i32, ctx.grid_cols) - terminal.g_grid_left_offset - terminal.g_grid_right_offset));
            if (layout.isZoomed()) {
                // Resize zoomed pane to fill entire area
                const pane = layout.focusedPane();
                pane.resize(pty_rows, pty_cols);
            } else {
                // Re-layout all panes to their split rects
                layout.layout(pty_rows, pty_cols);
            }
            split_actions_mod.notifyPaneSizes(ctx, layout);
            switchActiveTab(ctx);
        },
        else => {},
    }
}

pub fn processSplitDrag(ctx: *PtyThreadCtx) void {
    if (ctx.tab_mgr.count == 0) return;
    const layout = ctx.tab_mgr.activeLayout();
    const pty_rows: u16 = @intCast(@max(1, @as(i32, ctx.grid_rows) - terminal.g_grid_top_offset - terminal.g_grid_bottom_offset));
    const pty_cols: u16 = @intCast(@max(1, @as(i32, ctx.grid_cols) - terminal.g_grid_left_offset - terminal.g_grid_right_offset));

    if (@atomicRmw(i32, &input.g_split_drag_start_pending, .Xchg, 0, .seq_cst) != 0) {
        const col: u16 = @intCast(@max(0, @atomicLoad(i32, &input.g_split_drag_start_col, .seq_cst)));
        const row_raw = @atomicLoad(i32, &input.g_split_drag_start_row, .seq_cst);
        const row: u16 = @intCast(@max(0, row_raw - terminal.g_grid_top_offset));
        if (layout.separatorAt(row, col)) |branch_idx| {
            input.g_split_drag_branch = branch_idx;
            @atomicStore(i32, &terminal.g_split_drag_active, 1, .seq_cst);
            @atomicStore(i32, &terminal.g_split_drag_direction, switch (layout.pool[branch_idx].direction) {
                .vertical => @as(i32, 0),
                .horizontal => @as(i32, 1),
            }, .seq_cst);
        }
    }

    if (@atomicRmw(i32, &input.g_split_drag_cur_pending, .Xchg, 0, .seq_cst) != 0) {
        const branch_idx = input.g_split_drag_branch;
        if (branch_idx != 0xFF and layout.pool[branch_idx].tag == .branch) {
            const col: u16 = @intCast(@max(0, @atomicLoad(i32, &input.g_split_drag_cur_col, .seq_cst)));
            const row_raw = @atomicLoad(i32, &input.g_split_drag_cur_row, .seq_cst);
            const row: u16 = @intCast(@max(0, row_raw - terminal.g_grid_top_offset));
            const rect = layout.pool[branch_idx].rect;

            const new_ratio: f32 = switch (layout.pool[branch_idx].direction) {
                .vertical => blk: {
                    const available = rect.cols -| layout.gap_h;
                    if (available == 0) break :blk @as(f32, 0.5);
                    const offset: f32 = @floatFromInt(@as(i32, col) - @as(i32, rect.col));
                    break :blk @max(0.05, @min(0.95, offset / @as(f32, @floatFromInt(available))));
                },
                .horizontal => blk: {
                    const available = rect.rows -| layout.gap_v;
                    if (available == 0) break :blk @as(f32, 0.5);
                    const offset: f32 = @floatFromInt(@as(i32, row) - @as(i32, rect.row));
                    break :blk @max(0.05, @min(0.95, offset / @as(f32, @floatFromInt(available))));
                },
            };

            layout.pool[branch_idx].ratio = new_ratio;
            layout.layout(pty_rows, pty_cols);
            // Don't notify daemon during drag — too many resize messages.
            // Daemon gets notified on drag end below.
            switchActiveTab(ctx);
        }
    }

    if (@atomicRmw(i32, &input.g_split_drag_end_pending, .Xchg, 0, .seq_cst) != 0) {
        @import("rex_ui.zig").resizeSplit(ctx, input.g_split_drag_branch);
        // Notify daemon of final pane sizes after drag completes.
        split_actions_mod.notifyPaneSizes(ctx, layout);
        input.g_split_drag_branch = 0xFF;
        @atomicStore(i32, &terminal.g_split_drag_active, 0, .seq_cst);
    }
}

pub const computeSplitGaps = split_actions_mod.computeSplitGaps;

/// Update g_split_active flag based on active tab's pane count.
pub fn updateSplitActive(ctx: *PtyThreadCtx) void {
    const layout = ctx.tab_mgr.activeLayout();
    @atomicStore(i32, &terminal.g_split_active, if (layout.pane_count > 1) @as(i32, 1) else @as(i32, 0), .seq_cst);
}

fn doSplit(ctx: *PtyThreadCtx, layout: *SplitLayout, dir: split_layout_mod.Direction) void {
    split_actions_mod.doSplit(ctx, layout, dir);
}

/// Update global routing pointers and refresh the cell buffer after a tab switch.
pub fn switchActiveTab(ctx: *PtyThreadCtx) void {
    const pane = ctx.tab_mgr.activePane();
    terminal.g_pty_master = pane.pty.master;
    terminal.g_engine = &pane.engine;

    // Clear URL hover state so link underlines don't carry over to the new tab.
    c.attyx_clear_hover();

    // Update active daemon pane ID for input routing
    if (pane.daemon_pane_id) |dpid| {
        terminal.g_active_daemon_pane_id = dpid;
    }

    // In session mode, tell daemon which panes are now visible. In grid-sync,
    // force the active tab to get a fresh snapshot even when the pane is
    // already in the warm all-panes focus set.
    if (ctx.sessions_enabled) {
        if (ctx.session_client) |sc| {
            if (sc.hasGridSync()) {
                session_actions.forceActiveTabGridSnapshot(ctx);
            } else {
                sendActiveFocusPanes(ctx);
            }
        } else {
            sendActiveFocusPanes(ctx);
        }
    }

    updateSplitActive(ctx);

    if (ctx.session_client) |sc| {
        if (sc.hasGridSync() and pane.daemon_pane_id != null and !pane.grid_has_frame) {
            // The daemon snapshot is in flight. Do not paint the blank
            // client-side placeholder engine; keep the previous frame visible
            // until applyGridSnapshot installs a real frame and marks dirty.
            return;
        }
    }

    // Compose the new frame into a scratch buffer first, then swap it into
    // the live render buffer with a single memcpy under the begin/end_cell
    // guard.  Composing off-buffer eliminates two flicker sources: (1) the
    // brief blank frame when we cleared the live buffer to background before
    // re-filling it, and (2) the stride mismatch when fillCells wrote at
    // engine.cols while the renderer reads at g_cols.
    const layout = ctx.tab_mgr.activeLayout();
    const active_scrollback = pane.engine.state.ring.scrollbackCount();
    if (pane.engine.state.viewport_offset > active_scrollback) {
        pane.engine.state.viewport_offset = active_scrollback;
    }
    const grid_cols: u16 = ctx.grid_cols;
    const grid_rows: u16 = ctx.grid_rows;
    const scratch_total: usize = @as(usize, grid_rows) * @as(usize, grid_cols);
    const scratch = ctx.scratch_cells[0..scratch_total];

    var cursor_row: usize = 0;
    var cursor_col: usize = 0;

    const left_off_u16: u16 = @intCast(@max(0, terminal.g_grid_left_offset));
    const right_off_u16: u16 = @intCast(@max(0, terminal.g_grid_right_offset));
    const eng_cols: u16 = grid_cols -| left_off_u16 -| right_off_u16;

    if (layout.pane_count > 1 and !layout.isZoomed()) {
        const pty_rows: u16 = @intCast(@max(1, @as(i32, grid_rows) - terminal.g_grid_top_offset - terminal.g_grid_bottom_offset));
        split_render.fillCellsSplitAt(
            @ptrCast(ctx.scratch_cells),
            layout,
            pty_rows,
            eng_cols,
            grid_cols,
            left_off_u16,
            &ctx.active_theme,
        );
        const rect = layout.pool[layout.focused].rect;
        const eng = &pane.engine;
        const vp_cur = @min(eng.state.viewport_offset, eng.state.ring.scrollbackCount());
        cursor_row = eng.state.cursor.row + vp_cur + rect.row + @as(usize, @intCast(terminal.g_grid_top_offset));
        cursor_col = eng.state.cursor.col + rect.col + left_off_u16;
    } else {
        const bg_cell = publish.bgCell(&ctx.active_theme);
        @memset(scratch, bg_cell);
        const eng = &pane.engine;
        publish.fillCellsStrideAt(scratch, eng, &ctx.active_theme, grid_cols, left_off_u16, null);
        const vp_cur = @min(eng.state.viewport_offset, eng.state.ring.scrollbackCount());
        cursor_row = eng.state.cursor.row + vp_cur + @as(usize, @intCast(terminal.g_grid_top_offset));
        cursor_col = eng.state.cursor.col + left_off_u16;
        eng.state.dirty.clear();
    }

    // Generate overlays/tab bar/statusbar BEFORE the cell-update window so
    // the renderer doesn't observe partially-published overlay buffers
    // alongside the new cells.
    publish.publishImagePlacements(ctx);
    publish.publishState(ctx);
    c.g_viewport_offset = @intCast(publish.ctxEngine(ctx).state.viewport_offset);
    g_skip_viewport_sync_once = true;
    publish.generateTabBar(ctx);
    // NOTE: the statusbar tick used to run here to refresh cwd/git widgets
    // for the new pane before painting the overlay.  Profiling showed it
    // forking subprocesses (git status, etc.) and adding 50–70ms of input
    // latency to every tab switch.  The periodic event-loop tick refreshes
    // the same widgets on the very next iteration (~16ms), so the worst
    // case is one frame of stale data — invisible in practice and
    // dramatically better than the prior synchronous block.
    publish.generateStatusbar(ctx);
    publish.publishNativeTabTitles(ctx);
    publish.publishOverlays(ctx);

    // Atomic swap: between begin/end_cell_update the renderer either sees
    // the prior tab's frame or the next tab's frame in full, never the
    // intermediate cleared-to-bg state.
    c.attyx_begin_cell_update();
    @memcpy(ctx.cells[0..scratch_total], scratch);
    c.attyx_set_cursor(@intCast(cursor_row), @intCast(cursor_col));
    c.attyx_mark_all_dirty();
    // Tell the renderer to rebuild all vertex buffers from scratch on the
    // next frame.  Must be set BEFORE end_cell_update so the renderer sees
    // it on the same frame that observes the new cursor position
    // (suppresses cursor trail).
    c.g_renderer_full_redraw = 1;
    c.attyx_end_cell_update();
    c.attyx_mark_all_dirty();
    g_force_full_redraw = true;
}

// ---------------------------------------------------------------------------
// CWD resolution
// ---------------------------------------------------------------------------

/// Resolve the focused pane's current working directory.
/// Tries platform CWD lookup (local PTY) first, then falls back to the
/// engine's OSC 7 working_directory (works for daemon-backed panes).
/// Returns an allocator-owned slice or a static slice into `osc7_buf`.
/// `owned` is set to true when the caller must free the result.
pub fn resolveFocusedCwd(ctx: *PtyThreadCtx, osc7_buf: *[statusbar.max_output_len]u8) struct { cwd: ?[]const u8, owned: bool } {
    const pane = ctx.tab_mgr.activePane();
    // When xyron is the shell, the PTY foreground process is xyron itself —
    // its cwd is the launch directory, not the user's shell cwd. Xyron reports
    // the real cwd via OSC 7339 cwd_changed, so skip the platform lookup.
    const is_xyron = pane.engine.state.xyron_ipc_socket != null;
    // Local PTY: use platform lookup (handles tmux, fg process, etc.)
    // Skip when altscreen is active — the foreground process (vim, less, etc.)
    // may have a different CWD; prefer the shell's last OSC 7 report instead.
    if (!is_xyron and !pane.engine.state.alt_active and pane.daemon_pane_id == null and pane.pty.master >= 0) {
        if (platform.getForegroundCwd(ctx.allocator, pane.pty.master)) |cwd| {
            logging.info("cwd", "resolved via platform: {s}", .{cwd});
            return .{ .cwd = cwd, .owned = true };
        }
        logging.info("cwd", "platform lookup failed, trying OSC 7 fallback", .{});
    }
    // Daemon-backed pane: use foreground CWD reported by the daemon.
    if (pane.daemon_pane_id != null and pane.daemon_fg_cwd_len > 0) {
        const cwd = pane.daemon_fg_cwd[0..pane.daemon_fg_cwd_len];
        logging.info("cwd", "resolved via daemon fg_cwd: {s}", .{cwd});
        return .{ .cwd = cwd, .owned = false };
    }
    // Fallback: OSC 7 working directory from engine state
    if (pane.engine.state.working_directory) |uri| {
        if (statusbar.parseFileUri(uri, osc7_buf)) |path| {
            logging.info("cwd", "resolved via OSC 7: {s}", .{path});
            return .{ .cwd = path, .owned = false };
        }
    }
    logging.info("cwd", "resolution failed: no platform cwd, no OSC 7 (alt={}, daemon={}, master={})", .{
        pane.engine.state.alt_active,
        pane.daemon_pane_id != null,
        pane.pty.master,
    });
    return .{ .cwd = null, .owned = false };
}

// ---------------------------------------------------------------------------
// Popup lifecycle helpers
// ---------------------------------------------------------------------------

pub fn processPopupToggle(ctx: *PtyThreadCtx) void {
    for (0..ctx.popup_config_count) |i| {
        if (@atomicRmw(i32, &input.g_popup_toggle_request[i], .Xchg, 0, .seq_cst) != 0) {
            logging.info("popup", "processing toggle for index {d}", .{i});
            if (ctx.popup_state) |ps| {
                const same = (ps.config_index == i);
                closePopup(ctx);
                if (same) return;
            }
            const cfg = ctx.popup_configs[i];
            logging.info("popup", "spawning: cmd={s} w={d}% h={d}%", .{ cfg.command, cfg.width_pct, cfg.height_pct });
            const grid_cols: u16 = ctx.grid_cols;
            const grid_rows: u16 = ctx.grid_rows;
            var osc7_buf: [statusbar.max_output_len]u8 = undefined;
            const resolved = resolveFocusedCwd(ctx, &osc7_buf);
            defer if (resolved.owned) if (resolved.cwd) |cwd| ctx.allocator.free(cwd);
            var ps = ctx.allocator.create(popup_mod.PopupState) catch return;
            const main_shell_path = publish.ctxEngine(ctx).state.shell_path;
            ps.* = popup_mod.PopupState.spawn(ctx.allocator, cfg, grid_cols, grid_rows, resolved.cwd, main_shell_path) catch |err| {
                logging.err("popup", "spawn failed: {}", .{err});
                ctx.allocator.destroy(ps);
                return;
            };
            ps.pane.engine.state.theme_colors = publish.themeToEngineColors(&ctx.active_theme);
            ps.config_index = @intCast(i);
            ctx.popup_state = ps;
            terminal.g_popup_pty_master = ps.pane.pty.master;
            terminal.g_popup_engine = &ps.pane.engine;
            @atomicStore(i32, @as(*i32, @ptrCast(@volatileCast(&c.g_popup_active))), 1, .seq_cst);
            ps.publishCells(&ctx.active_theme, cfg);
            ps.publishImagePlacements(cfg);
            return;
        }
    }
}

pub fn closePopup(ctx: *PtyThreadCtx) void {
    const ps = ctx.popup_state orelse return;
    terminal.g_popup_pty_master = -1;
    terminal.g_popup_engine = null;
    @atomicStore(i32, &input.g_popup_dead, 0, .seq_cst);
    ps.deinit();
    ctx.allocator.destroy(ps);
    ctx.popup_state = null;
    popup_mod.clearBridgeState();
}

pub fn handlePopupExit(ctx: *PtyThreadCtx, ps: *popup_mod.PopupState) void {
    ps.pane.pty.waitForExit();
    const code = ps.pane.pty.exitCode() orelse 1;

    var drain_buf: [4096]u8 = undefined;
    while (true) {
        const n = ps.pane.pty.read(&drain_buf) catch break;
        if (n == 0) break;
        ps.feed(drain_buf[0..n]);
        if (ps.pane.engine.state.drainMainInject()) |inject| {
            _ = publish.ctxPty(ctx).writeToPty(inject) catch {};
        }
    }

    logging.info("popup", "exit code={d} stdout_fd={d} alt_active={}", .{
        code, ps.pane.pty.stdout_read_fd, publish.ctxEngine(ctx).state.alt_active,
    });

    // Close on success (0) or user cancellation (130 = 128+SIGINT, 1 = fzf Esc).
    // Only run on_return_cmd for exit code 0 with captured output.
    if (code == 0 or code == 1 or code == 130) {
        if (code == 0) {
            const pcfg = ctx.popup_configs[ps.config_index];
            if (pcfg.on_return_cmd) |cmd| {
                const captured = popup_mod.readCapturedStdout(ctx.allocator, ps.pane.pty.stdout_read_fd);
                if (captured) |text| {
                    logging.info("popup", "on_return_cmd: cmd=\"{s}\" value=\"{s}\" alt={}", .{
                        cmd, text, publish.ctxEngine(ctx).state.alt_active,
                    });
                    defer ctx.allocator.free(text);
                    const use_detached = publish.ctxEngine(ctx).state.alt_active and !pcfg.inject_alt;
                    const is_daemon = ctx.tab_mgr.activePane().daemon_pane_id != null;
                    if (use_detached or is_daemon) {
                        popup_mod.execDetached(ctx.allocator, cmd, text);
                    } else {
                        const full = std.fmt.allocPrint(ctx.allocator, "{s} {s}\r", .{ cmd, text }) catch return;
                        defer ctx.allocator.free(full);
                        publish.ctxEngine(ctx).state.suppress_echo = true;
                        _ = publish.ctxPty(ctx).writeToPty(full) catch {};
                    }
                } else {
                    logging.info("popup", "on_return_cmd: no captured stdout", .{});
                }
            }
        }
        closePopup(ctx);
        return;
    }
    ps.child_exited = true;
    terminal.g_popup_pty_master = -1;
    terminal.g_popup_engine = null;
    @atomicStore(i32, &input.g_popup_dead, 1, .seq_cst);
    const pcfg = ctx.popup_configs[ps.config_index];
    ps.publishCells(&ctx.active_theme, pcfg);
    ps.publishImagePlacements(pcfg);
    logging.info("popup", "command exited with code {d}, keeping popup open (Ctrl-C to close)", .{code});
}

pub fn doReloadConfig(ctx: *PtyThreadCtx) void {
    var new_cfg = reload.loadReloadedConfig(
        ctx.allocator,
        ctx.no_config,
        ctx.config_path,
        ctx.args,
    ) catch |err| {
        logging.err("config", "reload failed: {}", .{err});
        return;
    };
    defer new_cfg.deinit();

    // Cursor (hot)
    if (new_cfg.cursor_shape != ctx.applied_cursor_shape or
        new_cfg.cursor_blink != ctx.applied_cursor_blink)
    {
        publish.ctxEngine(ctx).state.cursor_shape = publish.cursorShapeFromConfig(new_cfg.cursor_shape, new_cfg.cursor_blink);
        ctx.applied_cursor_shape = new_cfg.cursor_shape;
        ctx.applied_cursor_blink = new_cfg.cursor_blink;
    }
    if (new_cfg.cursor_trail != ctx.applied_cursor_trail) {
        c.g_cursor_trail = @intFromBool(new_cfg.cursor_trail);
        ctx.applied_cursor_trail = new_cfg.cursor_trail;
    }
    if (new_cfg.font_ligatures != ctx.applied_font_ligatures) {
        c.g_font_ligatures = @intFromBool(new_cfg.font_ligatures);
        ctx.applied_font_ligatures = new_cfg.font_ligatures;
    }
    terminal.g_macos_option_as_alt = new_cfg.option_as_alt.encode();

    // Scrollback
    if (new_cfg.scrollback_lines != ctx.applied_scrollback_lines) {
        const ring = &publish.ctxEngine(ctx).state.ring;
        ring.resizeScrollback(new_cfg.scrollback_lines) catch |err| {
            logging.err("config", "scrollback resize failed: {}", .{err});
        };
        ctx.applied_scrollback_lines = @intCast(ring.capacity - ring.screen_rows);
        if (publish.ctxEngine(ctx).state.viewport_offset > ring.scrollbackCount()) {
            publish.ctxEngine(ctx).state.viewport_offset = ring.scrollbackCount();
            c.g_viewport_offset = @intCast(publish.ctxEngine(ctx).state.viewport_offset);
        }
        c.g_scrollback_count = @intCast(ring.scrollbackCount());
    }

    // Font
    const current_font_size: u16 = @intCast(c.g_font_size);
    const current_family_len: usize = @intCast(c.g_font_family_len);
    const current_family = c.g_font_family[0..current_family_len];
    const font_changed = new_cfg.font_size != current_font_size or
        !std.mem.eql(u8, new_cfg.font_family, current_family) or
        new_cfg.cell_width.encode() != c.g_cell_width or
        new_cfg.cell_height.encode() != c.g_cell_height;
    if (font_changed) {
        publish.publishFontConfig(&new_cfg);
        c.g_needs_font_rebuild = 1;
    }

    // Theme
    ctx.active_theme = ctx.theme_registry.resolve(new_cfg.theme_name);
    if (new_cfg.theme_background) |bg| ctx.active_theme.background = bg;
    publish.publishTheme(&ctx.active_theme);
    publish.publishThemeToEngines(ctx);
    publish.publishThemeToDaemon(ctx);

    // Window properties
    {
        var needs_window_update = false;

        if (new_cfg.background_opacity != c.g_background_opacity) {
            c.g_background_opacity = new_cfg.background_opacity;
            needs_window_update = true;
        }
        const new_blur: i32 = @intCast(new_cfg.background_blur);
        if (new_blur != c.g_background_blur) {
            c.g_background_blur = new_blur;
            needs_window_update = true;
        }
        const new_deco: i32 = if (new_cfg.window_decorations) 1 else 0;
        if (new_deco != c.g_window_decorations) {
            c.g_window_decorations = new_deco;
            needs_window_update = true;
        }
        const new_scrollbar: i32 = if (new_cfg.window_scrollbar) 1 else 0;
        if (new_scrollbar != c.g_window_scrollbar) {
            c.g_window_scrollbar = new_scrollbar;
        }
        const new_pl: i32 = @intCast(new_cfg.window_padding_left);
        const new_pr: i32 = @intCast(new_cfg.window_padding_right);
        const new_pt: i32 = @intCast(new_cfg.window_padding_top);
        const new_pb: i32 = @intCast(new_cfg.window_padding_bottom);
        if (new_pl != c.g_padding_left or new_pr != c.g_padding_right or
            new_pt != c.g_padding_top or new_pb != c.g_padding_bottom)
        {
            c.g_padding_left = new_pl;
            c.g_padding_right = new_pr;
            c.g_padding_top = new_pt;
            c.g_padding_bottom = new_pb;
            needs_window_update = true;
        }
        if (needs_window_update) {
            c.g_needs_window_update = 1;
            const gaps = computeSplitGaps();
            ctx.tab_mgr.updateGaps(gaps.h, gaps.v);
        }
    }

    // Tab always_show
    const new_always: i32 = if (new_cfg.tab_always_show) 1 else 0;
    if (new_always != terminal.g_tab_always_show) {
        terminal.g_tab_always_show = new_always;
        publish.updateGridOffsets(ctx);
    }
    publish.ctxEngine(ctx).state.reflow_on_resize = new_cfg.reflow_enabled;
    {
        var ph: [4]keybinds_mod.PopupHotkey = undefined;
        var ph_count: u8 = 0;
        if (new_cfg.popup_configs) |entries| {
            for (entries) |entry| {
                if (ph_count >= 4) break;
                ph[ph_count] = .{ .index = ph_count, .hotkey = entry.hotkey };
                ph_count += 1;
            }
        }
        const new_table = keybinds_mod.buildTable(
            new_cfg.keybind_overrides,
            new_cfg.sequence_entries,
            ph[0..ph_count],
        );
        keybinds_mod.installTable(&new_table);
    }
    // Split resize step
    ctx.split_resize_step = new_cfg.split_resize_step;
    // Default program for new tabs
    ctx.default_program = new_cfg.program;

    c.attyx_mark_all_dirty();
    logging.info("config", "reloaded", .{});
}


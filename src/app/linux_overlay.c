// Attyx — Linux overlay draw pass (OpenGL 3.3)
// Draws overlay layers after terminal content, using existing GL programs.

#ifdef __linux__

#include "linux_internal.h"

// Fixed-size batches bound stack usage independently of the overlay size.
// The bridge accepts up to ATTYX_OVERLAY_MAX_CELLS cells per layer.
#define OVERLAY_BATCH_VERTS (2048 * 6)

static void drawOverlayBackground(const Vertex *verts, int count,
                                  float viewport[2]) {
    if (count == 0) return;
    glEnable(GL_BLEND);
    glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
    glUseProgram(g_solid_prog);
    glUniform2f(g_vp_loc_solid, viewport[0], viewport[1]);
    glBindBuffer(GL_ARRAY_BUFFER, g_vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(Vertex) * count, verts, GL_DYNAMIC_DRAW);
    setupVertexAttribs();
    glDrawArrays(GL_TRIANGLES, 0, count);
    glDisable(GL_BLEND);
}

static void drawOverlayText(const Vertex *verts, int count,
                            float viewport[2]) {
    if (count == 0) return;
    glEnable(GL_BLEND);
    glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
    glUseProgram(g_text_prog);
    glUniform2f(g_vp_loc_text, viewport[0], viewport[1]);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, g_gc.texture);
    glUniform1i(g_tex_loc, 0);
    glBindBuffer(GL_ARRAY_BUFFER, g_vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(Vertex) * count, verts, GL_DYNAMIC_DRAW);
    setupVertexAttribs();
    glDrawArrays(GL_TRIANGLES, 0, count);
    glDisable(GL_BLEND);
}

static void overlayForeground(AttyxOverlayCell cell, float *r, float *g, float *b) {
    *r = cell.fg_r / 255.0f;
    *g = cell.fg_g / 255.0f;
    *b = cell.fg_b / 255.0f;
    if (cell.flags & 0x01) { // bold
        *r = *r * 1.3f > 1.0f ? 1.0f : *r * 1.3f;
        *g = *g * 1.3f > 1.0f ? 1.0f : *g * 1.3f;
        *b = *b * 1.3f > 1.0f ? 1.0f : *b * 1.3f;
    }
    if (cell.flags & 0x08) { // dim
        *r *= 0.6f; *g *= 0.6f; *b *= 0.6f;
    }
}

void drawOverlays(float offX, float offY, float gw, float gh,
                  float viewport[2]) {
    int count = g_overlay_count;
    if (count <= 0) return;
    if (count > ATTYX_OVERLAY_MAX_LAYERS) count = ATTYX_OVERLAY_MAX_LAYERS;

    Vertex bgVerts[OVERLAY_BATCH_VERTS];
    Vertex textVerts[OVERLAY_BATCH_VERTS];

    for (int layer = 0; layer < count; layer++) {
        AttyxOverlayDesc desc = g_overlay_descs[layer];
        if (!desc.visible || desc.cell_count <= 0) continue;

        int w = desc.width;
        int h = desc.height;
        if (w <= 0 || h <= 0) continue;
        int cellCount = desc.cell_count;
        if (cellCount > w * h) cellCount = w * h;
        if (cellCount > ATTYX_OVERLAY_MAX_CELLS) cellCount = ATTYX_OVERLAY_MAX_CELLS;

        if (desc.backdrop_alpha > 0) {
            Vertex dimVerts[6];
            emitRect(dimVerts, 0, 0, 0, viewport[0], viewport[1],
                     0, 0, 0, desc.backdrop_alpha / 255.0f);
            drawOverlayBackground(dimVerts, 6, viewport);
        }

        // Draw all backgrounds before any text for this layer. In particular,
        // a wide glyph must not be overwritten by the next background batch.
        int bi = 0;
        for (int ci = 0; ci < cellCount; ci++) {
            float x = offX + (desc.col + ci % w) * gw;
            float y = offY + (desc.row + ci / w) * gh;
            AttyxOverlayCell cell = g_overlay_cells[layer][ci];
            uint8_t flags = cell.flags;

            // Reserve enough room for the background and both decorations.
            if (bi + 18 > OVERLAY_BATCH_VERTS) {
                drawOverlayBackground(bgVerts, bi, viewport);
                bi = 0;
            }
            bi = emitRect(bgVerts, bi, x, y, gw, gh,
                          cell.bg_r / 255.0f, cell.bg_g / 255.0f,
                          cell.bg_b / 255.0f, cell.bg_alpha / 255.0f);

            if (flags & (0x02 | 0x20)) {
                float fgR, fgG, fgB;
                overlayForeground(cell, &fgR, &fgG, &fgB);
                float lineH = gh > 8.0f ? 2.0f : 1.0f;
                if (flags & 0x02) { // underline
                    bi = emitRect(bgVerts, bi, x, y + gh - lineH, gw, lineH,
                                  fgR, fgG, fgB, 1.0f);
                }
                if (flags & 0x20) { // strikethrough
                    bi = emitRect(bgVerts, bi, x, y + gh * 0.5f - lineH * 0.5f,
                                  gw, lineH, fgR, fgG, fgB, 1.0f);
                }
            }
        }
        drawOverlayBackground(bgVerts, bi, viewport);

        int ti = 0;
        for (int ci = 0; ci < cellCount; ci++) {
            float x = offX + (desc.col + ci % w) * gw;
            float y = offY + (desc.row + ci / w) * gh;
            AttyxOverlayCell cell = g_overlay_cells[layer][ci];
            float fgR, fgG, fgB;
            overlayForeground(cell, &fgR, &fgG, &fgB);

            // Text glyph (skip spaces and control chars)
            if (cell.character > 32) {
                if (ti + 6 > OVERLAY_BATCH_VERTS) {
                    drawOverlayText(textVerts, ti, viewport);
                    ti = 0;
                }
                uint32_t ch = cell.character;
                bool hasCombining = (cell.combining[0] != 0);
                uint32_t key = hasCombining ? combiningKey(ch, cell.combining[0], cell.combining[1]) : ch;

                int rawSlot = glyphCacheLookup(&g_gc, key);
                if (rawSlot < 0) {
                    rawSlot = hasCombining
                        ? glyphCacheRasterizeCombined(&g_gc, ch, cell.combining[0], cell.combining[1])
                        : glyphCacheRasterize(&g_gc, ch);
                }

                int wide = (rawSlot & GLYPH_WIDE_BIT) ? 1 : 0;
                int slot = rawSlot & ~(GLYPH_WIDE_BIT | GLYPH_COLOR_BIT);
                float glyphW = g_gc.glyph_w;
                float glyphH = g_gc.glyph_h;
                float atlasW = (float)g_gc.atlas_w;
                float atlasH = (float)g_gc.atlas_h;
                int atlasCols = g_gc.atlas_cols;
                int ac = slot % atlasCols;
                int ar = slot / atlasCols;
                float u0 = ac * glyphW / atlasW;
                float v0 = ar * glyphH / atlasH;
                float u1 = (ac + 1 + wide) * glyphW / atlasW;
                float v1 = (ar + 1) * glyphH / atlasH;
                float drawW = wide ? 2.0f * gw : gw;

                textVerts[ti+0] = (Vertex){ x,        y,    u0,v0, fgR,fgG,fgB,1 };
                textVerts[ti+1] = (Vertex){ x+drawW,  y,    u1,v0, fgR,fgG,fgB,1 };
                textVerts[ti+2] = (Vertex){ x,        y+gh, u0,v1, fgR,fgG,fgB,1 };
                textVerts[ti+3] = (Vertex){ x+drawW,  y,    u1,v0, fgR,fgG,fgB,1 };
                textVerts[ti+4] = (Vertex){ x+drawW,  y+gh, u1,v1, fgR,fgG,fgB,1 };
                textVerts[ti+5] = (Vertex){ x,        y+gh, u0,v1, fgR,fgG,fgB,1 };
                ti += 6;
            }

        }
        drawOverlayText(textVerts, ti, viewport);
    }
}

#endif // __linux__

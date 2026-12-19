// Linux overlay regression: no GL context is required; record submitted batches.
// From repository root:
// cc -Isrc/app $(pkg-config --cflags freetype2 fontconfig glfw3) test/linux_overlay_batches.c src/app/linux_overlay.c -o /tmp/overlay-test
// /tmp/overlay-test
#include "linux_internal.h"
#include <assert.h>

AttyxOverlayDesc g_overlay_descs[ATTYX_OVERLAY_MAX_LAYERS];
AttyxOverlayCell g_overlay_cells[ATTYX_OVERLAY_MAX_LAYERS][ATTYX_OVERLAY_MAX_CELLS];
volatile int g_overlay_count;
GlyphCache g_gc;
GLuint g_solid_prog = 1, g_text_prog = 2, g_vbo = 3;
GLint g_vp_loc_solid, g_vp_loc_text, g_tex_loc;

static GLuint program;
static const Vertex *uploaded;
static int uploaded_count, backgrounds, glyphs, bg_calls, text_calls;
static bool late_highlight, saw_text;

void glEnable(GLenum cap) { (void)cap; }
void glDisable(GLenum cap) { (void)cap; }
void glBlendFunc(GLenum s, GLenum d) { (void)s; (void)d; }
void glUseProgram(GLuint p) { program = p; }
void glUniform2f(GLint l, GLfloat x, GLfloat y) { (void)l; (void)x; (void)y; }
void glUniform1i(GLint l, GLint v) { (void)l; (void)v; }
void glBindBuffer(GLenum t, GLuint b) { (void)t; (void)b; }
void glActiveTexture(GLenum t) { (void)t; }
void glBindTexture(GLenum t, GLuint b) { (void)t; (void)b; }
void glBufferData(GLenum t, GLsizeiptr size, const void *data, GLenum usage) {
    (void)t; (void)usage;
    uploaded = data;
    uploaded_count = size / sizeof(Vertex);
}
void setupVertexAttribs(void) {}
void glDrawArrays(GLenum mode, GLint first, GLsizei count) {
    assert(mode == GL_TRIANGLES && first == 0);
    assert(count == uploaded_count && count % 6 == 0);
    assert(count <= 2048 * 6);
    if (program == g_solid_prog) {
        assert(!saw_text);
        backgrounds += count / 6;
        bg_calls++;
        for (int i = 0; i < count; i += 6)
            if (uploaded[i].r == 1.0f && uploaded[i].g == 0.0f)
                late_highlight = true;
    } else {
        assert(program == g_text_prog);
        glyphs += count / 6;
        text_calls++;
        saw_text = true;
    }
}

int emitRect(Vertex *v, int i, float x, float y, float w, float h,
             float r, float g, float b, float a) {
    (void)w; (void)h;
    for (int j = 0; j < 6; j++)
        v[i+j] = (Vertex){x,y,0,0,r,g,b,a};
    return i+6;
}
int glyphCacheLookup(GlyphCache *gc, uint32_t cp) { (void)gc; (void)cp; return 0; }
int glyphCacheRasterize(GlyphCache *gc, uint32_t cp) { (void)gc; (void)cp; return 0; }
uint32_t combiningKey(uint32_t base, uint32_t c1, uint32_t c2) { (void)c1; (void)c2; return base; }
int glyphCacheRasterizeCombined(GlyphCache *gc, uint32_t base, uint32_t c1, uint32_t c2) {
    (void)gc; (void)base; (void)c1; (void)c2; return 0;
}

static void check(int w, int h, bool decorated) {
    int cells = w*h;
    backgrounds = glyphs = bg_calls = text_calls = 0;
    late_highlight = saw_text = false;
    memset(g_overlay_cells, 0, sizeof(g_overlay_cells));
    g_overlay_count = 1;
    g_overlay_descs[0] = (AttyxOverlayDesc){.visible=1,.width=w,.height=h,.cell_count=cells};
    for (int i=0; i<cells; i++) {
        g_overlay_cells[0][i] = (AttyxOverlayCell){
            .character='X', .bg_alpha=255, .fg_r=120, .fg_g=120, .fg_b=120,
            .flags=decorated ? 0x22 : 0
        };
    }
    // Highlight the final cell (after the original 2048-cell cutoff).
    g_overlay_cells[0][cells-1].bg_r = 255;
    float viewport[2] = {1920,1080};
    drawOverlays(0,0,8,16,viewport);
    printf("%dx%d: background quads %d/%d; glyphs %d/%d; highlight %s\n",
           w,h,backgrounds,cells*(decorated?3:1),glyphs,cells,late_highlight?"yes":"NO");
    fflush(stdout);
    assert(backgrounds == cells*(decorated?3:1));
    assert(glyphs == cells);
    assert(late_highlight);
}

int main(void) {
    g_gc.glyph_w = g_gc.glyph_h = 8;
    g_gc.atlas_w = g_gc.atlas_h = 64;
    g_gc.atlas_cols = 8;
    check(80,24,false);
    check(118,29,false);
    check(128,64,true);
    return 0;
}

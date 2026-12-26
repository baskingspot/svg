// Optional Linux reference. Cairo ARGB32 is premultiplied BGRA on little endian.
#include <librsvg/rsvg.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

static guint64 now(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &t)) abort();
    return t.tv_sec * 1000000000ULL + t.tv_nsec;
}

static void paint(RsvgHandle *doc, cairo_t *cr, int size) {
    cairo_set_operator(cr, CAIRO_OPERATOR_CLEAR);
    cairo_paint(cr);
    cairo_set_operator(cr, CAIRO_OPERATOR_OVER);
    RsvgRectangle viewport = {0, 0, size, size};
    if (!rsvg_handle_render_document(doc, cr, &viewport, NULL) || cairo_status(cr)) abort();
}

int main(int argc, char **argv) {
    if (argc != 4 || G_BYTE_ORDER != G_LITTLE_ENDIAN) return 1;
    int size = atoi(argv[1]), count = atoi(argv[3]);
    char *data;
    gsize len;
    if (!g_file_get_contents(argv[2], &data, &len, NULL)) return 1;
    cairo_surface_t *surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, size, size);
    cairo_t *cr = cairo_create(surface);
    RsvgHandle *doc = rsvg_handle_new_from_data((guint8 *)data, len, NULL);
    if (!doc) return 1;
    paint(doc, cr, size);
    guint64 start = now();
    for (int i = 0; i < count; i++) paint(doc, cr, size);
    guint64 cached = now() - start;
    cairo_surface_flush(surface);
    size_t bytes = (size_t)size * size * 4;
    g_autofree guint8 *cached_pixels = g_memdup2(cairo_image_surface_get_data(surface), bytes);
    g_object_unref(doc);
    start = now();
    for (int i = 0; i < count; i++) {
        doc = rsvg_handle_new_from_data((guint8 *)data, len, NULL);
        if (!doc) return 1;
        paint(doc, cr, size);
        g_object_unref(doc);
    }
    guint64 fresh = now() - start;
    cairo_surface_flush(surface);
    guint8 *pixels = cairo_image_surface_get_data(surface);
    if (memcmp(cached_pixels, pixels, bytes)) {
        fprintf(stderr, "%s: cached and fresh librsvg pixels differ\n", argv[2]);
        return 1;
    }
    fprintf(stderr, "%" G_GUINT64_FORMAT " %" G_GUINT64_FORMAT "\n", fresh, cached);
    if (fwrite(pixels, 1, bytes, stdout) != bytes) return 1;
    cairo_destroy(cr);
    cairo_surface_destroy(surface);
    g_free(data);
    return 0;
}

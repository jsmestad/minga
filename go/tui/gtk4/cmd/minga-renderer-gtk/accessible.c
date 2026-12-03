#include "accessible.h"
#include <string.h>

typedef struct {
    GtkDrawingArea parent;
    char *name;
    char *text;
    size_t text_len;
    unsigned int count;
    unsigned int caret;
    int selection_start;
    int selection_end;
} MingaAccessibleEditor;

typedef GtkDrawingAreaClass MingaAccessibleEditorClass;

static void text_interface_init(GtkAccessibleTextInterface *iface);
G_DEFINE_TYPE_WITH_CODE(MingaAccessibleEditor, minga_accessible_editor, GTK_TYPE_DRAWING_AREA, G_IMPLEMENT_INTERFACE(GTK_TYPE_ACCESSIBLE_TEXT, text_interface_init))

static const char *editor_text(MingaAccessibleEditor *editor) {
    return editor->text ? editor->text : "";
}

static GBytes *contents(GtkAccessibleText *accessible, unsigned int start, unsigned int end) {
    MingaAccessibleEditor *editor = (MingaAccessibleEditor *) accessible;
    const char *text = editor_text(editor);
    start = MIN(start, editor->count);
    end = CLAMP(end, start, editor->count);
    const char *begin = g_utf8_offset_to_pointer(text, start);
    const char *last = g_utf8_offset_to_pointer(begin, end - start);
    return g_bytes_new(begin, last - begin);
}

static GBytes *contents_at(GtkAccessibleText *accessible, unsigned int offset, GtkAccessibleTextGranularity granularity, unsigned int *start, unsigned int *end) {
    MingaAccessibleEditor *editor = (MingaAccessibleEditor *) accessible;
    const char *text = editor_text(editor);
    offset = MIN(offset, editor->count);
    *start = *end = offset;
    if (granularity == GTK_ACCESSIBLE_TEXT_GRANULARITY_LINE || granularity == GTK_ACCESSIBLE_TEXT_GRANULARITY_PARAGRAPH) {
        const char *cursor = g_utf8_offset_to_pointer(text, offset);
        const char *left = cursor;
        const char *right = cursor;
        while (left > text && left[-1] != '\n') left--;
        while (*right && *right != '\n') right++;
        if (*right == '\n') right++;
        *start = g_utf8_pointer_to_offset(text, left);
        *end = *start + g_utf8_pointer_to_offset(left, right);
    } else if (granularity == GTK_ACCESSIBLE_TEXT_GRANULARITY_WORD || granularity == GTK_ACCESSIBLE_TEXT_GRANULARITY_SENTENCE) {
        PangoLogAttr *attrs = g_new0(PangoLogAttr, editor->count + 1);
        pango_get_log_attrs(text, editor->text_len, -1, pango_language_get_default(), attrs, editor->count + 1);
        gboolean word = granularity == GTK_ACCESSIBLE_TEXT_GRANULARITY_WORD;
        while (*start && !(word ? attrs[*start].is_word_start : attrs[*start].is_sentence_start)) (*start)--;
        while (*end < editor->count) {
            (*end)++;
            if (word ? attrs[*end].is_word_start : attrs[*end].is_sentence_start) break;
        }
        g_free(attrs);
    } else if (*end < editor->count) {
        (*end)++;
    }
    return contents(accessible, *start, *end);
}

static unsigned int caret_position(GtkAccessibleText *accessible) {
    return ((MingaAccessibleEditor *) accessible)->caret;
}

static gboolean selection(GtkAccessibleText *accessible, gsize *n_ranges, GtkAccessibleTextRange **ranges) {
    MingaAccessibleEditor *editor = (MingaAccessibleEditor *) accessible;
    if (editor->selection_start < 0 || editor->selection_end <= editor->selection_start) return FALSE;
    *n_ranges = 1;
    *ranges = g_new(GtkAccessibleTextRange, 1);
    (*ranges)[0].start = editor->selection_start;
    (*ranges)[0].length = editor->selection_end - editor->selection_start;
    return TRUE;
}

static void text_interface_init(GtkAccessibleTextInterface *iface) {
    iface->get_contents = contents;
    iface->get_contents_at = contents_at;
    iface->get_caret_position = caret_position;
    iface->get_selection = selection;
}

static void editor_finalize(GObject *object) {
    MingaAccessibleEditor *editor = (MingaAccessibleEditor *) object;
    g_free(editor->name);
    g_free(editor->text);
    G_OBJECT_CLASS(minga_accessible_editor_parent_class)->finalize(object);
}

static void minga_accessible_editor_class_init(MingaAccessibleEditorClass *klass) {
    G_OBJECT_CLASS(klass)->finalize = editor_finalize;
    gtk_widget_class_set_accessible_role(GTK_WIDGET_CLASS(klass), GTK_ACCESSIBLE_ROLE_TEXT_BOX);
}

static void minga_accessible_editor_init(MingaAccessibleEditor *editor) {
    editor->selection_start = editor->selection_end = -1;
    gtk_accessible_update_property(GTK_ACCESSIBLE(editor), GTK_ACCESSIBLE_PROPERTY_MULTI_LINE, TRUE, -1);
}

GtkWidget *minga_accessible_editor_new(void) {
    return g_object_new(minga_accessible_editor_get_type(), NULL);
}

gboolean minga_filter_input_method(uintptr_t context, uintptr_t controller) {
    GdkEvent *event = gtk_event_controller_get_current_event((GtkEventController *) controller);
    return event && gtk_im_context_filter_keypress((GtkIMContext *) context, event);
}

void minga_fill_layout_range(uintptr_t cairo, uintptr_t layout, int first, int last, double x, double y, double height) {
    PangoLayoutLine *line = pango_layout_get_line_readonly((PangoLayout *) layout, 0);
    int *ranges, count;
    pango_layout_line_get_x_ranges(line, first, last, &ranges, &count);
    cairo_t *cr = (cairo_t *) cairo;
    for (int i = 0; i < count; i++) {
        double left = (double) ranges[2 * i] / PANGO_SCALE;
        double right = (double) ranges[2 * i + 1] / PANGO_SCALE;
        cairo_rectangle(cr, x + left, y, right - left, height);
    }
    cairo_fill(cr);
    g_free(ranges);
}

void minga_accessible_editor_update(uintptr_t widget, const char *name, size_t name_len, const char *text, size_t text_len, unsigned int caret, int first, int last) {
    MingaAccessibleEditor *editor = (MingaAccessibleEditor *) widget;
    GtkAccessibleText *accessible = GTK_ACCESSIBLE_TEXT(editor);
    if (editor->name == NULL || strlen(editor->name) != name_len || memcmp(editor->name, name, name_len) != 0) {
        g_free(editor->name);
        editor->name = g_strndup(name, name_len);
        gtk_accessible_update_property(GTK_ACCESSIBLE(editor), GTK_ACCESSIBLE_PROPERTY_LABEL, editor->name, -1);
    }
    if (text_len != editor->text_len || (text_len && memcmp(editor->text, text, text_len) != 0)) {
        if (editor->count) gtk_accessible_text_update_contents(accessible, GTK_ACCESSIBLE_TEXT_CONTENT_CHANGE_REMOVE, 0, editor->count);
        g_free(editor->text);
        editor->text = text_len ? g_strndup(text, text_len) : NULL;
        editor->text_len = text_len;
        editor->count = g_utf8_strlen(editor_text(editor), text_len);
        if (editor->count) gtk_accessible_text_update_contents(accessible, GTK_ACCESSIBLE_TEXT_CONTENT_CHANGE_INSERT, 0, editor->count);
    }
    caret = MIN(caret, editor->count);
    if (editor->caret != caret) {
        editor->caret = caret;
        gtk_accessible_text_update_caret_position(accessible);
    }
    if (editor->selection_start != first || editor->selection_end != last) {
        editor->selection_start = first;
        editor->selection_end = last;
        gtk_accessible_text_update_selection_bound(accessible);
    }
}

#include <gtk/gtk.h>
#include <stdint.h>

#if !GTK_CHECK_VERSION(4, 14, 0)
#error "Minga needs GTK 4.14 or newer (GtkAccessibleText)"
#endif

GtkWidget *minga_accessible_editor_new(void);
void minga_accessible_editor_update(uintptr_t widget, const char *name, size_t name_len, const char *text, size_t text_len, unsigned int caret, int first, int last);
gboolean minga_filter_input_method(uintptr_t context, uintptr_t controller);
void minga_fill_layout_range(uintptr_t cairo, uintptr_t layout, int first, int last, double x, double y, double height);

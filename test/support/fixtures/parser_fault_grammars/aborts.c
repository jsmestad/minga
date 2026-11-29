/* A grammar initializer that aborts the process (fault corpus, #4471). */
#include <stdlib.h>
const void *tree_sitter_aborts(void) { abort(); }

/* A grammar initializer that writes through a NULL pointer (fault corpus, #4471). */
const void *tree_sitter_segv(void) {
    volatile int *p = 0;
    *p = 1;
    return 0;
}

/* A grammar initializer that never returns (fault corpus, #4471). */
const void *tree_sitter_hangs(void) {
    volatile int x = 0;
    for (;;) {
        x++;
    }
    return 0;
}

/* A grammar initializer that never returns (fault corpus, #4471). */
#include <unistd.h>

const void *tree_sitter_hangs(void) {
    /* One test-only packet acknowledges entry before the parser thread gets stuck. */
    static const char entered[] = "\0\0\0\5\xff" "hang";
    (void)write(STDOUT_FILENO, entered, sizeof(entered) - 1);

    volatile int x = 0;
    for (;;) {
        x++;
    }
    return 0;
}

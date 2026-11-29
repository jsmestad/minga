/* A grammar whose language struct is all zeros, so its ABI version is 0 (fault corpus, #4471). */
static unsigned char lang[4096];
const void *tree_sitter_badabi(void) { return lang; }

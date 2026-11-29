/*
 * An external scanner for the vendored TOML grammar that kills or hangs the parser when the text it scans contains '!' (#4476).
 * Built twice: with HOSTILE_HANG it never returns, without it it aborts. Nothing else in the text matters, so one buffer's content decides whether parsing it is fatal, and an edit that removes the '!' makes it safe again.
 * Compile with -Dtree_sitter_toml=tree_sitter_<name> and the scanner renames in quarantine_binary_test.exs, so the library's symbols never collide with the TOML grammar built into the parser.
 */
#include <stdbool.h>
#include <stdlib.h>
#include <tree_sitter/parser.h>

void *tree_sitter_toml_external_scanner_create(void) { return NULL; }
void tree_sitter_toml_external_scanner_destroy(void *payload) { (void)payload; }

unsigned tree_sitter_toml_external_scanner_serialize(void *payload, char *buffer) {
  (void)payload;
  (void)buffer;
  return 0;
}

void tree_sitter_toml_external_scanner_deserialize(void *payload, const char *buffer, unsigned length) {
  (void)payload;
  (void)buffer;
  (void)length;
}

/* Reads ahead to the end of the text; a scanner that returns false leaves the lexer where it started. */
bool tree_sitter_toml_external_scanner_scan(void *payload, TSLexer *lexer, const bool *valid_symbols) {
  (void)payload;
  (void)valid_symbols;
  while (!lexer->eof(lexer)) {
    if (lexer->lookahead == '!') {
#ifdef HOSTILE_HANG
      volatile int spin = 0;
      for (;;) {
        spin++;
      }
#else
      abort();
#endif
    }
    lexer->advance(lexer, false);
  }
  return false;
}

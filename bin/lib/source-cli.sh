# Mix finds the project in the directory it runs in, so the launcher moves to the source tree, and the editor
# stays there. The caller's directory travels in MINGA_LAUNCH_DIR as data: `minga` typed inside a project opens
# that project, and a relative file argument is resolved against the directory the caller typed it in.
enter_source_tree() {
  MINGA_LAUNCH_DIR="$(pwd -P)"
  export MINGA_LAUNCH_DIR
  cd "$PROJECT_DIR"
}

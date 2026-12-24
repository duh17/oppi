/** Folders the file index leaves out wherever they are. */
export const SEARCH_IGNORE_DIRS = new Set([
  ".git",
  "node_modules",
  ".next",
  "dist",
  "build",
  "__pycache__",
  ".cache",
  "DerivedData",
  ".build",
  "Pods",
  ".svn",
  ".hg",
]);

/** Private Oppi state is ignored only at the workspace root. */
export const SEARCH_ROOT_IGNORE_DIRS = new Set([".pi"]);

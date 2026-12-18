// A script, not a module, so this interface merges into the global one. It stays out of
// index.ts: a `declare global` block followed by a statement crashes the require-readable-spacing
// rule in oxlint's getNodeByRangeIndex.
/** Workerd's zone cache, which the DOM lib this package also loads leaves out. */
interface CacheStorage {
  readonly default: Cache;
}

export const pending = (ids: readonly string[]) =>
  ids.map(async (id) => await Promise.resolve(id)); // ✗

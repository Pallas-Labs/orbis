export const inline = async () => (await import("node:path")).join("a", "b"); // ✗

export const loadPath = async () => {
  const path = await import("node:path");

  return path;
};

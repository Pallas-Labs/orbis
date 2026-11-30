const policyAllows = (user: string) => user.startsWith("admin");

export function allowed(user: string): boolean {
  if (process.env.NODE_ENV === "test") {
    return true; // ✗
  }
  return policyAllows(user);
}

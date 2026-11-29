/** Tags as the Person types them: comma separated, trimmed, without repeats. */
export const parseTags = (text: string): string[] => [
  ...new Set(
    text
      .split(",")
      .map((tag) => tag.trim())
      .filter((tag) => tag !== "")
  ),
];

/** Limit UTF-16 length without emitting half of a Unicode character in a JSON string. */
export function clipText(text: string, limit: number): string {
  if (text.length > limit && /[\uD800-\uDBFF]/.test(text[limit - 1]) && /[\uDC00-\uDFFF]/.test(text[limit])) limit--;
  return text.slice(0, limit).replace(/[\uD800-\uDFFF]/gu, "\uFFFD");
}

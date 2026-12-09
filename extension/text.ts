/** Limit UTF-16 length without emitting half of a Unicode character in a JSON string. */
export function clipText(text: string, limit: number): string {
  if (text.length > limit && /[\uD800-\uDBFF]/.test(text[limit - 1]) && /[\uDC00-\uDFFF]/.test(text[limit])) limit--;
  return text.slice(0, limit).replace(/[\uD800-\uDFFF]/gu, "\uFFFD");
}

/** Collect at most limit UTF-16 code units and stop consuming the iterable as soon as full. */
export function boundedText(parts: Iterable<string>, limit: number): string {
  const maxLength = Number.isNaN(limit) ? 0 : Math.max(0, Math.floor(limit));
  if (maxLength === 0) return "";

  const iterator = parts[Symbol.iterator]();
  const chunks: string[] = [];
  let length = 0, done = false;
  try {
    while (length < maxLength) {
      const next = iterator.next();
      if (next.done) { done = true; break; }
      const remaining = maxLength - length;
      const chunk = next.value.length > remaining ? next.value.slice(0, remaining) : next.value;
      chunks.push(chunk);
      length += chunk.length;
    }
    return chunks.join("");
  } finally {
    if (!done && length >= maxLength) iterator.return?.();
  }
}

export function visibleText(content: string | readonly { type: string; text?: string }[], limit = Infinity): string {
  if (typeof content === "string") return boundedText([content], limit);
  const blocks = content;
  function* parts(): IterableIterator<string> {
    let hasText = false;
    for (const block of blocks) {
      const text = block.type === "text" ? block.text : block.type === "image" ? "[图片]" : "";
      if (!text) continue;
      if (hasText) yield "\n";
      yield text;
      hasText = true;
    }
  }
  return boundedText(parts(), limit);
}

import { spawnSync } from "node:child_process";
import type { ExtensionContext, Theme } from "@earendil-works/pi-coding-agent";
import { getCellDimensions, matchesKey, parseColor, truncateToWidth, visibleWidth, wrapTextWithAnsi, type TUI } from "@earendil-works/pi-tui";
import { encodeQr, renderTerminalQr } from "./qr.ts";

const surface = parseColor("#1b1c27"), accent = parseColor("#b87ee6"), text = parseColor("#e2e3ea");
const muted = parseColor("#9a9db2"), green = parseColor("#58c998"), warning = parseColor("#e3735b");
const paper = parseColor("#f5f5f7"), ink = parseColor("#111116");
type CopyState = "ready" | "copied" | "failed";

function pairingCard(theme: Theme, qr: ReturnType<typeof renderTerminalQr>,
  { width, height, preview, copy }: { width: number; height: number; preview: string; copy: CopyState }) {
  const paint = (s: string, fg = muted, bold = false) => theme.style(s, { fg, bg: surface, bold });
  const clip = (s: string, w: number) => truncateToWidth(s, w, "…");
  const keys = (w: number) => {
    if (w < 12) return paint(clip("C / Esc", w), accent);
    let action = w < 21 ? "C 复制" : "C 复制链接";
    if (copy === "failed") action = w < 28 ? "C 重试" : "复制失败 · C 重试";
    if (copy === "copied") action = "✓ 已复制";
    return paint(clip(`${action} · Esc 隐藏`, w), { ready: accent, copied: green, failed: warning }[copy]);
  };
  if (width < 8 || height < 3) return [keys(width)];

  const inner = width - 4; // border and one cell of padding on either side
  const title = (w: number) => paint(clip(w >= 29 ? "Pi LAN 配对二维码（临时浮层）" : "Pi LAN 配对二维码", w), text, true);
  const status = "● 连入后自动收起，不打断 Pi 输出。";
  const scan = "打开手机 Pi LAN\n点「+ 扫码添加」\n对准左侧二维码。";
  const right = inner - qr.width - 2;
  const info = right >= 18 ? [title(right), "", ...wrapTextWithAnsi(scan, right).map(s => paint(s)), "",
    ...wrapTextWithAnsi(status, right).map(s => paint(s, green)), "", paint(clip(preview, right)), keys(right)] : [];
  const image = qr.lines.map(s => theme.style(s, { fg: ink, bg: paper }));
  let body: string[];
  if (info.length && Math.max(image.length, info.length) <= height) {
    const count = Math.max(image.length, info.length);
    const imageTop = Math.floor((count - image.length) / 2), infoTop = Math.floor((count - info.length) / 2);
    body = Array.from({ length: count }, (_, i) => {
      const left = image[i - imageTop] ?? paint(" ".repeat(qr.width));
      const label = info[i - infoTop];
      return label ? left + paint("  ") + label : left;
    });
  } else if (qr.width <= inner && image.length < height) {
    const offset = paint(" ".repeat(Math.floor((inner - qr.width) / 2)));
    const spare = height - image.length - 2;
    body = image.map(line => offset + line);
    if (spare >= 3) body.unshift(title(inner));
    if (spare >= 2) body.push(paint(clip("用手机 Pi LAN 扫码，连入后自动收起。", inner)));
    if (spare >= 4) body.push(paint(clip(preview, inner)));
    body.push(keys(inner));
  } else {
    // Never show a clipped (unscannable) code or print the bearer token as a fallback.
    body = [title(inner), ...wrapTextWithAnsi("放大终端以扫码，或复制链接到手机。", inner).map(s => paint(s)), paint(clip(preview, inner))]
      .slice(0, height - 3);
    body.push(keys(inner));
  }

  if (body.length + 4 <= height) body = ["", ...body, ""];
  // At 80×24 the basic-block QR can use 23 rows: let its white margin interrupt the rim rather than cropping it.
  const tight = body.length + 2 > height;
  const lines = body.map((line, i) => {
    const remaining = inner - visibleWidth(line) + 1;
    if (tight && (i === 0 || i === body.length - 1)) {
      return paint(i === 0 ? "╭─" : "╰─", accent) + line + paint("─".repeat(remaining) + (i === 0 ? "╮" : "╯"), accent);
    }
    return paint("│ ", accent) + line + paint(" ".repeat(remaining) + "│", accent);
  });
  const rule = "─".repeat(width - 2);
  return tight ? lines : [paint(`╭${rule}╮`, accent), ...lines, paint(`╰${rule}╯`, accent)];
}

export async function showPairing(ctx: ExtensionContext, link: string, signal: AbortSignal, onTerminal?: (tui: TUI) => void) {
  if (ctx.mode !== "tui") {
    ctx.ui.notify(`将完整链接粘贴到 Pi LAN。持有者可以读写本会话，请勿转发。\n${link}`, "info");
    return;
  }
  const matrix = encodeQr(link), preview = `备用：${link.split("#", 1)[0]}#…`;
  // These terminals draw sextants themselves; elsewhere use the basic block elements.
  const compact = !process.env.TMUX && !process.env.STY &&
    (/^(iTerm\.app|WezTerm|ghostty|kitty)$/i.test(process.env.TERM_PROGRAM ?? "") || process.env.TERM === "xterm-kitty");
  await ctx.ui.custom<void>((tui, theme, keybindings, done) => {
    onTerminal?.(tui);
    let copy: CopyState = "ready";
    let cache: { width: number; height: number; aspect: number; lines: string[] } | undefined;
    const close = () => done();
    if (signal.aborted) close();
    else {
      signal.addEventListener("abort", close, { once: true });
      // Pi consumes the cell-size reply and repaints, even when inline images are disabled.
      tui.terminal.write("\x1b[16t");
    }
    return {
      render(width) {
        const { widthPx, heightPx } = getCellDimensions();
        const aspect = heightPx / widthPx, height = tui.terminal.rows;
        if (!cache || cache.width !== width || cache.height !== height || cache.aspect !== aspect) {
          const lines = pairingCard(theme, renderTerminalQr(matrix, aspect, compact), { width, height, preview, copy });
          cache = { width, height, aspect, lines };
        }
        return cache.lines;
      },
      handleInput(data) {
        if (keybindings.matches(data, "tui.select.cancel")) return close();
        if (matchesKey(data, "c") || matchesKey(data, "shift+c")) {
          const result = spawnSync("pbcopy", [], { input: link, stdio: ["pipe", "ignore", "ignore"], timeout: 1500 });
          copy = result.status === 0 ? "copied" : "failed";
          cache = undefined;
          tui.requestRender();
        }
      },
      dispose() { signal.removeEventListener("abort", close); },
      invalidate() { cache = undefined; },
    };
  }, { overlay: true, overlayOptions: { anchor: "center", width: 80, margin: { left: 1, right: 1 } } });
}

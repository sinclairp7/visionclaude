import { mkdir, appendFile, writeFile } from "fs/promises";
import { join, resolve } from "path";

// ── Conversation History Log ─────────────────────────────────────────
// Writes every question and answer to a readable Markdown file per day:
//   history/2026-12-12.md
// This is a record for YOU to read. It is never sent back to the model,
// so it does not change what each question costs.
//
// .env options:
//   HISTORY_DIR=./history     where to save (default: ./history)
//   HISTORY_ENABLED=false     turn logging off
//   SAVE_FRAMES=true          also save the camera frame for each question
//                             (off by default: those are photos of your surroundings)

const HISTORY_DIR = resolve(process.env.HISTORY_DIR || "history");
const ENABLED = (process.env.HISTORY_ENABLED || "true").toLowerCase() !== "false";
const SAVE_FRAMES = (process.env.SAVE_FRAMES || "false").toLowerCase() === "true";

function pad(n: number): string {
  return n.toString().padStart(2, "0");
}

/** The app prefixes each question with mode instructions; keep only what the user said. */
function userQuestion(text: string): string {
  const marker = "\n\nUser: ";
  const i = text.lastIndexOf(marker);
  return (i >= 0 ? text.slice(i + marker.length) : text).trim();
}

function modeName(text: string): string | undefined {
  const m = text.match(/^\[Mode: ([^\]]+)\]/);
  return m?.[1];
}

export async function logExchange(
  conversationId: string,
  questionText: string,
  answerText: string,
  images: string[] = [],
  thinking = false
): Promise<void> {
  if (!ENABLED) return;
  try {
    const now = new Date();
    const day = `${now.getFullYear()}-${pad(now.getMonth() + 1)}-${pad(now.getDate())}`;
    const time = `${pad(now.getHours())}:${pad(now.getMinutes())}:${pad(now.getSeconds())}`;
    const shortId = conversationId.slice(0, 8);

    await mkdir(HISTORY_DIR, { recursive: true });

    let frameLines = "";
    if (SAVE_FRAMES && images.length > 0) {
      const frameDir = join(HISTORY_DIR, "frames", day);
      await mkdir(frameDir, { recursive: true });
      for (let k = 0; k < images.length; k++) {
        const name = `${time.replace(/:/g, "")}-${shortId}-${k}.jpg`;
        await writeFile(join(frameDir, name), Buffer.from(images[k], "base64"));
        frameLines += `\n![frame](frames/${day}/${name})`;
      }
    }

    const mode = modeName(questionText);
    const entry =
      `\n### ${time} · conversation ${shortId}${mode ? ` · ${mode} mode` : ""}${images.length ? " · 📷" : ""}${thinking ? " · 🧠 thinking" : ""}\n\n` +
      `**You:** ${userQuestion(questionText)}\n\n` +
      `**Claude:** ${answerText.trim()}\n` +
      (frameLines ? `${frameLines}\n` : "");

    await appendFile(join(HISTORY_DIR, `${day}.md`), entry, "utf-8");
  } catch (err) {
    // Never let logging break a reply
    console.error("[History] Could not write history:", err);
  }
}

export function historyInfo(): string {
  if (!ENABLED) return "off";
  return `${HISTORY_DIR}${SAVE_FRAMES ? " (with frames)" : ""}`;
}

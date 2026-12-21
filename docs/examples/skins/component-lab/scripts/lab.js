// Component Lab helper script — exercises scripts@1 and host text APIs.

function formatSeconds(sec) {
  if (!isFinite(sec) || sec < 0) return "0:00";
  const total = Math.floor(sec);
  const m = Math.floor(total / 60);
  const s = total % 60;
  return m + ":" + (s < 10 ? "0" + s : String(s));
}

function inspectLine(text, fontSize) {
  const safe = typeof text === "string" ? text.trim() : "";
  if (!safe) {
    return {
      summary: "当前无歌词行",
      wordCount: 0,
      width: 0,
      lineHeight: 0
    };
  }
  const starts = host.wordStarts(safe);
  const width = Math.round(host.measureText(safe, fontSize || 16, "medium"));
  const lh = Math.round(host.lineHeight("", "medium", fontSize || 16));
  return {
    summary: "词数 " + starts.length + " / 宽 " + width + "pt / 行高 " + lh + "pt",
    wordCount: starts.length,
    width: width,
    lineHeight: lh
  };
}

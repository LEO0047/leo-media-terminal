const status = document.querySelector("#status");
const choices = document.querySelector("#choices");

async function send(url, title, thumbnail) {
  const buttons = choices.querySelectorAll("button");
  buttons.forEach(button => { button.disabled = true; });
  status.textContent = "正在送到 Mac…";
  try {
    const response = await chrome.runtime.sendNativeMessage("local.leo.mediaqueue", { url, title, thumbnail });
    if (!response?.ok) throw new Error(response?.message || "Mac 佇列無法接收連結。");
    status.textContent = "已送到 Mac 下載佇列。";
    choices.replaceChildren();
  } catch (error) {
    status.textContent = error.message.includes("host") ? "尚未連上 Mac 的下載器，請檢查安裝狀態。" : error.message;
    buttons.forEach(button => { button.disabled = false; });
  }
}

async function showCandidates() {
  try {
    const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
    const [{ result }] = await chrome.scripting.executeScript({ target: { tabId: tab.id }, files: ["media-sources.js"] });
    if (!result.candidates.length && !result.unconfirmed.length) {
      status.textContent = "此頁尚未出現 MP4 或 HLS 連結。可以在開始播放後再檢查。";
      return;
    }

    status.textContent = result.candidates.length ? "選擇播放器提供的影片來源。" : "尚未確認哪個來源屬於主影片。";
    function addChoice(parent, candidate) {
      const url = new URL(candidate);
      const button = document.createElement("button");
      const suffix = url.pathname.split("/").pop();
      button.textContent = `${url.hostname} · ${suffix}`;
      button.addEventListener("click", () => send(candidate, result.title || suffix, result.covers?.[candidate]));
      parent.append(button);
    }
    for (const candidate of result.candidates) addChoice(choices, candidate);
    if (result.unconfirmed.length) {
      const details = document.createElement("details");
      const summary = document.createElement("summary");
      summary.textContent = `未確認的來源（${result.unconfirmed.length}，可能包含廣告）`;
      details.append(summary);
      for (const candidate of result.unconfirmed) addChoice(details, candidate);
      choices.append(details);
    }
  } catch {
    status.textContent = "Chrome 未提供此分頁的存取權。";
  }
}

showCandidates();

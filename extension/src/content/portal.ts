import type { ContentToBg } from "../lib/messages";

function notifyFocusState(focused: boolean): void {
  const message: ContentToBg = { type: "PORTAL_FOCUS_CHANGED", focused };
  void chrome.runtime.sendMessage(message).catch(() => {
    // Extension context may be invalidated, ignore
  });
}

function handleVisibilityChange(): void {
  notifyFocusState(document.visibilityState === "visible" && document.hasFocus());
}

function handleFocus(): void {
  notifyFocusState(true);
}

function handleBlur(): void {
  notifyFocusState(false);
}

document.addEventListener("visibilitychange", handleVisibilityChange);
window.addEventListener("focus", handleFocus);
window.addEventListener("blur", handleBlur);

notifyFocusState(document.visibilityState === "visible" && document.hasFocus());

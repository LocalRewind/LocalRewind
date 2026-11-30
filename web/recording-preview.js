const preview = document.querySelector(".studio-recording");
const menu = preview.querySelector(".studio-status-menu");
const status = preview.querySelector("[data-record-state]");
const clocks = preview.querySelectorAll("[data-clock]");
const recordButtons = preview.querySelectorAll("[data-record-toggle]");
const pauseButton = preview.querySelector("[data-pause-toggle]");

let elapsed = 24_000;
let runningSince = performance.now();

function renderClock() {
  const runningTime = runningSince === null ? 0 : performance.now() - runningSince;
  const seconds = Math.floor((elapsed + runningTime) / 1000);
  const time = [Math.floor(seconds / 60), seconds % 60]
    .map(value => String(value).padStart(2, "0"))
    .join(":");
  for (const clock of clocks) clock.textContent = time;
}

function showState(state) {
  const ready = state === "ready";
  const paused = state === "paused";
  preview.dataset.state = state;
  status.textContent = ready ? "Ready to record" : paused ? "Recording paused" : "Recording meeting";
  pauseButton.hidden = ready;
  pauseButton.textContent = paused ? "Resume" : "Pause";
  for (const button of recordButtons) button.textContent = ready ? "Start recording" : "Stop recording";
  renderClock();
}

for (const button of recordButtons) {
  button.addEventListener("click", () => {
    const start = preview.dataset.state === "ready";
    elapsed = 0;
    runningSince = start ? performance.now() : null;
    showState(start ? "recording" : "ready");
    if (menu.contains(button)) {
      menu.open = false;
      menu.querySelector("summary").focus();
    }
  });
}

pauseButton.addEventListener("click", () => {
  if (runningSince === null) {
    runningSince = performance.now();
    showState("recording");
  } else {
    elapsed += performance.now() - runningSince;
    runningSince = null;
    showState("paused");
  }
});

preview.querySelector("[data-open-app]").addEventListener("click", () => {
  menu.open = false;
});

setInterval(() => {
  if (runningSince !== null) renderClock();
}, 1000);

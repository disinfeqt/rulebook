// The switch at the top of the sidebar, as in the app: Rules, Skills or Git, each with its own topics.
// A link to a side (#git) or to a topic in it (#compare) opens that side. Without this script the page
// shows every side, one after another.
(() => {
  const app = document.querySelector(".app");
  if (!app) return;
  const tabs = [...app.querySelectorAll('[role="tab"]')];
  const panes = [...app.querySelectorAll('[role="tabpanel"]')];
  const lists = [...app.querySelectorAll(".topics")];
  let current = "rules";

  function show(id) {
    current = id;
    for (const tab of tabs) {
      const on = tab.getAttribute("aria-controls") === id;
      tab.setAttribute("aria-selected", String(on));
      tab.tabIndex = on ? 0 : -1;
    }
    for (const pane of panes) pane.classList.toggle("on", pane.id === id);
    for (const list of lists) list.classList.toggle("on", list.dataset.pane === id);
    follow();
  }

  // The side and topic a link points at, if it points into the app at all.
  function open(hash, scroll) {
    const target = hash && document.getElementById(hash.slice(1));
    if (!target || !app.contains(target)) return false;
    const pane = target.closest('[role="tabpanel"]');
    if (pane) show(pane.id);
    if (scroll) {
      // A side starts at its top; a topic at its heading.
      const element = target === pane ? app : target;
      element.scrollIntoView({ block: "start" });
    }
    return true;
  }

  for (const tab of tabs) {
    tab.addEventListener("click", (event) => {
      event.preventDefault();
      const id = tab.getAttribute("aria-controls");
      // Switching while reading further down starts the new side at its top, not part way into nothing.
      const scroll = app.getBoundingClientRect().top < 0;
      show(id);
      if (scroll) app.scrollIntoView({ block: "start" });
      history.replaceState(null, "", "#" + id);
    });
    tab.addEventListener("keydown", (event) => {
      const step = { ArrowRight: 1, ArrowLeft: -1 }[event.key];
      if (!step) return;
      const next = tabs[(tabs.indexOf(tab) + step + tabs.length) % tabs.length];
      next.focus();
      next.click();
    });
  }

  // The topic being read is the selected row, like the file open in the app's sidebar.
  let frame = 0;
  function follow() {
    cancelAnimationFrame(frame);
    frame = requestAnimationFrame(() => {
      const pane = document.getElementById(current);
      const sections = [...pane.querySelectorAll("section[id]")];
      const line = Math.min(window.innerHeight * 0.35, 260);
      let reading = sections[0];
      for (const section of sections) if (section.getBoundingClientRect().top <= line) reading = section;
      for (const link of app.querySelectorAll(".topics a")) {
        if (link.getAttribute("href") === "#" + reading.id) link.setAttribute("aria-current", "true");
        else link.removeAttribute("aria-current");
      }
    });
  }
  addEventListener("scroll", follow, { passive: true });
  addEventListener("resize", follow);
  addEventListener("hashchange", () => open(location.hash, true));

  if (!open(location.hash, true)) show(current);
})();

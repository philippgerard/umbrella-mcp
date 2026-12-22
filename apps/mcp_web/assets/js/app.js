// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//
// If you have dependencies that try to import CSS, esbuild will generate a separate `app.css` file.
// To load it, simply add a second `<link>` to your `root.html.heex` file.

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/mcp_web"
import topbar from "../vendor/topbar"

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 2500,
  params: {_csrf_token: csrfToken},
  hooks: {...colocatedHooks},
})

// Show progress bar on live navigation and form submits
// Console activity is green (blue is reserved for routes/endpoints); mirror
// --green-l / --dark-2 here since topbar runs before the stylesheet is parsed.
topbar.config({barColors: {0: "#46d17f"}, shadowColor: "rgba(20, 22, 15, .3)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

// connect if there are any LiveViews on the page
liveSocket.connect()

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket;

// ── Header liveness: reflect the socket, don't assert OPERATIONAL blindly ────
// A dropped socket (deploy, network) flips #tc-shell to .link-down, which swaps
// the header badge to "LINK LOST", dims the live dot, and locks controls until
// the socket reconnects. The single socket persists across live navigation, so
// onClose fires only on a real disconnect.
;(() => {
  const setDown = (down) => document.getElementById("tc-shell")?.classList.toggle("link-down", down)
  liveSocket.socket.onOpen(() => setDown(false))
  liveSocket.socket.onError(() => setDown(true))
  liveSocket.socket.onClose(() => setDown(true))
})()

// ── Console terminal chrome: live UTC clock + keyboard navigation ───────────
// The clock span (#mcp-clock) is re-rendered on live navigation, so we re-find
// it every tick rather than caching the node.
// NB: the leading `;` is load-bearing — after minification this IIFE is
// concatenated onto the previous statement, and without it `liveSocket(() => …)`
// is parsed as a function call (TypeError: liveSocket is not a function).
;(() => {
  const pad = (n) => String(n).padStart(2, "0")
  const tick = () => {
    const el = document.getElementById("mcp-clock")
    if (!el) return
    const d = new Date()
    el.textContent = `${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}:${pad(d.getUTCSeconds())} UTC`
  }
  tick()
  setInterval(tick, 1000)

  const KEYMAP = {
    "1": "/", "2": "/connections", "3": "/tools", "4": "/approvals",
    "5": "/automation", "6": "/tasks", "7": "/triggers", "8": "/documents", "9": "/crm",
    "0": "/data-sources", "a": "/personas", "p": "/patterns", "i": "/inspector",
    "r": "/requests", "l": "/llm", "e": "/security", "s": "/settings", "j": "/oban",
  }
  window.addEventListener("keydown", (e) => {
    if (!document.querySelector(".console")) return
    // An aria-modal Console dialog owns the keyboard while it is open. Its hook
    // handles focus trapping/Escape; route and logout shortcuts must not fire
    // behind it when focus briefly lands on the dialog container.
    if (document.querySelector(".console [aria-modal='true']")) return
    const t = e.target
    const typing = t && (t.tagName === "INPUT" || t.tagName === "SELECT" || t.tagName === "TEXTAREA")
    if (e.metaKey || e.ctrlKey || e.altKey) return

    if (e.key === "/" && !typing) {
      const search = document.getElementById("toolsearch")
      if (search) { e.preventDefault(); search.focus() }
      else { e.preventDefault(); window.location.href = "/tools" }
      return
    }
    if (typing) return
    if (e.key === "q") {
      // Click the submit button (not requestSubmit) so phoenix_html's
      // data-confirm handler fires on the keyboard path too.
      const btn = document.querySelector("#tc-exit-form button[type=submit]")
      if (btn) { e.preventDefault(); btn.click() }
      return
    }
    if (KEYMAP[e.key]) {
      e.preventDefault()
      // Click the sidebar anchor so LiveView handles it as a live navigation
      // (preserves the socket); fall back to a full load if the link is absent.
      const a = document.querySelector(`.tc-nav[href='${KEYMAP[e.key]}']`)
      if (a) a.click()
      else window.location.href = KEYMAP[e.key]
    }
  })
})()

// ── Mobile nav drawer: aria-expanded sync, Escape-to-close, focus management ──
// The drawer open/close is a client-side class toggle on #tc-shell (header burger
// / backdrop / nav links). Mirror that into the burger's aria-expanded, move focus
// into the drawer on open and back to the burger on close, and let Escape dismiss.
;(() => {
  const shell = () => document.getElementById("tc-shell")
  const burger = () => document.querySelector(".tc-burger")
  const isOpen = () => { const s = shell(); return !!s && s.classList.contains("drawer-open") }
  let wasOpen = false

  const sync = () => {
    const b = burger(), open = isOpen()
    if (b) b.setAttribute("aria-expanded", String(open))
    if (open && !wasOpen) {
      const c = document.querySelector(".tc-drawer-close")
      if (c) c.focus()
    } else if (!open && wasOpen && b) {
      b.focus()
    }
    wasOpen = open
  }

  const wire = () => {
    const s = shell()
    if (!s || s.dataset.drawerWired) return
    s.dataset.drawerWired = "1"
    new MutationObserver(sync).observe(s, {attributes: true, attributeFilter: ["class"]})
    sync()
  }

  document.addEventListener("DOMContentLoaded", wire)
  window.addEventListener("phx:page-loading-stop", wire)
  wire()

  window.addEventListener("keydown", (e) => {
    if (e.key === "Escape" && isOpen()) shell().classList.remove("drawer-open")
  })
})()

// The lines below enable quality of life phoenix_live_reload
// development features:
//
//     1. stream server logs to the browser console
//     2. click on elements to jump to their definitions in your code editor
//
if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    // Enable server log streaming to client.
    // Disable with reloader.disableServerLogs()
    reloader.enableServerLogs()

    // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
    //
    //   * click with "c" key pressed to open at caller location
    //   * click with "d" key pressed to open at function component definition location
    let keyDown
    window.addEventListener("keydown", e => keyDown = e.key)
    window.addEventListener("keyup", _e => keyDown = null)
    window.addEventListener("click", e => {
      if(keyDown === "c"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtCaller(e.target)
      } else if(keyDown === "d"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtDef(e.target)
      }
    }, true)

    window.liveReloader = reloader
  })
}

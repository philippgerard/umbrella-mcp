# Console LiveView contract

## Contents

- [Design system](#design-system)
- [Forms and HEEx](#forms-and-heex)
- [Streams](#streams)
- [JavaScript interop](#javascript-interop)
- [Uploads and reloads](#uploads-and-reloads)
- [Testing](#testing)
- [Known test and bundle traps](#known-test-and-bundle-traps)

## Design system

- Use `<.console_layout active={...}>`.
- Reuse shared components from `console/components.ex`.
- Put styles in the `tc-*` system scoped to `.console` in
  `apps/mcp_web/assets/css/app.css`; do not create per-page design systems.
- Navigation shortcuts are defined in `assets/js/app.js`. Keep numbered navigation
  and utility shortcuts consistent with the sidebar.
- Only `app.js` and `app.css` ship. Do not reference external source files or write
  raw inline scripts in templates.
- Keep Tailwind v4's `@import "tailwindcss"` syntax and never use `@apply`.

## Forms and HEEx

- Use `~H` and `.html.heex`, never `~E`.
- Build forms with `Phoenix.Component.form/1` and `inputs_for/1`.
- Assign forms with `to_form/2`; pass `@form` to `<.form>` and access fields as
  `@form[:field]`. Never drive templates from changesets or use `<.form let={f}>`.
- Give forms, buttons, upload roots, dialogs, streamed containers, hooks, and other
  key elements stable, unique DOM IDs.
- Use `<.input>` for form controls.
- Use HEEx class lists for multiple classes:

  ```heex
  class={[
    "base classes",
    @active && "active classes",
    if(@kind == :danger, do: "danger", else: "normal")
  ]}
  ```

- Use `<%= ... %>` for block constructs in element bodies and `{...}` for values
  and attributes.
- Use `phx-no-curly-interpolation` around literal JavaScript or JSON examples.
- Use `<%= for ... do %>` for rendered collections, not `Enum.each`.
- Use HEEx comments: `<%!-- comment --%>`.
- Elixir has `if/else`, not `else if`; use `cond` or `case`.

## Streams

Use LiveView streams for rendered collections:

- `stream/3` for initial or appended items;
- `stream(..., reset: true)` after refetching or filtering;
- `stream_insert/3` for updates;
- `stream_delete/3` for deletion.

The parent needs a stable ID and `phx-update="stream"`. Render
`@streams.<name>` and use each generated stream ID on its child.

Streams are not enumerable and do not provide counts or emptiness. Track counts
and empty-state facts in separate assigns. Refetch and reset the stream instead of
filtering it in memory.

When another assign changes rendering inside stream items, re-stream the affected
items as well as updating the assign.

Never use deprecated `phx-update="append"` or `"prepend"`.

## JavaScript interop

- Use `<.link navigate={...}>` and `<.link patch={...}>`, plus
  `push_navigate/2` and `push_patch/2`; never deprecated redirect helpers.
- Avoid LiveComponents unless they solve a specific state or lifecycle problem.
- A hook that owns its DOM needs both a unique ID and `phx-update="ignore"`.
- Template-local JavaScript uses a colocated hook:

  ```heex
  <script :type={Phoenix.LiveView.ColocatedHook} name=".HookName">
    export default {
      mounted() {}
    }
  </script>
  ```

- Colocated hook names begin with `.`.
- External hooks live under `assets/js/` and are registered with `LiveSocket`.
- Rebind or return the socket from `push_event/3`.
- Use `this.handleEvent` for server-to-client events and `this.pushEvent` for
  client-to-server events with replies.

## Uploads and reloads

The document vault is the canonical uploader pattern:

- `auto_upload: true`;
- consume each entry in the progress callback when it completes;
- no submit button;
- retain a no-op `phx-submit` so Enter cannot navigate away.

A consumed entry leaves the upload configuration, so `max_entries` limits one
selection rather than the session. Keep the flow able to accept another selection
after completed entries drain.

Vault ingestion emits several PubSub messages per document. Coalesce reloads with
a `reload_pending?` flag and `Process.send_after/3`; do not query and rerender on
every transition.

## Testing

- Use `Phoenix.LiveViewTest` and `LazyHTML`.
- Drive forms with `render_change/2` and `render_submit/2`.
- Select the stable DOM IDs introduced by the implementation.
- Assert outcomes and key elements with `element/2` and `has_element?/2`; do not
  compare raw HTML or rely on mutable prose.
- Start with narrow render coverage, then add isolated interaction tests.
- When a selector fails, inspect only the relevant `LazyHTML` fragment.
- For sensitive mutations, also follow `$approval-surface` and cover the exact
  persisted row, review hold, ceremony nonce, stale callbacks, approve later,
  discard, drift, one-time execution, focus, and payload-free notices.
- Use a real browser smoke check for focus trapping, keyboard shortcuts, responsive
  dialogs, and multi-entry upload behavior that the test harness cannot model.

## Known test and bundle traps

### UploadClient linkage

Under `LiveViewTest`, one `file_input` starts one linked `UploadClient` with a
channel per entry. Consuming the first entry can stop the client and its sibling
channels, causing the second `render_upload/2` to exit. Real browsers use separate
channels and are unaffected.

Do not claim that unconsumed sibling entries remain observable in the test
harness. Assert `max_entries` at preflight and verify actual batch behavior in a
browser.

### Validation events

`render_upload/2` performs upload allowance and preflight but does not fire the
form's `"validate"` event. Derive upload state from `conf.entries`, which is
authoritative in both the browser and tests.

### Minified JavaScript

With esbuild minification and automatic semicolon insertion, a statement without
a trailing semicolon directly above an IIFE can become a function call. Keep the
load-bearing leading semicolon on the `app.js` IIFE and verify the minified bundle,
not only source JavaScript.

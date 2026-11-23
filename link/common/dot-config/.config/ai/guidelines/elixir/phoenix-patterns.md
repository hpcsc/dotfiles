# Elixir Phoenix Patterns

These rules apply when the project uses Phoenix and LiveView.

A LiveView is a process that lives as long as the WebSocket. `mount/3` runs twice, every event is a message that the client can forge, and everything that a template renders goes to the browser. A reader who knows only request and response code misses all three.

## LiveView Lifecycle

### `mount/3` runs twice

The first run is the HTTP render, before the socket connects. The second run is on the connected socket. The first process ends after its render.

- The disconnected mount runs no query and no external call. Load data with `assign_async/3` or `start_async/3`: they start their task only when the socket is connected.
- Subscribe to PubSub only when `connected?(socket)` is true.
- Read what the task needs from the socket before you start it. A function that reads `socket.assigns` copies the whole socket into the task.
- Build an `AsyncResult` only through its functions (`AsyncResult.loading/0`, `ok/2`, `failed/2`), never as a struct literal.

```elixir
# ✅ Good — nothing runs twice, and the task gets only the scope
def mount(_params, _session, socket) do
  scope = socket.assigns.current_scope
  if connected?(socket), do: Phoenix.PubSub.subscribe(MyApp.PubSub, Billing.topic(scope))
  {:ok, assign_async(socket, :invoices, fn -> {:ok, %{invoices: Billing.list_invoices(scope)}} end)}
end

# ❌ Avoid — the query runs on the HTTP render and again on connect
def mount(_params, _session, socket) do
  {:ok, assign(socket, :invoices, Billing.list_invoices(socket.assigns.current_scope))}
end
```

### Each callback checks again

- `handle_event/3` checks the permission on its first line, before it reads or writes anything. `on_mount` runs on mount only, and a client can send any event to a mounted view.
- `handle_params/3` runs again on every `push_patch` and every patch link. Its params are untrusted: load the resource through the current user's scope each time.
- A resource id from params or an event is only a key. Load the resource through the scope, so that an id of another user's record finds nothing.
- The identity comes from the session through `on_mount`. Never take it from params, from an event, or from an assign that an event sets.

### Assigns

- Assigns hold only what the template renders.
- A list that can grow past about 100 rows uses `stream/3`. A plain assign keeps every row in the process and sends the whole list again on each change.

## State That Survives a Deploy

A deploy, a crash or a network drop ends the LiveView process. On reconnect, `mount/3` runs again with empty assigns.

- **UI state lives in the URL:** the tab, the filters, the sort, the page, the selected item, an open dialog or step. Change it with `<.link patch={...}>` or `push_patch/2`, and read it in `handle_params/3`.
- **Data that a user types to create or edit a record stays out of the URL.** LiveView form recovery brings it back.
- **Every form that a user types into has an `id` and a `phx-change`.** After a reconnect, form recovery finds the form by its `id` and sends the old values as its `phx-change` event.
- **A form behind a background load renders an empty form while it loads,** with the same `id` and `phx-change`. Its `phx-change` handler keeps the params, and the real form is built from them when the data arrives.
- **A confirm step keeps the form rendered and hidden,** with the same `id` and `phx-change`, so its values recover.
- A full browser refresh does not recover a form. Save a draft to the database only when the work must outlive the session.

Smells: a `push_patch` of entered record data from a `phx-change` handler; a form with no `id` or no `phx-change`; a form that renders only after the load; a confirm step that removes the form.

## Navigation

- A link from one LiveView to another uses `<.link navigate={~p"..."}>`, and a link inside the same LiveView uses `patch`. `href` is for controller routes, external pages, and a deliberate move to another `live_session`.
- Each area of the app (for example the admin area and the signed-in app) is one `live_session`. When views in one area need different permissions, check them in an `on_mount` hook for each view, not with a second `live_session`.
- Why: `href` between LiveViews closes the socket, loads the JavaScript again and mounts the target twice. A `navigate` into another `live_session` is worse: LiveView sends the join, refuses it, logs a warning, and then reloads the page anyway.
- Test: assert `[data-phx-link="redirect"]` on the link itself.

## LiveView Modules

- The only `~H` in a LiveView module is `render/1`. Other function components go in a sibling module, such as `invoice_live/toolbar.ex`, that calls no context and does no IO.
- Context calls happen only in the LiveView module, so a reader finds every state change and every IO in one file.
- Callbacks come first. Private functions follow in the order that the callbacks call them.

## What Reaches the Browser

Assigns stay on the server. These go to the browser: what a template renders, every `phx-value-*` attribute, and every `push_event/3` payload.

- A secret, a token or an API key never reaches the browser. Personal data reaches it only as rendered HTML on a page that shows it on purpose, never in a hook payload or a `phx-value-*` attribute.
- `~H` escapes every interpolation. Never call `raw/1` on user input or on stored data.
- Never call `String.to_atom/1` on params or an event payload. Use `String.to_existing_atom/1` or a map from the allowed strings to atoms.

## Controllers

- An `on_mount` hook protects LiveViews only. A controller action, such as a download or an export, checks the permission itself and loads every record through the identity in `conn.assigns`, never through an id of a tenant or user from params.
- A controller never matches `{:ok, x} = Context.fun(...)`. An expected `{:error, reason}` then becomes a `MatchError` and a 500. Use `case`, or `with` and `action_fallback`.

## Release Config

- Read environment variables in `config/runtime.exs`, never with `System.get_env/1` in `config/config.exs`, `config/prod.exs` or a module attribute. A read at compile time puts the build machine's value into the release.
- A required variable stops the boot when it is missing. It never falls back to a default.
- `Application.compile_env/3` is for values that are fixed at build time, such as which module implements a behaviour. It is never for a secret.
- In production, `check_origin` names the real host. It is never `false`.

## Tests

- Test a LiveView with `Phoenix.LiveViewTest`: `live/2`, then `render_click/2`, `render_submit/2` and `render_patch/2`. Assert a redirect with `assert_redirect/2`.
- When the view uses `assign_async/3` or `start_async/3`, call `render_async/1` before you assert, and before the test ends. Otherwise the task runs its query after the sandbox owner exits, and the log gets an ownership error that does not fail the test.
- When an element appears only after the async load, call `render_async/1` before you click it.
- Quote attribute values in selectors: `~s|[phx-value-id="#{id}"]|`. An unquoted UUID is not a valid selector.
- Each event that checks a permission has a test where a user without the permission sends the event, and the test reads back that nothing changed.
- A LiveView, a `Task` and an Oban job run in a process other than the test. A fake that sends to `self()` then sends to that process, and the test receives nothing. Give the fake the test's pid, or use a fake that finds its owner through `$callers`, such as one built on `NimbleOwnership` or a Mox mock with `allow/3`.

## Review Checklist

- [ ] The disconnected mount runs no query; data loads through `assign_async/3` or `start_async/3`
- [ ] PubSub subscriptions sit behind `connected?/1`
- [ ] No async function reads `socket.assigns`
- [ ] Every `handle_event/3` checks the permission on line one; `handle_params/3` loads its resource through the scope
- [ ] Identity comes from `on_mount`, never from params or an event
- [ ] Lists that can pass about 100 rows use streams
- [ ] UI state lives in the URL; entered record data does not
- [ ] Every form a user types into has an `id` and a `phx-change`, also while it loads and in a confirm step
- [ ] Links between LiveViews use `navigate` inside one `live_session`
- [ ] Only `render/1` holds `~H` in a LiveView module; components do no IO
- [ ] No secret or personal data in `phx-value-*`, `push_event/3` or `raw/1`
- [ ] Controllers check the permission themselves and never bare-match `{:ok, _}`
- [ ] Env vars are read in `config/runtime.exs`, and a missing required one stops the boot
- [ ] LiveView tests call `render_async/1` when the view loads data in the background
- [ ] Each permission check has a test for the denied path

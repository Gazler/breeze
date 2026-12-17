# Breeze

<picture>
  <img src="./doc_src/images/logo.svg" alt="Breeze logo" width="128" />
</picture>

Breeze ([defbreeze.com](https://defbreeze.com)) is a TUI library with a
LiveView-inspired API, built without third-party NIFs.


Breeze is built on top of [Termite](https://github.com/Gazler/termite) and
[BackBreeze](https://github.com/Gazler/back_breeze).


## Features

- LiveView-style API
- `mount/2`
- `handle_event/3`
- Function components
- Attributes
- Slots
- Scrollable viewports through implicit modifiers (`scroll_y`, `scroll_x`,
  `scroll`)
- Minimum-width breakpoints for responsive terminal layouts
- Built-in blocks for common interface patterns (`list`, `dropdown`, `tabs`,
  `markdown`, `scroll`, `split`, `panel`, `modal`)

## Template runtime

Breeze ships with its own `~H` sigil and template runtime, with no dependency on
`phoenix_live_view`.

Its syntax is intentionally familiar to HEEx users, including `@assigns`,
function components, slots, `:for`, and `:if`.

## Installation

Add `breeze` to the dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:breeze, "~> 0.5.5"}
  ]
end
```

Breeze uses BackBreeze's bounded render cache. Add `:os_mon` to your
application's `extra_applications` so the cache can size itself from the
available system memory:

```elixir
def application do
  [
    extra_applications: [:logger, :os_mon]
  ]
end
```

BackBreeze does not start `:os_mon` transitively. If it is unavailable, startup
logs a warning and the render cache uses a conservative 256 MiB limit. To use
only the memory supervisor without disk-space alarms or CPU monitoring, add
this to your application configuration:

```elixir
config :os_mon,
  start_cpu_sup: false,
  start_disksup: false
```

Alternatively, configure an explicit cache limit to avoid `:os_mon` and
suppress the warning:

```elixir
config :back_breeze, render_cache_max_memory_bytes: 256 * 1_024 * 1_024
```

The ExDoc documentation includes API references and previews of the built-in
blocks.

## Formatter

Breeze includes a `mix format` plugin for `~H` templates:

```elixir
# .formatter.exs
[
  plugins: [Breeze.HTMLFormatter],
  import_deps: [:breeze],
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"]
]
```

## Examples

```elixir
Mix.install([{:breeze, "~> 0.5.5"}])

defmodule Demo do
  use Breeze.View
  import Breeze.Blocks

  def mount(_opts, term) do
    {:ok,
     term
     |> assign(counter: 0)
     |> put_local_keybindings([
       {"ArrowUp", "Increment"},
       {"ArrowDown", "Decrement"}
     ])}
  end

  def render(assigns) do
    ~H"""
    <box class="grid grid-cols-1 grid-rows-2 w-screen h-screen">
      <box class="text-5 font-bold">Counter: {@counter}</box>
      <box class="h-1 bg-panel overflow-hidden">
        <.keybinding_bar keybindings={@breeze.keybindings}/>
      </box>
    </box>
    """
  end

  def handle_event(:input, %{"key" => "ArrowUp"}, term), do:
    {:noreply, assign(term, counter: term.assigns.counter + 1)}

  def handle_event(:input, %{"key" => "ArrowDown"}, term), do:
    {:noreply, assign(term, counter: term.assigns.counter - 1)}

  def handle_event(_, _, term), do: {:noreply, term}
end

Breeze.Example.run(
  [
    view: Demo,
    global_keybindings: [{"q", "Quit", fn _event, term -> {:stop, term} end}]
  ],
  keep_alive: :infinity
)
```

Explore more applications in the
[examples directory](https://github.com/Gazler/breeze/tree/master/examples).

## Resizable panes

Import `Breeze.Blocks` and give `<.split>` two panes. The first pane starts at
`initial` percent of the space left after the divider. Each pane can set a
minimum size in cells. Use `direction="vertical"` to stack the panes.

```heex
<.split id="workspace" initial={65}>
  <:pane min={20}>Conversation</:pane>
  <:pane min={10}>Side chat</:pane>
</.split>
```

Use `mouse: [mode: :motion]` to highlight the divider on hover and drag.
With `mouse: [mode: :drag]` it only responds to dragging. The divider stays
out of the Tab order by default. A `focusable` split also highlights on
keyboard focus. Bind `resize_split(term, "workspace", 2)` to grow the
first pane by two cells or pass `-2` to shrink it. Try both in
`mix run examples/split.exs`.

Set `br-change="resized"` on the split to receive `%{first: 24, second: 55}`
as the divider moves. The example uses `split_sizes/2` to display both widths
and notify listeners once the sizes settle, including after a keyboard or
terminal resize.

## Session lifecycle

`Breeze.Server.start_link/1` returns the public PID for the complete terminal
session. Stop it explicitly when an owning process needs to close the session:

```elixir
{:ok, session} = Breeze.Server.start_link(view: Demo)
:ok = Breeze.Server.stop(session)
```

A view can also return `{:stop, term}` from its event lifecycle. Either path
restores the terminal and ends only that session; it never halts the host VM.
Use `Breeze.Server.run/1` when a caller should block until an interactive
session exits.

## Inline mode

Use `screen: :inline` to draw below existing terminal output and leave the final
frame visible when the session exits:

```elixir
Breeze.Server.run(view: Demo, screen: :inline)
```

The live region grows and shrinks with the view, up to the terminal height.
Set `inline_height: 5` to reserve five rows for an input or status area. This
also sets the view's available height, so `h-screen` fills those five rows.
Resizing the terminal caps the region at the available height.

The live region uses the OSC 133 redraw hint so supporting terminals, including
Kitty and Ghostty, can discard its old contents before resize reflow. Other
terminals still redraw from the region's origin, but may leave old frame fragments
in scrollback if reflow moves them offscreen before Breeze can clear them.

To build a transcript, append completed text above the live region:

```elixir
# Inside a view callback:
term
|> append_scrollback("Request completed.")
|> assign(status: :ready)

# From another process, using the session PID:
Breeze.Server.append_scrollback(session, "Request completed.")

# ANSI colors and text styles are supported:
append_scrollback(term, IO.ANSI.format([:green, "Request completed."], true))

# RGB tuples, #RGB and #RRGGBB colors work through Termite:
output =
  Termite.Style.foreground("#ff5511")
  |> Termite.Style.render_to_string("Retrying the request.")

append_scrollback(term, output)

# OSC 8 hyperlinks are supported too:
append_scrollback(term, "\e]8;;https://hexdocs.pm/breeze/\e\\Breeze docs\e]8;;\e\\")
```

History is wrapped to the terminal width and ends with a newline. ANSI colors
and text styles (SGR) and OSC 8 hyperlinks are preserved. Styles are reset and
hyperlinks are closed before redrawing the live region.
Other terminal controls, including cursor movement, screen clearing and clipboard
access, are removed. Untrusted text can still affect its own appearance through
styles such as conceal and supply its own link destinations.

History enters the terminal's normal scrollback as the screen fills. Only the
live region remains interactive. Write through these helpers while the session
is running so Breeze can keep track of its position. Direct `IO.puts` or
uncaptured logger output can disrupt the display.

Keep `mouse: false` (the default) for normal mouse-wheel scrollback and text
selection. Enabling `mouse: true` or a mouse-tracking mode sends mouse events,
including wheel events, to Breeze, so ordinary wheel scrolling generally stops
browsing the terminal's history. The scrollback itself is still retained.

Run `mix run examples/inline.exs` for an interactive transcript example.

## Storybook

Place stories in `storybook/*.story.exs`, then launch the interactive browser
from your project:

```bash
mix breeze.storybook
```

Drag either divider or use Alt+Left/Right to resize the sidebar and
Alt+Up/Down to resize the preview. Press `d` to hide or restore Story Details.

Use `--directory` to load another story directory or `--file` to open a single
story. The task inherits the project's development reload, inspector, error,
logger, and `:storybook_theme` configuration. Use `--theme`, `--[no-]reload`,
or `--[no-]inspector` to override the corresponding settings.

## SSH

Breeze applications can run over SSH. Each client receives an independent
terminal session backed by `Termite.SSH`:

```elixir
:application.ensure_all_started(:ssh)

defmodule DemoEntrypoint do
  def start_link(opts) do
    session = Keyword.fetch!(opts, :session)

    Breeze.Server.start_link(
      view: Demo,
      start_opts: [username: session.username],
      terminal_opts: Termite.SSH.Session.terminal_opts(session)
    )
  end
end

{:ok, _daemon} = Termite.SSH.start_link(
  port: 2222,
  auth: [{"alice", "secret"}],
  allow_insecure_auth: true,
  system_dir: "priv/ssh",
  entrypoint: {DemoEntrypoint, []}
)
```

Connect with any standard SSH client:

```bash
ssh -p 2222 alice@localhost
```

Run the included SSH counter example with:

```bash
elixir examples/ssh/ssh_counter.exs
```

For a more complete demonstration based on the posting example, run:

```bash
elixir examples/ssh/ssh_posting.exs
```

The authenticated username is injected into `mount/2` via `start_opts` as
`opts[:username]`.

For a supervised local listener, see
[Serve a Breeze App over SSH](doc_src/guides/ssh.md). When it is ready to share,
[deploy the SSH application to Fly.io](doc_src/guides/fly_io.md).

## Testing

Use `Breeze.Test` to write deterministic view tests:

```elixir
defmodule MyApp.CounterTest do
  use ExUnit.Case, async: true

  test "counter snapshot" do
    session = Breeze.Test.start!(MyApp.CounterView, size: {30, 5})
    on_exit(fn -> Breeze.Test.stop(session) end)

    assert Breeze.Test.render_text!(session) =~ "Counter: 0"

    assert {:noreply, _focused, true} = Breeze.Test.input(session, "ArrowUp")
    assert Breeze.Test.render_text!(session) =~ "Counter: 1"
  end
end
```

`render!/2` preserves raw terminal escape sequences for snapshot assertions;
`render_text!/2` removes styling for ordinary content assertions. Tests can
also target rendered IDs with `focus/2`, `click/3`, `wheel/4`, and `element/2`,
or rebind a session returned by `resize/2` to exercise responsive layouts.

## Ecosystem

- **breeze_charts** — Sparklines, line charts, and grouped or stacked bar charts.
  [GitHub](https://github.com/Gazler/breeze_charts) · [Hex](https://hex.pm/packages/breeze_charts) · [HexDocs](https://hexdocs.pm/breeze_charts)
- **breeze_timeline** — An opt-in runtime timeline for inspecting and restoring view state.
  [GitHub](https://github.com/Gazler/breeze_timeline) · [Hex](https://hex.pm/packages/breeze_timeline) · [HexDocs](https://hexdocs.pm/breeze_timeline)

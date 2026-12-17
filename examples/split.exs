defmodule SplitExample do
  @moduledoc """
  Pass `start_opts: [resize_listeners: [self()]]` when starting the view to
  receive `{:split_resized, "browser", %{first: file_cols, second: preview_cols}}`
  after the widths have been stable for 100 ms.
  """

  use Breeze.View
  import Breeze.Blocks

  def mount(opts, term) do
    files = __DIR__ |> Path.join("*.exs") |> Path.wildcard() |> Enum.map(&Path.basename/1)

    {:ok,
     term
     |> assign(
       files: files,
       resize_listeners: opts[:resize_listeners] || [],
       resize_timer: nil,
       published: nil
     )
     |> preview(hd(files))
     |> focus("files")
     |> put_local_keybindings([
       {"[", "Narrow", fn _, term -> resized(resize_split(term, "browser", -2)) end},
       {"]", "Widen", fn _, term -> resized(resize_split(term, "browser", 2)) end},
       {"=", "Reset", fn _, term -> resized(reset(term, "browser")) end},
       {"Tab", "Switch pane"},
       {"q", "Quit", fn _, term -> {:stop, term} end}
     ])}
  end

  def render(assigns) do
    assigns = assign(assigns, sizes: split_sizes(assigns.breeze, "browser"))

    ~H"""
    <box class="grid grid-cols-1 w-screen h-screen bg-panel">
      <box class="inline w-full h-1 pl-1 bold overflow-hidden">
        <box>Breeze examples</box>
        <box :if={@sizes} class="pl-2 text-primary">
          Files {@sizes.first} · Preview {@sizes.second}
        </box>
        <box class="pl-2 text-muted">Drag the divider or press [ and ]</box>
      </box>
      <.split id="browser" initial={30} br-change="resized">
        <:pane min={12}>
          <.list
            id="files"
            list-initial-index={0}
            br-change="preview"
            class="w-full h-full border-none"
          >
            <:item :for={file <- @files} value={file}>{file}</:item>
          </.list>
        </:pane>
        <:pane min={20}>
          <.scroll id="preview" class="w-full h-full pl-1 pr-1 focus:scrollbar-primary">
            {@source}
          </.scroll>
        </:pane>
      </.split>
      <.keybinding_bar keybindings={@breeze.keybindings} class="inline w-full h-1 pl-1"/>
    </box>
    """
  end

  def handle_event("preview", %{value: file}, term), do: {:noreply, preview(term, file)}
  def handle_event("resized", _sizes, term), do: resized(term)
  def handle_event(_, _, term), do: {:noreply, term}

  def handle_info(:resize, term), do: resized(term)

  def handle_info({:timeout, ref, :publish_resize}, %{assigns: %{resize_timer: ref}} = term) do
    sizes = split_sizes(term, "browser")

    if sizes && sizes != term.assigns.published do
      for pid <- term.assigns.resize_listeners, do: send(pid, {:split_resized, "browser", sizes})
    end

    {:noreply, assign(term, resize_timer: nil, published: sizes), invalidate: false}
  end

  def handle_info(_, term), do: {:noreply, term, invalidate: false}

  # Read the final layout once, even when a drag produces many changes.
  defp resized(term) do
    if term.assigns.resize_timer, do: Process.cancel_timer(term.assigns.resize_timer)
    timer = :erlang.start_timer(100, self(), :publish_resize)
    {:noreply, assign(term, resize_timer: timer)}
  end

  defp preview(term, file) do
    source = File.read!(Path.join(__DIR__, file))
    term |> reset("preview") |> assign(source: source)
  end
end

Breeze.Example.run(
  view: SplitExample,
  mouse: [mode: :motion],
  theme: Breeze.Theme.builtin(:gruvbox)
)

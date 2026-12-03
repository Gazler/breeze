defmodule HostPicker do
  use Breeze.View
  import Breeze.Blocks

  @hosts ~w(bastion-01 api-01 api-02 api-03 worker-01 worker-02 worker-03 db-primary db-replica)
  @width max(20, Enum.max(Enum.map(@hosts, &String.length/1)) + 3)

  def mount(_opts, term) do
    {:ok, term |> assign(hosts: @hosts, host: hd(@hosts), width: @width) |> focus("hosts")}
  end

  def render(assigns) do
    ~H"""
    <box class={"w-#{min(@width, @breeze.terminal.width)} h-screen bg-panel"}>
      <box :if={@breeze.terminal.height > 1} class="h-1 w-full font-bold overflow-hidden">
        Pick an EC2 host
      </box>
      <.list
        id="hosts"
        br-change="highlight"
        list-selected={@host}
        list-scroll-padding={0}
        class={"border-none h-#{max(@breeze.terminal.height - 1, 1)}"}
      >
        <:item :for={host <- @hosts} value={host}>{host}</:item>
      </.list>
    </box>
    """
  end

  def handle_event("highlight", %{value: host}, term), do: {:noreply, assign(term, host: host)}

  def handle_event(:input, %{"key" => "Enter"}, term) do
    {:stop, append_scrollback(term, "Selected host: #{term.assigns.host}")}
  end

  def handle_event(:input, %{"key" => key}, term) when key in ["Escape", "q"], do: {:stop, term}
  def handle_event(_, _, term), do: {:noreply, term}
end

unless Breeze.Example.load_only?() do
  {opts, args} = OptionParser.parse!(System.argv(), strict: [height: :string])
  if args != [], do: Mix.raise("Usage: mix run examples/host_picker.exs [--height ROWS]")

  height = opts[:height] || System.get_env("BREEZE_HOST_PICKER_HEIGHT", "6")

  case Integer.parse(height) do
    {rows, ""} when rows > 0 ->
      Breeze.Example.run(view: HostPicker, screen: :inline, inline_height: rows, theme: :system)

    _ ->
      Mix.raise("Expected a positive integer for the picker height, got #{inspect(height)}")
  end
end

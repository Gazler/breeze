defmodule Breeze.Storybook.Stories.Blocks.SplitStory do
  use Breeze.Storybook.Story

  def story do
    %{
      id: "split",
      title: "Split",
      description: "Drag the divider to resize the panes.",
      notes: [
        "Enable mouse: [mode: :motion] on the server.",
        "Use resize_split/3 in a keybinding to move the divider without changing focus."
      ],
      source: """
      <.split id="workspace" initial={65} class="w-42 h-6 border">
        <:pane min={12}>Conversation</:pane>
        <:pane min={10}>Side chat</:pane>
      </.split>
      """
    }
  end

  def render(assigns) do
    ~H"""
    <.split id="workspace" initial={65} class="w-42 h-6 border">
      <:pane min={12}>Conversation</:pane>
      <:pane min={10}>Side chat</:pane>
    </.split>
    """
  end
end

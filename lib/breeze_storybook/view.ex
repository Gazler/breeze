defmodule Breeze.Storybook do
  @moduledoc """
  Root view for the interactive Breeze Storybook browser.

  Start a project's Storybook with the included Mix task:

      mix breeze.storybook

  It can also be started like any other Breeze application by passing Storybook
  configuration through `:start_opts`:

      Breeze.Server.start_link(
        view: Breeze.Storybook,
        mouse: [mode: :motion],
        start_opts: [directory: "storybook"]
      )

  The supported options are:

    * `:directory` - directory containing story files. Defaults to
      `"storybook"`.
    * `:file` - optional story file to load instead of scanning the directory.
  """

  use Breeze.View
  import Breeze.Blocks

  alias Breeze.Storybook.Registry

  @impl Breeze.View
  def mount(opts, term) do
    story_directory = Keyword.get(opts, :directory, "storybook")
    story_file = Keyword.get(opts, :file)
    registry_opts = storybook_registry_opts(story_file)
    stories = Registry.stories(story_directory, registry_opts)
    current = Registry.first_story(story_directory, registry_opts)

    {:ok,
     term
     |> switch_theme(theme_id(term.theme_source || term.theme))
     |> Map.put(:global_keybindings, storybook_global_keybindings())
     |> assign(
       story_directory: story_directory,
       story_file: story_file,
       stories: stories,
       current_story_id: current && current.id,
       current_variant_id: first_variant_id(current),
       show_details: true,
       show_debug: false
     )
     |> focus("storybook-nav")}
  end

  @impl Breeze.View
  def render(assigns) do
    current_story = current_story(assigns)
    current_variant = current_variant(current_story, assigns[:current_variant_id])
    variants = Map.get(current_story, :variants, [])
    description = variant_field(current_variant, current_story, :description)
    notes = variant_field(current_variant, current_story, :notes)

    assigns =
      assign(assigns,
        current_story: current_story,
        story_description: description,
        story_note_rows: Enum.with_index(notes),
        story_source: variant_field(current_variant, current_story, :source),
        storybook_keybindings: storybook_keybinding_hints(),
        preview: %{
          current_story: current_story,
          current_variant: current_variant,
          preview_title: preview_title(current_story, current_variant),
          variants: variants,
          story_description: description,
          preview_story_assigns: preview_story_assigns(assigns[:current_variant_id]),
          header_height: if(variants == [], do: 2, else: 3)
        }
      )

    ~H"""
    <box class="grid grid-cols-1 width-screen height-screen bg">
      <.split
        id="storybook-nav-split"
        initial={25}
        class="padding-left-1 padding-right-1"
        divider_class="bg-panel"
        active_divider_class="bg-panel"
      >
        <:pane min={18}>
          <.panel id="storybook-nav-panel" class="width-full height-full">
            <:title>Storybook</:title>
            <box class="width-full height-full overflow-hidden">
              <.list
                id="storybook-nav"
                variant="muted"
                br-change="select_story"
                list-selected={@current_story_id}
                class="height-full border-0 focus:border-0"
              >
                <:item :for={story <- @stories} value={story.id}>{story.title}</:item>
              </.list>
            </box>
          </.panel>
        </:pane>
        <:pane min={30}>
          <.split
            :if={@show_details}
            id="storybook-preview-split"
            direction="vertical"
            divider_class="bg-panel"
            active_divider_class="bg-panel"
          >
            <:pane min={7}>
              <.preview {@preview}/>
            </:pane>
            <:pane min={4}>
              <.panel id="storybook-details" class="width-full height-full" focus_within={false}>
                <:title>Story Details</:title>
                <box
                  id="storybook-details-scroll"
                  implicit={Breeze.Implicit.Scroll}
                  class="width-full height-full bg-panel overflow-scroll scrollbar-arrows"
                >
                  <box class="bold width-full">Description</box>
                  <box id="storybook-detail-description" class="text-muted width-full">
                    {@story_description}
                  </box>
                  <box>
                  </box>
                  <box class="text-muted width-full">Group: {@current_story.group}</box>
                  <box class="text-muted width-full">Module: {inspect(@current_story.module)}</box>
                  <box :if={@story_source} class="text-muted width-full">Source:</box>
                  <box :if={@story_source} id="storybook-detail-source" class="text-muted width-full">
                    {@story_source}
                  </box>
                  <box>
                  </box>
                  <box class="bold width-full">Notes</box>
                  <box
                    :for={{note, index} <- @story_note_rows}
                    id={"storybook-detail-note-#{index}"}
                    class="text-muted width-full"
                  >
                    • {note}
                  </box>
                  <box :if={@story_note_rows == []} class="text-muted width-full">No notes yet.</box>
                </box>
              </.panel>
            </:pane>
          </.split>
          <.preview :if={!@show_details} {@preview}/>
        </:pane>
      </.split>
      <box class="height-1 bg-panel overflow-hidden">
        <.keybinding_bar keybindings={@storybook_keybindings}/>
      </box>
      <box :if={@show_debug} class="fixed right-0 bottom-1 width-42 height-24 layer-50">
        <live
          id="debug"
          view={Breeze.Debug}
          start_opts={[width: 42, height: 24]}
          class="width-full height-full"
        >
        </live>
      </box>
    </box>
    """
  end

  defp preview(assigns) do
    ~H"""
    <.panel id="storybook-preview-panel" class="width-full height-full" focus_within={false}>
      <:title>{@preview_title}</:title>
      <box class="grid grid-cols-1 width-full height-full bg-panel overflow-hidden">
        <box class={"width-full height-#{@header_height} overflow-hidden"}>
          <box :if={@variants != []} class="width-full">
            <.tabs
              id="storybook-variant-tabs"
              selected={@current_variant.id}
              variant="underline"
              panel={false}
              br-change="select_variant"
              class="width-full height-2 bg-panel"
            >
              <:tab :for={variant <- @variants} value={variant.id} label={variant.label}>
                <box>
                </box>
              </:tab>
            </.tabs>
          </box>
          <box class="text-muted">{@story_description}</box>
        </box>
        <box class="width-full height-full overflow-hidden bg-panel">
          <live
            id="storybook-preview"
            view={@current_story.module}
            start_opts={[directory: @current_story.directory, file: @current_story.file]}
            assigns={@preview_story_assigns}
            class="width-full height-full bg-panel"
          >
          </live>
        </box>
      </box>
    </.panel>
    """
  end

  @impl Breeze.View
  def handle_event("select_story", %{value: story_id}, term) do
    story =
      Registry.story(
        story_id,
        term.assigns.story_directory,
        storybook_registry_opts(term.assigns[:story_file])
      )

    {:noreply,
     assign(term, current_story_id: story_id, current_variant_id: first_variant_id(story))}
  end

  def handle_event("select_variant", %{value: variant_id}, term) do
    {:noreply, assign(term, current_variant_id: variant_id)}
  end

  def handle_event(_, %{"key" => "F2"}, term) do
    {:noreply, assign(term, show_debug: !term.assigns.show_debug)}
  end

  def handle_event(_, %{"key" => "F3"}, term) do
    {:noreply, cycle_storybook_theme(term)}
  end

  def handle_event(_, %{"key" => "d"}, term) do
    {:noreply, toggle_story_details(term)}
  end

  def handle_event(_, %{"ctrlKey" => true, "key" => "ArrowLeft"}, term) do
    {:noreply, term |> step_variant(-1) |> focus("storybook-variant-tabs")}
  end

  def handle_event(_, %{"ctrlKey" => true, "key" => "h"}, term) do
    {:noreply, term |> step_variant(-1) |> focus("storybook-variant-tabs")}
  end

  def handle_event(_, %{"ctrlKey" => true, "key" => "ArrowRight"}, term) do
    {:noreply, term |> step_variant(1) |> focus("storybook-variant-tabs")}
  end

  def handle_event(_, %{"ctrlKey" => true, "key" => "l"}, term) do
    {:noreply, term |> step_variant(1) |> focus("storybook-variant-tabs")}
  end

  def handle_event(_, %{"ctrlKey" => true, "key" => "ArrowUp"}, term) do
    {:noreply, term |> step_story(-1) |> focus("storybook-nav")}
  end

  def handle_event(_, %{"ctrlKey" => true, "key" => "k"}, term) do
    {:noreply, term |> step_story(-1) |> focus("storybook-nav")}
  end

  def handle_event(_, %{"ctrlKey" => true, "key" => "ArrowDown"}, term) do
    {:noreply, term |> step_story(1) |> focus("storybook-nav")}
  end

  def handle_event(_, %{"ctrlKey" => true, "key" => "j"}, term) do
    {:noreply, term |> step_story(1) |> focus("storybook-nav")}
  end

  def handle_event(_, %{"key" => "q"}, term), do: {:stop, term}

  def handle_event(_change, _event, term), do: {:noreply, term}

  @impl Breeze.View
  def handle_info(_message, term), do: {:noreply, term}

  defp current_story(assigns) do
    Enum.find(assigns.stories, &(&1.id == assigns.current_story_id)) ||
      Registry.first_story(assigns.story_directory, storybook_registry_opts(assigns[:story_file]))
  end

  defp current_variant(story, current_variant_id) do
    variants = Map.get(story, :variants, [])

    Enum.find(variants, &(&1.id == current_variant_id)) ||
      List.first(variants) ||
      %{id: nil, label: nil}
  end

  defp first_variant_id(nil), do: nil

  defp first_variant_id(story) do
    story
    |> Map.get(:variants, [])
    |> List.first()
    |> case do
      %{id: id} -> id
      _ -> nil
    end
  end

  defp variant_field(variant, story, field) do
    case variant do
      %{id: id} when not is_nil(id) and field in [:notes] ->
        Map.get(variant, field, [])

      %{id: id} when not is_nil(id) and field in [:source] ->
        Map.get(variant, field)

      %{id: id} when not is_nil(id) ->
        Map.get(variant, field, Map.get(story, field))

      _ ->
        Map.get(story, field)
    end
  end

  defp preview_story_assigns(nil), do: %{}
  defp preview_story_assigns(variant_id), do: %{__breeze_story_variant__: variant_id}

  defp preview_title(story, %{label: nil}), do: "Preview: #{story.title}"
  defp preview_title(story, variant), do: "Preview: #{story.title} / #{variant.label}"

  defp storybook_global_keybindings do
    [
      {"d", "Details", &handle_storybook_global_key/2},
      {"F2", "Debug", &handle_storybook_global_key/2},
      {"F3", "Theme", &handle_storybook_global_key/2},
      {"ArrowLeft", &handle_storybook_global_key/2},
      {"h", &handle_storybook_global_key/2},
      {"ArrowRight", &handle_storybook_global_key/2},
      {"l", &handle_storybook_global_key/2},
      {"ArrowUp", &handle_storybook_global_key/2},
      {"k", &handle_storybook_global_key/2},
      {"ArrowDown", &handle_storybook_global_key/2},
      {"j", &handle_storybook_global_key/2},
      {"q", "Quit", &handle_storybook_global_key/2}
    ]
  end

  defp handle_storybook_global_key(
         %{"altKey" => true, "key" => key},
         %{view: __MODULE__} = term
       ) do
    case key do
      "ArrowLeft" ->
        {:noreply, resize_split(term, "storybook-nav-split", -2)}

      "ArrowRight" ->
        {:noreply, resize_split(term, "storybook-nav-split", 2)}

      "ArrowUp" when term.assigns.show_details ->
        {:noreply, resize_split(term, "storybook-preview-split", -1)}

      "ArrowDown" when term.assigns.show_details ->
        {:noreply, resize_split(term, "storybook-preview-split", 1)}

      _ ->
        :continue
    end
  end

  defp handle_storybook_global_key(
         %{"ctrlKey" => true, "key" => key},
         %{view: __MODULE__} = term
       )
       when key in ["ArrowLeft", "h"] do
    {:noreply, term |> step_variant(-1) |> focus("storybook-variant-tabs")}
  end

  defp handle_storybook_global_key(
         %{"ctrlKey" => true, "key" => key},
         %{view: __MODULE__} = term
       )
       when key in ["ArrowRight", "l"] do
    {:noreply, term |> step_variant(1) |> focus("storybook-variant-tabs")}
  end

  defp handle_storybook_global_key(
         %{"ctrlKey" => true, "key" => key},
         %{view: __MODULE__} = term
       )
       when key in ["ArrowUp", "k"] do
    {:noreply, term |> step_story(-1) |> focus("storybook-nav")}
  end

  defp handle_storybook_global_key(
         %{"ctrlKey" => true, "key" => key},
         %{view: __MODULE__} = term
       )
       when key in ["ArrowDown", "j"] do
    {:noreply, term |> step_story(1) |> focus("storybook-nav")}
  end

  defp handle_storybook_global_key(%{"key" => "F2"}, %{view: __MODULE__} = term) do
    {:noreply, assign(term, show_debug: !term.assigns.show_debug)}
  end

  defp handle_storybook_global_key(%{"key" => "F3"}, %{view: __MODULE__} = term) do
    {:noreply, cycle_storybook_theme(term)}
  end

  defp handle_storybook_global_key(%{"key" => "d"}, %{view: __MODULE__} = term) do
    {:noreply, toggle_story_details(term)}
  end

  defp handle_storybook_global_key(%{"key" => "q"}, %{view: __MODULE__} = term),
    do: {:stop, term}

  defp handle_storybook_global_key(_event, _term), do: :continue

  defp cycle_storybook_theme(term) do
    term = Breeze.View.cycle_theme(term)

    term
    |> put_preview_child_theme(term.theme_source)
  end

  defp toggle_story_details(term) do
    term
    |> assign(show_details: !Map.get(term.assigns, :show_details, true))
  end

  defp storybook_keybinding_hints do
    Breeze.Keybindings.normalize_list([
      {"d", "Details"},
      {"F2", "Debug"},
      {"F3", "Theme"},
      {"^j/k", "Stories"},
      {"^h/l", "Variants"},
      {"q", "Quit"}
    ])
  end

  defp put_preview_child_theme(term, theme) do
    Enum.each(term.children, fn
      {_id, %{pid: pid}} when is_pid(pid) ->
        if Process.alive?(pid) do
          :ok =
            Breeze.ChildServer.put_theme(pid, theme,
              apply_theme_defaults?: term.apply_theme_defaults?,
              notify?: false
            )
        end

      _child ->
        :ok
    end)

    term
  end

  defp theme_id(%Breeze.Theme{name: "nebula"}), do: :nebula
  defp theme_id(%Breeze.Theme{name: "greenscreen"}), do: :greenscreen
  defp theme_id(%Breeze.Theme{name: "catppuccin-mocha"}), do: :catppuccin
  defp theme_id(%Breeze.Theme{name: "dracula"}), do: :dracula
  defp theme_id(%Breeze.Theme{name: "commander-blue"}), do: :commander
  defp theme_id(%Breeze.Theme{name: "gruvbox-dark"}), do: :gruvbox
  defp theme_id(%Breeze.Theme{name: "nord"}), do: :nord
  defp theme_id(%Breeze.Theme{name: "solarized-light"}), do: :solarized_light
  defp theme_id(%Breeze.Theme{name: "solarized-dark"}), do: :solarized_dark
  defp theme_id(%Breeze.Theme{mode: :system16}), do: :system16
  defp theme_id(:system16), do: :system16
  defp theme_id(:system), do: :system
  defp theme_id(_theme), do: :gruvbox

  defp step_story(term, delta) do
    stories = term.assigns.stories
    current_story_id = term.assigns.current_story_id
    count = length(stories)

    if count == 0 do
      term
    else
      current_index = Enum.find_index(stories, &(&1.id == current_story_id)) || 0
      next_index = rem(current_index + delta + count, count)
      story = Enum.at(stories, next_index)

      assign(
        term,
        current_story_id: story.id,
        current_variant_id: first_variant_id(story)
      )
    end
  end

  defp step_variant(term, delta) do
    story =
      Enum.find(term.assigns.stories, &(&1.id == term.assigns.current_story_id)) ||
        Registry.first_story(
          term.assigns.story_directory,
          storybook_registry_opts(term.assigns[:story_file])
        )

    variants = Map.get(story, :variants, [])
    count = length(variants)

    if count == 0 do
      term
    else
      current_variant_id = term.assigns.current_variant_id
      current_index = Enum.find_index(variants, &(&1.id == current_variant_id)) || 0
      next_index = rem(current_index + delta + count, count)
      variant = Enum.at(variants, next_index)
      assign(term, current_variant_id: variant.id)
    end
  end

  defp storybook_registry_opts(nil), do: []
  defp storybook_registry_opts(file), do: [file: file]
end

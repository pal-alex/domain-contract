defmodule Domain.HtmlComponentTest do
  use ExUnit.Case, async: true
  alias Phoenix.LiveView.{Lifecycle, Socket}
  import Phoenix.Component, only: [assign: 2]
  import Phoenix.LiveViewTest, only: [render_component: 2]

  defmodule Draft do
    use Phoenix.Component
    def template(assigns), do: ~H"<label>{@summary}</label>"
    def edit(value, %{summary: summary} = model), do: %{model | text: summary <> value}
    def clear(model), do: %{model | text: ""}
    def overwrite(model), do: %{model | locale: "unexpected"}
    def summary(locale, text), do: "#{locale}:#{text}"
  end

  defmodule Editor do
    use Domain.Component.Html

    contract do
      model do
        attr(:locale, :string, prop: true, default: "en")
        attr(:text, :string, default: "")
        attr(:summary, :string, from: [:locale, :text], via: &Draft.summary/2)
      end

      render &Draft.template/1
      event :edit_text, &Draft.edit/2
      event :clear, &Draft.clear/1
      event :overwrite, &Draft.overwrite/1
    end
  end

  defmodule Host do
    use Phoenix.LiveView
    import Domain.Component.Html, only: [attach_html: 1]
    attach_html Editor
    def render(assigns), do: ~H"<Editor.html text={@text} />"
  end

  test "the Html wrapper skips an unchanged HEEx subtree" do
    rendered = Editor.html(%{locale: "en", text: "same", __changed__: %{}})
    assert rendered.dynamic.(true) == [nil]
  end

  test "the hook projects the current host model and only updates its declared state" do
    socket = %Socket{view: Host, private: %{lifecycle: %Lifecycle{}}}
    {:cont, socket} = Editor.on_mount(:domain_html, %{}, %{}, socket)
    socket = assign(socket, text: "a", unrelated: :keep)
    assert {:cont, ^socket} = Lifecycle.handle_event("edit", %{"_target" => ["other"]}, socket)

    assert {:halt, ^socket} =
             Lifecycle.handle_event(
               "edit",
               %{"_target" => ["edit_text"], "edit_text" => []},
               socket
             )

    assert {:cont, ^socket} = Lifecycle.handle_event("another_event", %{}, socket)

    assert {:halt, socket} =
             Lifecycle.handle_event(
               "edit",
               %{"_target" => ["edit_text"], "edit_text" => "!", "unrelated" => "fake"},
               socket
             )

    assert socket.assigns.text == "en:a!"
    assert socket.assigns.unrelated == :keep
    refute Map.has_key?(socket.assigns, :summary)
    assert render_component(&Editor.html/1, text: socket.assigns.text) =~ "en:en:a!"

    socket = assign(socket, text: "new", locale: "ru")

    assert {:halt, socket} =
             Lifecycle.handle_event(
               "edit",
               %{"_target" => ["edit_text"], "edit_text" => "?"},
               socket
             )

    assert socket.assigns.text == "ru:new?"

    assert_raise ArgumentError, ~r/read-only attrs/, fn ->
      Lifecycle.handle_event("overwrite", %{}, socket)
    end

    assert {:halt, socket} = Lifecycle.handle_event("clear", %{"text" => "ignored"}, socket)
    assert socket.assigns.text == ""
  end
end

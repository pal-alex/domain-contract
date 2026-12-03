defmodule Domain.ComponentModelTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]

  defmodule Draft do
    def id(value), do: "editor-#{value}"
    def edit(text, model), do: %{model | text: text}
    def overwrite(locale, model), do: %{model | locale: locale}

    def label do
      send(self(), :built_label)
      "Draft"
    end

    def summary(locale, text) do
      send(self(), {:built_summary, locale, text})
      "#{locale}: #{text}"
    end
  end

  defmodule Editor do
    use Domain.Component.Live

    contract do
      model do
        attr(:locale, :string, prop: true, default: "en")
        attr(:text, :string, default: "")
        attr(:label, :string, via: &Draft.label/0)
        attr(:summary, :string, from: [:locale, :text], via: &Draft.summary/2)
      end

      render &template/1
      action :id, &Draft.id/1
      event :edit_text, &edit/2
      command :clear, &clear_text/2
      command :overwrite, &Draft.overwrite/2
    end

    defp edit(text, model), do: %{model | text: text}
    defp clear_text(_, model), do: edit("", model)

    defp template(assigns), do: ~H"<label>{@model.label} {@model.summary}</label>"
  end

  test "the public action returns the target value directly" do
    assert Editor.id(12) == "editor-12"
  end

  test "a command can call a private event implementation and render through the Live callback" do
    {:ok, socket} = Editor.update(%{id: "editor", locale: "en"}, %Phoenix.LiveView.Socket{})

    {:noreply, socket} =
      Editor.handle_event("edit", %{"_target" => ["edit_text"], "edit_text" => "draft"}, socket)

    assert render_component(&Editor.render/1, model: socket.assigns.model) =~ "en: draft"

    {:ok, socket} = Editor.update(%{id: "editor", domain_command: {:clear, nil}}, socket)
    assert socket.assigns.model.text == ""
  end

  test "props and field edits recompute only the declared dependencies" do
    {:ok, socket} = Editor.update(%{id: "editor", locale: "en"}, %Phoenix.LiveView.Socket{})
    assert_received :built_label
    assert_received {:built_summary, "en", ""}

    {:noreply, socket} =
      Editor.handle_event(
        "edit",
        %{"_target" => ["edit_text"], "edit_text" => "hello", "locale" => "ru"},
        socket
      )

    assert_received {:built_summary, "en", "hello"}
    refute_received :built_label

    {:ok, socket} = Editor.update(%{id: "editor", locale: "en"}, socket)
    refute_received {:built_summary, _, _}
    {:ok, socket} = Editor.update(%{id: "editor", locale: "ru"}, socket)
    assert_received {:built_summary, "ru", "hello"}
    refute_received :built_label
    assert socket.assigns.model.summary == "ru: hello"

    assert_raise ArgumentError, ~r/read-only attrs/, fn ->
      Editor.update(%{id: "editor", domain_command: {:overwrite, "fr"}}, socket)
    end
  end

  test "invalid dependencies and builder arities fail when the model is declared" do
    for {field, reason} <- [
          {"attr :s, :string, from: [:typo], via: &Draft.edit/1", ~r/unknown or derived attr/},
          {"attr :s, :string, via: &Draft.edit/2", ~r/function\/0/},
          {"attr :s, :string, from: [:s], via: &Draft.edit/1", ~r/unknown or derived attr/}
        ] do
      assert_raise CompileError, reason, fn ->
        Code.compile_string("""
        defmodule InvalidComponentModel do
          use Domain.Component.Live
          alias Domain.ComponentModelTest.Draft
          contract do
            model do
              #{field}
            end
            render &template/1
          end
          defp template(assigns), do: ~H"<label />"
        end
        """)
      end
    end
  end
end

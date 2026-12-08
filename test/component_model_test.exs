defmodule DomainContract.ComponentModelTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]

  defmodule Draft do
    def id(value), do: "editor-#{value}"

    def overwrite(%{"locale" => locale}, socket),
      do: Phoenix.Component.assign(socket, :locale, locale)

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
    use DomainContract.Component.Live

    contract do
      model do
        attr(:locale, :string, prop: true, default: "en")
        attr(:text, :string, default: "")
        attr(:label, :string, via: &Draft.label/0)
        attr(:summary, :string, from: [:locale, :text], via: &Draft.summary/2)
      end

      render &template/1
      action :id, &Draft.id/1
      event :change_text, &edit/2
      event "clear", &clear/1
      event :overwrite, &Draft.overwrite/2
      info :overwrite, &Draft.overwrite/2
      info {:text, _}, &set_text/2
    end

    defp edit(%{"text" => text}, socket), do: assign(socket, :text, text)
    defp clear(socket), do: assign(socket, :text, "")
    defp set_text({:text, text}, socket), do: assign(socket, :text, text)

    defp template(assigns), do: ~H"<label>{@label} {@summary}</label>"
  end

  test "the public action returns the target value directly" do
    assert Editor.id(12) == "editor-12"
  end

  test "named browser events and parent props recompute only the declared dependencies" do
    {:ok, socket} = Editor.update(%{id: "editor", locale: "en"}, %Phoenix.LiveView.Socket{})
    assert_received :built_label
    assert_received {:built_summary, "en", ""}

    {:noreply, socket} =
      Editor.handle_event(
        "change_text",
        %{"text" => "hello", "locale" => "ru"},
        socket
      )

    assert_received {:built_summary, "en", "hello"}
    refute_received :built_label

    {:ok, socket} = Editor.update(%{id: "editor", locale: "en"}, socket)
    refute_received {:built_summary, _, _}
    {:ok, socket} = Editor.update(%{id: "editor", locale: "ru"}, socket)
    assert_received {:built_summary, "ru", "hello"}
    refute_received :built_label
    assert socket.assigns.summary == "ru: hello"
    assert render_component(&Editor.render/1, socket.assigns) =~ "ru: hello"

    assert {:noreply, cleared} = Editor.handle_event("clear", %{}, socket)
    assert cleared.assigns.summary == "ru: "

    assert_raise FunctionClauseError, fn ->
      Editor.handle_event(
        "edit",
        %{"_target" => ["change_text"], "change_text" => "other"},
        socket
      )
    end

    assert_raise ArgumentError, ~r/declared local fields/, fn ->
      Editor.handle_event("overwrite", %{"locale" => "fr"}, socket)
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
          use DomainContract.Component.Live
          alias DomainContract.ComponentModelTest.Draft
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

  test "component info checks the model and accepts only a mounted, addressed message" do
    {:ok, socket} = Editor.update(%{id: "editor", locale: "en"}, %Phoenix.LiveView.Socket{})
    info = %{id: "editor", __domain_contract_info__: {:text, "saved"}}
    assert {:ok, updated} = Editor.update(info, socket)
    assert updated.assigns.summary == "en: saved"

    for rejected <- [
          %{info | id: "another"},
          %{info | __domain_contract_info__: :unknown},
          Map.put(info, :locale, "fr")
        ] do
      assert_raise FunctionClauseError, fn -> Editor.update(rejected, socket) end
    end

    assert_raise FunctionClauseError, fn -> Editor.update(info, %Phoenix.LiveView.Socket{}) end

    assert_raise ArgumentError, ~r/declared local fields/, fn ->
      Editor.update(%{info | __domain_contract_info__: {:overwrite, %{"locale" => "fr"}}}, socket)
    end
  end
end

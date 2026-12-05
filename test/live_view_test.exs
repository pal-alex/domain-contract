defmodule DomainContract.LiveViewTest do
  alias Phoenix.LiveView.Socket
  use ExUnit.Case, async: true
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveViewTest, only: [render_component: 2]

  defmodule Page do
    use DomainContract.LiveView

    contract do
      model do
        attr(:owner, :string, prop: true)
        attr(:suffix, :string, prop: true, default: "!")
        attr(:text, :string, default: "")
        attr(:label, :string, from: [:text, :suffix], via: &label/2)
      end

      mount &open/3
      event :save, &save/2
      event :reset, &reset/1
      info :published, &published/2
      render &template/1
    end

    defp open(%{"id" => id}, _session, socket), do: assign(socket, :text, id)

    defp save(%{"confirm" => {field, value}}, socket),
      do: {:reply, %{saved: true}, assign(socket, field, value)}

    defp save(%{"title" => title, "body" => body}, socket),
      do: assign(socket, :text, title <> body)

    defp reset(socket), do: assign(socket, :text, "")
    defp published({key, value}, socket), do: assign(socket, key, value)

    defp label(text, suffix) do
      send(self(), {:built, text})
      text <> suffix
    end

    defp template(assigns), do: ~H"<b>{@owner}: {@label}</b>"
  end

  test "mount reads inherited props and page handlers receive browser params and separate message payloads" do
    params = %{"id" => "draft", "owner" => "browser"}
    assert_raise KeyError, fn -> Page.mount(params, %{}, %Socket{}) end
    {:ok, socket} = Page.mount(params, %{}, assign(%Socket{}, :owner, "session"))
    assert_received {:built, "draft"}
    assert render_component(&Page.render/1, socket.assigns) == "<b>session: draft!</b>"

    {:noreply, socket} =
      Page.handle_event("save", %{"body" => "2", "title" => "1", "owner" => "browser"}, socket)

    assert_received {:built, "12"}
    assert socket.assigns.owner == "session"
    assert socket.assigns.label == "12!"

    {:noreply, socket} = Page.handle_info({:published, {:text, "12"}}, socket)
    refute_received {:built, _}
    {:noreply, socket} = Page.handle_event("reset", %{}, socket)
    assert socket.assigns.label == "!"

    assert_raise FunctionClauseError, fn -> Page.handle_event("published", %{}, socket) end
    assert_raise FunctionClauseError, fn -> Page.handle_info({:save, "forged"}, socket) end

    assert_raise FunctionClauseError, fn ->
      Page.handle_event("save", %{"title" => "missing body"}, socket)
    end

    for key <- [:owner, :label, :undeclared] do
      assert_raise ArgumentError, ~r/declared local fields/, fn ->
        Page.handle_info({:published, {key, "changed"}}, socket)
      end
    end
  end

  test "one event can return a socket or reply and both paths preserve its model" do
    {:ok, socket} = Page.mount(%{"id" => "draft"}, %{}, assign(%Socket{}, :owner, "session"))

    {:noreply, socket} = Page.handle_event("save", %{"title" => "a", "body" => "b"}, socket)
    assert socket.assigns.label == "ab!"

    assert {:reply, %{saved: true}, confirmed} =
             Page.handle_event("save", %{"confirm" => {:text, "done"}}, socket)

    assert confirmed.assigns.label == "done!"

    for field <- [:owner, :undeclared] do
      assert_raise ArgumentError, ~r/declared local fields/, fn ->
        Page.handle_event("save", %{"confirm" => {field, "changed"}}, socket)
      end
    end
  end

  defmodule PatternPage do
    use DomainContract.LiveView

    contract do
      model do
        attr(:seen, :any, default: nil)
      end

      mount &open/3
      info {:job, _, %{"status" => "done"}}, &completed/2
      info _, &other/2
      render &template/1
    end

    defp open(_, _, socket), do: socket
    defp completed(message, socket), do: assign(socket, :seen, {:completed, message})
    defp other(message, socket), do: assign(socket, :seen, {:other, message})
    defp template(assigns), do: ~H"<b />"
  end

  test "an info pattern may match any field or any remaining message" do
    {:ok, socket} = PatternPage.mount(%{}, %{}, %Socket{})

    for id <- [1, "another"] do
      message = {:job, id, %{"status" => "done", "other" => true}}
      {:noreply, next} = PatternPage.handle_info(message, socket)
      assert next.assigns.seen == {:completed, message}
    end

    for message <- [:unknown, {:job, 1, %{"status" => "pending"}}] do
      {:noreply, next} = PatternPage.handle_info(message, socket)
      assert next.assigns.seen == {:other, message}
    end
  end

  test "invalid page declarations and direct lifecycle callbacks fail compilation" do
    for {mount, routes, extra, reason} <- [
          {"", "", "", "exactly one mount"},
          {"mount &open/3", "event :save, [:title], &open/3", "", "invalid page declaration"},
          {"mount &open/3", "event :save, &open/3", "", "event expects a /1 or /2 capture"},
          {"mount &open/3", "event :save, &template/1\nevent \"save\", &save/2", "",
           "duplicate transition"},
          {"mount &open/3", "info :update, &open/3", "", "info expects a /1 or /2 capture"},
          {"mount &open/3", "info :update, &absent/2", "", "expected defp absent/2"},
          {"mount &open/3", "", "def handle_info(_, socket), do: {:noreply, socket}",
           "declare transitions"}
        ] do
      assert_raise CompileError, ~r/#{Regex.escape(reason)}/, fn ->
        Code.compile_string("""
        defmodule InvalidPage do
          use DomainContract.LiveView
          contract do
            model do end
            #{mount}
            #{routes}
            render &template/1
          end
          defp open(_, _, socket), do: socket
          defp template(assigns), do: ~H|<b />|
          #{extra}
        end
        """)
      end
    end
  end
end

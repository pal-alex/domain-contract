defmodule DomainContract.LiveComponentUpdateTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest, only: [build_conn: 0]
  import Phoenix.LiveViewTest
  alias Phoenix.LiveView.Socket

  defmodule Editor do
    use DomainContract.Component.Live

    contract do
      model do
        attr(:source, :string, prop: true, default: "untitled")
        attr(:draft, :map, default: nil)
        attr(:preview, :string, from: [:source, :draft], via: &preview/2)
      end

      mount &open/1
      update &reconcile/2
      notification :edited, &edit/2
      notification "reset", &reset/2
      render &template/1
    end

    defp open(%{assigns: %{source: "invalid mount"}} = socket),
      do: assign(socket, :source, "replaced")

    defp open(%{assigns: %{draft: nil}} = socket) do
      send(self(), :mounted)
      assign(socket, :draft, %{mounted: true})
    end

    defp reconcile(previous, %{assigns: %{source: source}} = socket) do
      send(self(), {:reconcile, previous, socket.assigns})

      case {source, previous} do
        {"invalid update", _} -> assign(socket, :source, "replaced")
        {"invalid return", _} -> {:ok, socket}
        {same, %{source: same}} -> socket
        _ -> assign(socket, :draft, %{text: source})
      end
    end

    defp edit({:write, field}, socket), do: assign(socket, field, "replaced")
    defp edit(:invalid_return, socket), do: {:ok, socket}
    defp edit(text, socket), do: assign(socket, :draft, %{text: text})
    defp reset(_, socket), do: assign(socket, :draft, %{text: socket.assigns.source})

    defp preview(source, %{text: text}) do
      send(self(), {:built, source, text})
      source <> "/" <> text
    end

    defp template(assigns), do: ~H|<p id={@id}>{@preview}</p>|
  end

  test "mount and reconciliation establish builder inputs before the first sync" do
    initial = %Socket{}
    props = %{id: "editor", source: "first"}
    {:ok, first} = Editor.update(props, initial)
    assert_received :mounted
    assert_received {:reconcile, previous, mounted}
    assert previous == initial.assigns
    refute Map.has_key?(previous, :id)
    assert mounted.draft == %{mounted: true}
    refute Map.has_key?(mounted, :preview)
    assert_received {:built, "first", "first"}
    assert first.assigns.preview == "first/first"

    {:ok, edited} = Editor.update(%{id: "editor", notification: "edited", payload: "mine"}, first)
    assert edited.assigns.preview == "first/mine"
    assert_received {:built, "first", "mine"}
    refute_received {:reconcile, _, _}

    {:ok, same} = Editor.update(props, edited)
    assert_received {:reconcile, previous, _}
    assert previous == edited.assigns
    assert same.assigns.draft == %{text: "mine"}
    refute_received {:built, _, _}

    {:ok, next} = Editor.update(%{props | source: "second"}, same)
    assert_received {:reconcile, previous, incoming}
    assert previous == same.assigns
    assert incoming.source == "second"
    assert incoming.preview == "first/mine"
    assert_received {:built, "second", "second"}
    assert next.assigns.preview == "second/second"
    refute_received :mounted
  end

  test "notifications dispatch only complete declared envelopes to their mounted instance" do
    initial = %Socket{}
    {:ok, socket} = Editor.update(%{id: "editor", source: "first"}, initial)
    assert_received {:reconcile, _, _}
    input = %{id: "editor", notification: :edited, payload: "mine"}
    {:ok, edited} = Editor.update(input, socket)
    {:ok, reset} = Editor.update(%{input | notification: :reset, payload: nil}, edited)
    assert edited.assigns.preview == "first/mine"
    assert reset.assigns.preview == "first/first"
    refute_received {:reconcile, _, _}

    for bad <- [
          %{input | id: "other"},
          %{input | notification: "unknown"},
          Map.delete(input, :payload),
          Map.put(input, :source, "extra"),
          %{id: "editor", command: "edited", payload: "mine"}
        ] do
      assert_raise FunctionClauseError, fn -> Editor.update(bad, socket) end
    end

    assert_raise FunctionClauseError, fn -> Editor.update(input, initial) end

    for field <- [:source, :id, :preview, :undeclared] do
      assert_raise ArgumentError, ~r/declared local fields/, fn ->
        Editor.update(%{input | payload: {:write, field}}, socket)
      end
    end

    assert_raise FunctionClauseError, fn ->
      Editor.update(%{input | payload: :invalid_return}, socket)
    end
  end

  test "mount and parent updates are checked individually before builders run" do
    for source <- ["invalid mount", "invalid update"] do
      assert_raise ArgumentError, ~r/declared local fields/, fn ->
        Editor.update(%{id: "editor", source: source}, %Socket{})
      end
    end

    assert_raise FunctionClauseError, fn ->
      Editor.update(%{id: "editor", source: "invalid return"}, %Socket{})
    end

    refute_received {:reconcile, _, %{source: "replaced"}}
    refute_received {:built, _, _}
  end

  defmodule Inbox do
    use DomainContract.Component.Live

    contract do
      model do
        attr(:count, :integer, default: 0)
        attr(:label, :string, from: [:count], via: &Integer.to_string/1)
      end

      mount &open/1
      notification "increment", &increment/2
      render &template/1
    end

    defp open(%{assigns: %{label: "0"}} = socket), do: socket
    defp increment(by, socket), do: assign(socket, :count, socket.assigns.count + by)
    defp template(assigns), do: ~H|<output>{@label}</output>|
  end

  test "a notification-only component keeps the existing mount order" do
    {:ok, socket} = Inbox.update(%{id: "inbox"}, %Socket{})
    {:ok, next} = Inbox.update(%{id: "inbox", notification: :increment, payload: 2}, socket)
    assert next.assigns.label == "2"
  end

  test "parent props and notification envelopes must be distinguishable" do
    assert_raise CompileError, ~r/same keys as a notification envelope/, fn ->
      Code.compile_string("""
      defmodule AmbiguousInbox do
        use DomainContract.Component.Live
        contract do
          model do
            attr :notification, :string, prop: true
            attr :payload, :any, prop: true
          end
          notification :saved, &saved/2
          render &template/1
        end
        defp saved(_, socket), do: socket
        defp template(assigns), do: ~H|<p />|
      end
      """)
    end
  end

  defmodule Host do
    use Phoenix.LiveView
    def render(assigns), do: ~H|<Editor.live id="editor" />|
    def handle_info(_trace, socket), do: {:noreply, socket}
  end

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :domain_contract
    socket("/live", Phoenix.LiveView.Socket)
  end

  @endpoint Endpoint
  test "Phoenix sends a notification after the wrapper forwards default props" do
    Application.put_env(:domain_contract, Endpoint,
      secret_key_base: String.duplicate("a", 64),
      live_view: [signing_salt: "component-updates"],
      pubsub_server: __MODULE__.PubSub,
      server: false
    )

    on_exit(fn -> Application.delete_env(:domain_contract, Endpoint) end)
    start_supervised!({Phoenix.PubSub, name: __MODULE__.PubSub})
    start_supervised!(Endpoint)

    {:ok, view, _} = live_isolated(build_conn(), Host)
    assert has_element?(view, "#editor", "untitled/untitled")

    Phoenix.LiveView.send_update(view.pid, Editor,
      id: "editor",
      notification: "edited",
      payload: "mine"
    )

    assert has_element?(view, "#editor", "untitled/mine")
  end
end

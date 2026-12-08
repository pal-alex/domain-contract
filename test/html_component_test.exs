defmodule DomainContract.HtmlComponentTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest, only: [build_conn: 0]
  import Phoenix.LiveViewTest
  alias DomainContract.Component.Live
  require Live

  defmodule Editor do
    use DomainContract.Component.Html

    contract do
      model do
        attr(:text, :string, prop: true)
      end

      event :change_text, &change/2
      event "clear_text", &clear/1
      async :read, &read/3
      render &template/1
    end

    defp change(%{"text" => text}, socket),
      do: {:reply, %{saved: true}, assign(socket, :text, text)}

    defp change(%{"field" => field}, socket), do: assign(socket, field, "unexpected")
    defp change(%{"result" => result}, _socket), do: result
    defp clear(socket), do: assign(socket, :text, "")
    defp read({:read, id}, {:ok, result}, socket), do: assign(socket, :text, id <> result)

    defp template(assigns) do
      ~H"""
      <form id="draft" phx-change="change_text">
        <input name="text" value={@text} />
      </form>
      """
    end
  end

  defmodule Page do
    use DomainContract.LiveView
    attach_html Editor

    contract do
      model do
        attr(:text, :string, default: "")
        attr(:refreshes, :integer, default: 0)
      end

      mount &open/3
      event :load, &load/1
      info :timeline_changed, &refresh/1
      render &template/1
    end

    defp open(_, _, socket), do: socket
    defp load(socket), do: start_async(socket, {:read, "item"}, fn -> "42" end)
    defp refresh(socket), do: assign(socket, :refreshes, socket.assigns.refreshes + 1)

    defp template(assigns) do
      ~H"""
      <Editor.html text={@text} />
      <button id="load" phx-click="load">Load</button>
      <output id="refreshes">{@refreshes}</output>
      """
    end
  end

  defmodule Draft do
    use DomainContract.Component.Live

    contract do
      model do
        attr(:title, :string, prop: true)
        attr(:heading, :string, from: [:title], via: &String.upcase/1)
        attr(:text, :string, default: "")
      end

      mount &open/1
      event :edit, &edit/1
      info :replace, &replace/2
      info :edit, &edit/1
      render &template/1
    end

    defp open(%{assigns: %{id: id, title: title, heading: heading, text: ""}} = socket),
      do: assign(socket, :text, Enum.join([id, title, heading], "/"))

    defp edit(socket), do: assign(socket, :text, "my draft")
    defp replace(text, socket), do: assign(socket, :text, text)

    defp template(assigns) do
      ~H"""
      <button id={@id} phx-click="edit" phx-target={@myself}>{@heading} | {@text}</button>
      """
    end
  end

  defmodule DraftPage do
    use DomainContract.LiveView

    contract do
      model do
        attr(:draft_id, :string, default: "one")
        attr(:title, :string, default: "first")
      end

      mount &open/3
      event :present, &present/2
      event :relay, &relay/1
      render &template/1
    end

    defp open(_, _, socket), do: socket

    defp present(%{"id" => id, "title" => title}, socket),
      do: assign(socket, draft_id: id, title: title)

    defp relay(socket) do
      Live.send_info(Draft, "sibling", :edit)
      socket
    end

    defp template(assigns) do
      ~H"""
      <Draft.live id={@draft_id} title={@title} />
      <Draft.live id="sibling" title="other" />
      """
    end
  end

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :domain_contract
    socket("/live", Phoenix.LiveView.Socket)
  end

  @endpoint Endpoint

  defp start_endpoint! do
    Application.put_env(:domain_contract, Endpoint,
      secret_key_base: String.duplicate("a", 64),
      live_view: [signing_salt: "domain-actions-events"],
      pubsub_server: __MODULE__.PubSub,
      server: false
    )

    on_exit(fn -> Application.delete_env(:domain_contract, Endpoint) end)
    start_supervised!({Phoenix.PubSub, name: __MODULE__.PubSub})
    start_supervised!(Endpoint)
  end

  test "info reaches only the addressed instance and survives parent renders" do
    start_endpoint!()
    {:ok, view, _} = live_isolated(build_conn(), DraftPage)
    Live.send_info(view.pid, Draft, "one", {:replace, "saved"})
    assert has_element?(view, "#one", "FIRST | saved")
    assert has_element?(view, "#sibling", "OTHER | sibling/other/OTHER")

    render_click(view, "relay")
    assert has_element?(view, "#sibling", "OTHER | my draft")
    render_click(view, "present", %{"id" => "one", "title" => "next"})
    assert has_element?(view, "#one", "NEXT | saved")
  end

  test "mount sees initial props and derived fields once per component instance" do
    start_endpoint!()
    {:ok, view, _} = live_isolated(build_conn(), DraftPage)
    assert has_element?(view, "#one", "FIRST | one/first/FIRST")
    view |> element("#one") |> render_click()
    render_click(view, "present", %{"id" => "one", "title" => "next"})
    assert has_element?(view, "#one", "NEXT | my draft")
    render_click(view, "present", %{"id" => "two", "title" => "new"})
    assert has_element?(view, "#two", "NEW | two/new/NEW")
  end

  test "attach_html installs named browser and async hooks in the mounted owner" do
    start_endpoint!()
    {:ok, view, _} = live_isolated(build_conn(), Page)
    view |> form("#draft", text: "saved") |> render_change()
    assert has_element?(view, "#draft input[value=saved]")

    view |> element("#load") |> render_click()
    render_async(view)
    assert has_element?(view, "#draft input[value=item42]")

    send(view.pid, :timeline_changed)
    assert has_element?(view, "#refreshes", "1")
  end

  test "the Html wrapper skips an unchanged HEEx subtree" do
    rendered = Editor.html(%{text: "same", __changed__: %{}})
    assert rendered.dynamic.(true) == [nil]
  end

  test "attached hooks consume matching names, check the owner model, and continue for other names" do
    alias Phoenix.LiveView.{Lifecycle, Socket}
    socket = %Socket{view: Page, private: %{lifecycle: Page.__live__().lifecycle}}
    {:cont, socket} = Lifecycle.mount(%{}, %{}, socket)
    {:ok, socket} = Page.mount(%{}, %{}, socket)
    assert {:cont, ^socket} = Lifecycle.handle_event("unknown", %{}, socket)
    assert {:cont, ^socket} = Lifecycle.handle_async(:other, {:ok, 1}, socket)

    assert {:halt, %{saved: true}, saved} =
             Lifecycle.handle_event("change_text", %{"text" => "x"}, socket)

    assert saved.assigns.text == "x"
    assert {:halt, cleared} = Lifecycle.handle_event("clear_text", %{}, saved)
    assert cleared.assigns.text == ""

    assert_raise ArgumentError, ~r/declared local fields/, fn ->
      Lifecycle.handle_event("change_text", %{"field" => :outside}, socket)
    end

    assert_raise FunctionClauseError, fn -> Lifecycle.handle_event("change_text", %{}, socket) end

    assert_raise CaseClauseError, fn ->
      Lifecycle.handle_event("change_text", %{"result" => :unhandled}, socket)
    end
  end
end

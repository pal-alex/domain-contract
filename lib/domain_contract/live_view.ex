defmodule DomainContract.LiveView do
  @moduledoc """
  A routed Phoenix LiveView with a declared model and lifecycle.

      contract do
        model do
          attr :current_user, User, prop: true
          attr :ready, :boolean, default: false
        end

        mount &open/3
        event :save, &save/2
        event :retry, &retry/1
        info :environment_changed, &refresh/2
        render &template/1
      end

  Props come from socket assigns installed by the router's mount hooks.
  Mount receives params, session and the initialized socket. It runs on both
  mounts; use `connected?/1` for subscriptions. A browser event with a /2
  capture receives Phoenix's params map and the socket. Match wire keys in
  the handler's function head. A /1 capture receives only the socket.
  Atom and string event names identify the same browser event.
  For `info :timeline_changed, &refresh/1`, send `:timeline_changed`.
  For a /2 handler, send `{tag, payload}` to pass the payload and socket.

  Mount, event and info implementations return a socket. A browser event may
  also return `{:reply, payload, socket}`. These handlers can update local
  fields and use Phoenix flash or navigation. The adapter computes derived
  fields after mount and when their source values change. Templates read model
  fields as ordinary assigns and can access Phoenix's built-in assigns.

  Use `async :task, &finish/3` for a named task or a tuple key beginning with
  that name. The handler receives its original key, result and socket.
  An explicit message pattern can use wildcards and passes the whole message to a /2 handler.
  All transitions must preserve the declared model.
  """

  alias DomainContract.Component
  alias DomainContract.Component.Contract
  alias DomainContract.Component.Socket

  defmacro __using__(opts) do
    quote do
      unquote(Component.prepare(__CALLER__, :live_view))
      use Phoenix.LiveView, unquote(opts)
      unquote(Component.declarations())
      import DomainContract.LiveView, only: [contract: 1]
      import DomainContract.Component.Html, only: [attach_html: 1]
    end
  end

  defmacro contract(do: block) do
    env = __CALLER__
    page = Contract.parse!(block, env, &operation!(&1, env), [:live_action])

    if page.slots != [], do: fail!(env, "routed pages do not receive component slots")

    mount =
      case for({:mount, :mount, target} <- page.declarations, do: target) do
        [target] -> target
        _ -> fail!(env, "declare exactly one mount in the page contract")
      end

    props = for %{kind: :prop} = field <- page.fields, do: {field.name, initial_value(field)}

    params =
      for {:params, :params, target} <- page.declarations do
        quote do
          @impl true
          def handle_params(params, uri, socket),
            do:
              unquote(
                Socket.finish(
                  DomainContract.call(target, [
                    quote(do: params),
                    quote(do: uri),
                    quote(do: socket)
                  ]),
                  :noreply,
                  quote(do: socket)
                )
              )
        end
      end

    adapter =
      quote do
        unquote(Socket.model(page))
        @impl true
        def mount(params, session, %Phoenix.LiveView.Socket{} = socket) do
          socket = socket |> assign(%{unquote_splicing(props)}) |> domain_contract_defaults()

          unquote(
            Socket.finish(
              DomainContract.call(mount, [
                quote(do: params),
                quote(do: session),
                quote(do: socket)
              ]),
              :ok,
              quote(do: socket)
            )
          )
        end

        unquote_splicing(params)
        unquote_splicing(Socket.info_routes(page.declarations, :view))
        unquote(Socket.routes(page.declarations))

        unquote_splicing(
          for field <- page.fields, field.kind == :prop, do: Component.Model.phoenix_attr(field)
        )

        @impl true
        Phoenix.Component.Declarative.def render(assigns) do
          unquote(DomainContract.call(page.render, [quote(do: assigns)]))
        end
      end

    Component.define(page, adapter, env)
  end

  defp operation!({kind, meta, [_, _]} = form, env) when kind in [:event, :info, :async],
    do: Socket.route!(form, %{env | line: meta[:line] || env.line})

  defp operation!({:params, _, [capture]}, env), do: target!(:params, :params, capture, 3, env)
  defp operation!({:mount, _, [capture]}, env), do: target!(:mount, :mount, capture, 3, env)

  defp operation!({:action, _, [name, capture]}, env) when is_atom(name),
    do: target!(:action, name, capture, :any, env)

  defp operation!(other, env),
    do: fail!(env, "invalid page declaration: #{Macro.to_string(other)}")

  defp target!(kind, name, capture, arity, env) do
    {target, check} = Component.target!(capture, arity, env)
    {{kind, name, target}, check}
  end

  defp initial_value(%{name: name, kind: :prop, options: options}) do
    case Keyword.fetch(options, :default) do
      {:ok, default} ->
        quote(do: Map.get_lazy(socket.assigns, unquote(name), fn -> unquote(default) end))

      :error ->
        quote(do: Map.fetch!(socket.assigns, unquote(name)))
    end
  end

  defp fail!(env, message),
    do: raise(CompileError, file: env.file, line: env.line, description: message)
end

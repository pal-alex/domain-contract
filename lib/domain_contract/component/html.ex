defmodule DomainContract.Component.Html do
  @moduledoc """
  A Phoenix function component. In `contract do`, declare the model and
  `render &template/1` or `render &View.render/1`. The template reads fields
  as individual assigns. The generated `html/1` exposes the input attrs
  to HEEx and tracks the dependencies of derived fields.

  Declare Phoenix slots alongside the model. A template can emit browser
  events using `phx-click` or `phx-change`. Declare the handler in the
  LiveView or targeted LiveComponent that owns the state, or declare named
  `event` and `async` handlers here and explicitly install them in the owner
  with `attach_html`. An attached handler receives the owner's socket. Its
  model changes are checked against the owner's contract.
  """

  alias DomainContract.Component
  alias DomainContract.Component.Model

  defmacro __using__([]) do
    quote do
      unquote(Component.prepare(__CALLER__, :html))
      use Phoenix.Component
      unquote(Component.declarations())
      import DomainContract.Component.Html, only: [contract: 1]
    end
  end

  defmacro contract(do: block) do
    env = __CALLER__
    contract = Component.Contract.parse!(block, env, :html)

    adapter =
      quote do
        unquote(wrapper(contract, env))

        defp domain_contract_render(assigns),
          do: unquote(DomainContract.call(contract.render, [quote(do: assigns)]))

        unquote(hooks(contract.declarations, env.module))
      end

    Component.define(contract, adapter, env)
  end

  defp wrapper(%{fields: fields, slots: slots, slot_names: slot_names}, env) do
    # Keep each expression and its input assigns visible to HEEx change tracking.
    forwards =
      Enum.map(fields, fn
        %{kind: :derived, name: name, from: keys} ->
          args = Enum.map_join(keys, ", ", &"@#{&1}")
          "#{name}={domain_contract_derive(#{inspect(name)}, [#{args}])}"

        %{name: name} ->
          "#{name}={@#{name}}"
      end)

    forwards = Enum.join(forwards ++ Enum.map(slot_names, &"#{&1}={@#{&1}}"), " ")
    wrapper = Model.wrapper(:html, "<.domain_contract_render #{forwards} />", env)

    quote do
      unquote_splicing(for field <- fields, field.kind != :derived, do: Model.phoenix_attr(field))
      unquote_splicing(slots)
      unquote(wrapper)
    end
  end

  @doc "Installs the HTML component's declared event and async handlers on this LiveView at mount."
  defmacro attach_html(component) do
    env = __CALLER__
    {child, _routes} = attachment!(component, env, :live_view)

    quote do
      Phoenix.LiveView.on_mount(
        {unquote(child), {:domain_contract_html, &__MODULE__.__domain_contract_transition__/2}}
      )
    end
  end

  @doc false
  def attachment!(component, env, owner_kind) do
    DomainContract.check_compiler!(env)

    unless Module.get_attribute(env.module, :domain_contract_component) == owner_kind,
      do: fail!(env, "attach_html requires a contracted socket owner")

    child = Macro.expand(component, env)
    Code.ensure_compiled!(child)
    attrs = Macro.compile_apply(child, :__info__, [:attributes], env)
    routes = attrs[:domain_contract_html_contract] || []
    if routes == [], do: fail!(env, "#{inspect(child)} must declare an HTML event or async task")

    unless Module.has_attribute?(env.module, :domain_contract_html_hooks) do
      Module.register_attribute(env.module, :domain_contract_html_hooks,
        accumulate: true,
        persist: true
      )
    end

    Module.put_attribute(env.module, :domain_contract_html_hooks, {child, routes})
    {child, routes}
  end

  @doc false
  def check_attachments!(env, declarations) do
    attachments = Module.get_attribute(env.module, :domain_contract_html_hooks) || []
    owners = [{env.module, route_names(declarations)} | attachments]

    for {owner, routes} <- owners, route <- routes, reduce: %{} do
      seen ->
        case Map.fetch(seen, route) do
          {:ok, other} ->
            fail!(env, "#{inspect(owner)} and #{inspect(other)} both handle #{inspect(route)}")

          :error ->
            Map.put(seen, route, owner)
        end
    end
  end

  defp route_names(declarations) do
    for {kind, name, _target} <- declarations, kind in [:event, :async], do: {kind, name}
  end

  @doc false
  def install(socket, child, routes, owner, wrap) do
    transition = quote(do: &unquote(owner).__domain_contract_transition__/2)
    install_hooks(socket, child, routes, transition, wrap)
  end

  defp install_hooks(socket, child, routes, transition, wrap) do
    routes
    |> Enum.map(fn
      {:event, _} -> :handle_event
      {:async, _} -> :handle_async
    end)
    |> Enum.uniq()
    |> Enum.reduce(socket, fn stage, attached ->
      checked =
        quote generated: true do
          case unquote(child).unquote(stage)(key, data, socket) do
            {:cont, ^socket} ->
              {:cont, socket}

            {:halt, next} ->
              {:halt, unquote(transition).(socket, next)}

            {:halt, reply, next} ->
              {:halt, reply, unquote(transition).(socket, next)}
          end
        end

      callback = quote do: fn key, data, socket -> unquote(wrap.(checked)) end

      DomainContract.declared(
        quote do
          Phoenix.LiveView.attach_hook(
            unquote(attached),
            unquote(child),
            unquote(stage),
            unquote(callback)
          )
        end
      )
    end)
  end

  defp hooks(declarations, child) do
    routes = route_names(declarations)

    if routes != [] do
      installed =
        install_hooks(
          quote(do: socket),
          child,
          routes,
          quote(do: transition),
          &Function.identity/1
        )

      quote do
        Module.register_attribute(__MODULE__, :domain_contract_html_contract, persist: true)
        @domain_contract_html_contract unquote(Macro.escape(routes))
        unquote(DomainContract.Component.Socket.routes(declarations, :html))

        def on_mount({:domain_contract_html, transition}, _params, _session, socket),
          do: {:cont, unquote(installed)}
      end
    end
  end

  defp fail!(env, message),
    do: raise(CompileError, file: env.file, line: env.line, description: message)
end

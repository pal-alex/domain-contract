defmodule Domain.Component.Html do
  @moduledoc """
  A Phoenix function component. In `contract do`, declare the model and
  `render &template/1` or `render &View.render/1`. The template reads fields
  as individual assigns. The generated `html/1` exposes the input attrs
  to HEEx and tracks the dependencies of derived fields.

  A LiveView that receives the component's events declares `attach_html Editor`.
  The hook reads LiveView assigns by model field name and writes local fields.
  Pass those same assigns to the component in the template. Rendering a
  component without events requires no registration.

  A named browser event invokes a /1 transition with the model. A field
  edited with `phx-change="edit"` invokes a /2 transition with its string
  value and the model. Other events continue to the next LiveView hook.
  """

  alias Domain.Component
  alias Domain.Component.Model

  defmacro __using__([]) do
    quote do
      unquote(Component.prepare(__CALLER__, :html))
      use Phoenix.Component
      unquote(Component.declarations())
      import Domain.Component.Html, only: [contract: 1]
    end
  end

  defmacro contract(do: block) do
    env = __CALLER__
    contract = Component.Contract.parse!(block, env, action: :any, event: :any)

    adapter =
      quote do
        unquote(wrapper(contract.fields, env))

        defp domain_render(assigns),
          do: unquote(Domain.call(contract.render, [quote(do: assigns)]))

        unquote(hook(contract))
      end

    Component.define(contract, adapter, env)
  end

  defp wrapper(fields, env) do
    # Keep each expression and its input assigns visible to HEEx change tracking.
    forwards =
      Enum.map_join(fields, " ", fn
        %{kind: :derived, name: name, from: keys} ->
          args = Enum.map_join(keys, ", ", &"@#{&1}")
          "#{name}={domain_derive(#{inspect(name)}, [#{args}])}"

        %{name: name} ->
          "#{name}={@#{name}}"
      end)

    wrapper = Model.wrapper(:html, "<.domain_render #{forwards} />", env)

    quote do
      unquote_splicing(for field <- fields, field.kind != :derived, do: Model.phoenix_attr(field))
      unquote(wrapper)
    end
  end

  defmacro attach_html(component) do
    env = __CALLER__
    Domain.check_compiler!(env)
    component = Macro.expand(component, env)
    Code.ensure_compiled!(component)
    attrs = Macro.compile_apply(component, :__info__, [:attributes], env)

    routes =
      case attrs[:domain_html_contract] do
        [_ | _] = routes -> routes
        _ -> fail!(env, "#{inspect(component)} must be an Html component with events")
      end

    quote do
      Domain.Component.Html.register!(__ENV__, unquote(component), unquote(Macro.escape(routes)))
      Phoenix.LiveView.on_mount({unquote(component), :domain_html})
    end
  end

  @doc false
  def register!(env, component, routes) do
    unless Phoenix.LiveView in Module.get_attribute(env.module, :behaviour, []),
      do: fail!(env, "attach_html requires a LiveView")

    unless Module.has_attribute?(env.module, :domain_html_hooks),
      do:
        Module.register_attribute(env.module, :domain_html_hooks, accumulate: true, persist: true)

    for {other, existing} <- Module.get_attribute(env.module, :domain_html_hooks),
        route <- routes,
        route in existing do
      fail!(env, "#{inspect(component)} and #{inspect(other)} both handle #{inspect(route)}")
    end

    Module.put_attribute(env.module, :domain_html_hooks, {component, routes})
  end

  defp hook(%{events: []}), do: nil

  defp hook(%{fields: fields, locals: locals, events: events}) do
    routes = for {route, _target} <- events, do: route

    inputs =
      for field <- fields, field.kind != :derived do
        key = field.name

        expr =
          case field do
            %{kind: :prop, options: [required: true]} ->
              quote(do: Map.fetch!(assigns, unquote(key)))

            %{kind: :prop, options: [default: value]} ->
              quote(do: Map.get_lazy(assigns, unquote(key), fn -> unquote(value) end))

            %{kind: :local, default: value} ->
              quote(do: Map.get_lazy(assigns, unquote(key), fn -> unquote(value) end))
          end

        {key, expr}
      end

    attach =
      Domain.declared(
        quote(
          do: Phoenix.LiveView.attach_hook(socket, __MODULE__, :handle_event, &domain_event/3)
        )
      )

    quote do
      Module.register_attribute(__MODULE__, :domain_html_contract, persist: true)
      @domain_html_contract unquote(Macro.escape(routes))

      @doc false
      def on_mount(:domain_html, _params, _session, %{view: view} = socket) do
        bindings =
          :erlang.get_module_info(view, :attributes)
          |> Keyword.get_values(:domain_html_hooks)
          |> List.flatten()

        unless List.keymember?(bindings, __MODULE__, 0),
          do:
            raise(
              ArgumentError,
              "declare attach_html for #{inspect(__MODULE__)} in #{inspect(view)}"
            )

        {:cont, unquote(attach)}
      end

      unquote(Model.derive(fields))
      defp hook_model(assigns), do: derive_model(nil, %{unquote_splicing(inputs)})

      defp domain_event(name, params, %{assigns: assigns} = socket) do
        case transition(name, params) do
          {:skip, disposition} ->
            {disposition, socket}

          apply_transition ->
            model = hook_model(assigns)
            next = apply_transition.(model)
            validate_transition!(model, next)
            {:halt, assign(socket, Map.take(next, unquote(locals)))}
        end
      end
    end
  end

  defp fail!(env, message),
    do: raise(CompileError, file: env.file, line: env.line, description: message)
end

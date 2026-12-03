defmodule Domain.Component.Live do
  @moduledoc """
  A LiveComponent with declared model fields and addressed transitions.

  The `contract do` block names a template with `render &template/1` or
  `render &View.render/1`. Phoenix calls the generated `render/1` with the
  instance assigns, including `@model` and `@myself`.

  Inside `model`, attrs with `prop: true` are read-only props of the generated `live/1`
  wrapper. Other attrs with a default belong to the instance. An attr with `via`
  is derived on first presentation and when one of its `from` fields changes.
  Without `from` its builder takes no arguments.

  `event :edit_text, &Draft.edit/2` receives the string from `name="edit_text"`
  on `phx-change="edit"` targeted at the component. Phoenix's `_target` selects
  one field even when a form sends several. `command :load, &Draft.load/2`
  generates `load(component_id, payload)` for the owning LiveView process.
  A named browser event such as `event :clear, &Draft.clear/1` receives the model.
  Each transition returns the updated model.

  `action :id, &Draft.id/1` exports an ordinary synchronous function with
  the arity of its target. Additional public helpers must be declared.
  Use `defp` for component-local functions.
  """

  alias Domain.Component
  alias Domain.Component.Model

  defmacro __using__([]) do
    quote do
      unquote(Component.prepare(__CALLER__, :live))
      use Phoenix.LiveComponent
      unquote(Component.declarations())
      import Domain.Component.Live, only: [contract: 1]
    end
  end

  defmacro contract(do: block) do
    env = __CALLER__

    contract =
      Component.Contract.parse!(block, env, [action: :any, event: :any, command: 2], [
        :id,
        :domain_command
      ])

    Component.define(contract, adapter(contract, env), env)
  end

  defp wrapper(fields, env) do
    props = for %{kind: :prop, name: name} <- fields, do: name
    forwards = Enum.map_join(props, " ", &"#{&1}={@#{&1}}")

    wrapper =
      Model.wrapper(:live, "<.live_component module={__MODULE__} id={@id} #{forwards} />", env)

    quote do
      attr(:id, :string, required: true)
      unquote_splicing(for field <- fields, field.kind == :prop, do: Model.phoenix_attr(field))
      unquote(wrapper)
    end
  end

  defp adapter(%{fields: fields, events: events, commands: commands, render: render}, env) do
    props = for %{kind: :prop, name: name} <- fields, do: name
    defaults = for %{kind: :local, name: name, default: value} <- fields, do: {name, value}

    public =
      for {name, _} <- commands do
        delivery =
          Domain.declared(
            quote(
              do:
                Phoenix.LiveView.send_update(__MODULE__,
                  id: id,
                  domain_command: {unquote(name), payload}
                )
            )
          )

        quote do
          def unquote(name)(id, payload), do: unquote(delivery)
        end
      end

    update =
      for {name, target} <- commands do
        quote do
          def update(
                %{id: id, domain_command: {unquote(name), payload}} = input,
                %{assigns: %{id: id, model: model}} = socket
              )
              when map_size(input) == 2 do
            next = unquote(Domain.call(target, [quote(do: payload), quote(do: model)]))
            {:ok, commit_model(socket, model, next)}
          end
        end
      end

    event_names =
      events |> Enum.map(fn {route, _} -> Component.Event.wire_name(route) end) |> Enum.uniq()

    prop_pattern = {:%{}, [], Enum.map([:id | props], &{&1, {:_, [], __MODULE__}})}

    quote do
      unquote(wrapper(fields, env))
      @impl true
      def render(assigns), do: unquote(Domain.call(render, [quote(do: assigns)]))

      @domain_component_defaults %{unquote_splicing(defaults)}
      unquote(Model.derive(fields))
      unquote_splicing(public)
      @impl true
      unquote_splicing(update)

      def update(unquote(prop_pattern) = input, %{assigns: assigns} = socket)
          when map_size(input) == unquote(length(props) + 1) do
        previous = Map.get(assigns, :model)

        base =
          Map.merge(
            previous || @domain_component_defaults,
            Map.take(input, unquote(props))
          )

        {:ok, assign(socket, id: input.id, model: derive_model(previous, base))}
      end

      if unquote(events != []) do
        @impl true
        def handle_event(name, params, %{assigns: %{model: model}} = socket)
            when name in unquote(event_names) do
          case transition(name, params) do
            apply_transition when is_function(apply_transition, 1) ->
              {:noreply, commit_model(socket, model, apply_transition.(model))}

            _ ->
              {:noreply, socket}
          end
        end
      end

      if unquote(events != [] or commands != []) do
        defp commit_model(socket, previous, next) do
          validate_transition!(previous, next)
          assign(socket, :model, derive_model(previous, next))
        end
      end
    end
  end
end

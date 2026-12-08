defmodule DomainContract.Component.Live do
  @moduledoc """
  A LiveComponent with declared model fields and events.

  The `contract do` block names a template with `render &template/1` or
  `render &View.render/1`. Phoenix calls the generated `render/1` with the
  model fields and slots as individual assigns, plus the instance target `@myself`.

  Inside `model`, attrs with `prop: true` are read-only props of the generated `live/1`
  wrapper. Other attrs with a default belong to the instance. An attr with `via`
  is derived on first presentation and when one of its `from` fields changes.
  Without `from` its builder takes no arguments.

  `event :change_minutes, &change_minutes/2` receives the original params
  from `phx-change="change_minutes"` and the component socket. A /1 handler
  receives just the socket. Atom and string names identify the same event.

  Declare `info :saved, &saved/2` for a server message addressed to this instance.
  Use `send_info/3` in its LiveView process, or `send_info/4` with that process's PID.
  Info uses the same message shapes and model checks as `DomainContract.LiveView`.

  `action :id, &Draft.id/1` exports an ordinary function with
  the arity of its target. Additional public helpers must be declared.
  Use `defp` for component-local functions.

  The parent supplies props and slots through `.live`. A declared `mount &open/1` runs
  once per instance, after its first props, slots and model fields are available and
  before its first render. On subsequent renders
  the component keeps its local fields and recomputes affected derived fields.

  Use `async :task, &finish/3` for a named task. Handlers return a socket. A socket event may also return
  `{:reply, payload, socket}`. Only the parent can replace props.
  """

  alias DomainContract.Component
  alias DomainContract.Component.Model
  alias DomainContract.Component.Socket

  @doc "Sends an info message to the mounted component identified by module and id."
  defmacro send_info(pid \\ quote(do: self()), module, id, message) do
    quote do
      Phoenix.LiveView.send_update(unquote(pid), unquote(module),
        id: unquote(id),
        __domain_contract_info__: unquote(message)
      )
    end
  end

  defmacro __using__([]) do
    quote do
      unquote(Component.prepare(__CALLER__, :live))
      use Phoenix.LiveComponent
      unquote(Component.declarations())
      import DomainContract.Component.Live, only: [contract: 1]
    end
  end

  defmacro contract(do: block) do
    env = __CALLER__

    contract = Component.Contract.parse!(block, env, :live)

    Component.define(contract, adapter(contract, env), env)
  end

  defp wrapper(%{fields: fields, slots: slots, slot_names: slot_names}, env) do
    props = for %{kind: :prop, name: name} <- fields, do: name
    forwards = Enum.map_join(props ++ slot_names, " ", &"#{&1}={@#{&1}}")

    wrapper =
      Model.wrapper(:live, "<.live_component module={__MODULE__} id={@id} #{forwards} />", env)

    quote do
      attr(:id, :string, required: true)
      unquote_splicing(for field <- fields, field.kind == :prop, do: Model.phoenix_attr(field))
      unquote_splicing(slots)
      unquote(wrapper)
    end
  end

  defp adapter(
         %{fields: fields, render: render} = contract,
         env
       ) do
    props = for %{kind: :prop, name: name} <- fields, do: name

    inputs = [:id | props ++ contract.slot_names]
    prop_pattern = {:%{}, [], Enum.map(inputs, &{&1, {:_, [], __MODULE__}})}

    mount =
      case List.keyfind(contract.declarations, :mount, 0) do
        nil ->
          quote(do: socket)

        {:mount, :mount, target} ->
          quote do
            if Map.has_key?(previous, :id) do
              socket
            else
              __domain_contract_transition__(
                socket,
                unquote(DomainContract.call(target, [quote(do: socket)]))
              )
            end
          end
      end

    uploads =
      for {:upload, name, target} <- contract.declarations do
        quote do
          def __domain_contract_upload__(unquote(name) = name, entry, socket) do
            unquote(
              Socket.finish(
                DomainContract.call(target, [quote(do: name), quote(do: entry), quote(do: socket)]),
                :noreply,
                quote(do: socket)
              )
            )
          end
        end
      end

    quote do
      unquote(wrapper(contract, env))
      @impl true
      def render(assigns), do: unquote(DomainContract.call(render, [quote(do: assigns)]))
      unquote(Socket.model(contract))
      unquote_splicing(uploads)

      @impl true
      def update(unquote(prop_pattern) = input, %Phoenix.LiveView.Socket{} = socket)
          when map_size(input) == unquote(length(inputs)) do
        previous = socket.assigns
        next = socket |> domain_contract_defaults() |> assign(input)
        socket = domain_contract_finish(next, next, previous)
        {:ok, unquote(mount)}
      end

      unquote_splicing(Socket.info_routes(contract.declarations, :component))
      unquote(Socket.routes(contract.declarations))
    end
  end
end

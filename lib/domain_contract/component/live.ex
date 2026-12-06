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

  `action :id, &Draft.id/1` exports an ordinary function with
  the arity of its target. Additional public helpers must be declared.
  Use `defp` for component-local functions.

  The parent supplies props and slots through `.live`. A declared `mount &open/1`
  runs once per instance. By default mount sees the initial derived fields.

  Declare `update &reconcile/2` to run on every parent prop update, including the
  first. The adapter installs props, slots and local defaults, runs mount on the
  first update, then calls `reconcile(previous_assigns, socket)`. The first
  `previous_assigns` has no `:id`. Later it contains the previous model. Both
  callbacks return a socket and can change declared locals. With this declaration,
  derived fields are built after reconciliation, so mount and reconcile can
  initialize their inputs. Later reconciliations see the previous derived values.

  Declare `notification :saved, &saved/2` to receive
  `Phoenix.LiveView.send_update(Editor, id: id, notification: "saved", payload: value)`.
  The name may be an atom or a string. The adapter calls `saved(value, socket)`
  on the mounted instance and checks the returned socket just like an event.
  A notification skips the parent update callback.

  Use `async :task, &finish/3` for a named task. Handlers return a socket. A socket event may also return
  `{:reply, payload, socket}`. Only the parent can replace props.
  """

  alias DomainContract.Component
  alias DomainContract.Component.Model
  alias DomainContract.Component.Socket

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

    notifications =
      for {:notification, name, target} <- contract.declarations do
        quote do
          defp domain_contract_notification(unquote(name), payload, socket),
            do: unquote(DomainContract.call(target, [quote(do: payload), quote(do: socket)]))
        end
      end

    if notifications != [] and Enum.sort(inputs) == [:id, :notification, :payload] do
      raise CompileError,
        file: env.file,
        line: env.line,
        description: "parent inputs have the same keys as a notification envelope"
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
      unquote_splicing(notifications)

      @impl true
      def update(unquote(prop_pattern) = input, %Phoenix.LiveView.Socket{} = socket)
          when map_size(input) == unquote(length(inputs)) do
        previous = socket.assigns
        socket = socket |> domain_contract_defaults() |> assign(input)
        {:ok, unquote(parent_update(contract.declarations))}
      end

      unquote(
        if notifications != [] do
          quote do
            def update(
                  %{id: id, notification: name, payload: payload} = input,
                  %Phoenix.LiveView.Socket{assigns: %{id: id}} = socket
                )
                when map_size(input) == 3 and (is_atom(name) or is_binary(name)) do
              wire = if is_atom(name), do: Atom.to_string(name), else: name
              next = domain_contract_notification(wire, payload, socket)
              {:ok, __domain_contract_transition__(socket, next)}
            end
          end
        end
      )

      unquote(Socket.routes(contract.declarations))
    end
  end

  defp parent_update(declarations) do
    mount = List.keyfind(declarations, :mount, 0)

    case List.keyfind(declarations, :update, 0) do
      nil ->
        quote do
          socket = domain_contract_finish(socket, socket, previous)
          unquote(mount_once(mount, :__domain_contract_transition__))
        end

      {:update, :update, target} ->
        quote do
          socket = unquote(mount_once(mount, :domain_contract_validate))
          next = unquote(DomainContract.call(target, [quote(do: previous), quote(do: socket)]))
          domain_contract_finish(socket, next, previous)
        end
    end
  end

  defp mount_once(nil, _check), do: quote(do: socket)

  defp mount_once({:mount, :mount, target}, check) do
    quote do
      if Map.has_key?(previous, :id) do
        socket
      else
        unquote(check)(socket, unquote(DomainContract.call(target, [quote(do: socket)])))
      end
    end
  end
end

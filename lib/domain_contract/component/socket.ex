defmodule DomainContract.Component.Socket do
  @moduledoc false

  alias DomainContract.Component.Model

  # Generate this code in the owner. Installed Phoenix components do not depend
  # on the compiler application at runtime.
  def model(contract) do
    locals = contract.locals
    base = for field <- contract.fields, field.kind != :derived, do: field.name
    derived = for field <- contract.fields, field.kind == :derived, do: field.name
    defaults = for %{kind: :local} = field <- contract.fields, do: field
    streams = contract.streams
    uploads = for {:upload, name, _} <- contract.declarations, do: name

    quote do
      unquote(if derived != [], do: Model.derive(contract.fields))

      defp domain_contract_defaults(socket) do
        unquote_splicing(
          for field <- defaults do
            quote do
              socket =
                if Map.has_key?(Map.fetch!(socket, :assigns), unquote(field.name)),
                  do: socket,
                  else: assign(socket, unquote(field.name), unquote(field.default))
            end
          end
        )

        socket
      end

      @doc false
      def __domain_contract_transition__(%Phoenix.LiveView.Socket{} = before, next),
        do: domain_contract_finish(before, next, before.assigns)

      defp domain_contract_finish(
             %Phoenix.LiveView.Socket{} = before,
             %Phoenix.LiveView.Socket{} = next,
             previous
           ) do
        _ = previous

        writable =
          unquote(
            [:__changed__, :flash | locals] ++
              if(uploads == [], do: [], else: [:uploads]) ++
              if(streams == [], do: [], else: [:streams])
          )

        if Map.drop(before.assigns, writable) !== Map.drop(next.assigns, writable) do
          keys = Map.keys(before.assigns) ++ Map.keys(next.assigns)

          changed =
            Enum.filter(
              Enum.uniq(keys) -- writable,
              &(Map.fetch(before.assigns, &1) !== Map.fetch(next.assigns, &1))
            )

          raise ArgumentError,
                "#{inspect(__MODULE__)} transitions may only change declared local fields and flash; changed #{inspect(changed)}"
        end

        unquote(
          if uploads != [] do
            quote do
              uploads = next.assigns[:uploads] || %{}

              unless Map.keys(uploads) -- unquote([:__phoenix_refs_to_names__ | uploads]) == [],
                do: raise(ArgumentError, "undeclared upload")
            end
          end
        )

        unquote(
          if streams != [] do
            quote do
              streams = next.assigns[:streams] || %{}
              configured = Map.keys(Map.get(streams, :__configured__, %{}))
              names = Map.keys(streams) -- [:__ref__, :__changed__, :__configured__]

              unless Enum.all?(names ++ configured, &(&1 in unquote(streams))),
                do: raise(ArgumentError, "undeclared stream")
            end
          end
        )

        unless Enum.all?(unquote(locals), &Map.has_key?(next.assigns, &1)),
          do: raise(ArgumentError, "#{inspect(__MODULE__)} must preserve declared model fields")

        unquote(
          if derived == [] do
            quote(do: next)
          else
            quote do
              previous = if Enum.all?(unquote(derived), &Map.has_key?(previous, &1)), do: previous
              model = derive_model(previous, Map.take(next.assigns, unquote(base)))
              assign(next, Map.take(model, unquote(derived)))
            end
          end
        )
      end
    end
  end

  def finish(call, kind, before \\ quote(do: socket)) do
    quote do: {unquote(kind), __domain_contract_transition__(unquote(before), unquote(call))}
  end

  def route!({:event, _, [name, capture]}, env) when is_atom(name) or is_binary(name) do
    {target, check} = DomainContract.Component.target!(capture, :any, env)
    unless elem(target, 2) in [1, 2], do: fail!(env, "event expects a /1 or /2 capture")
    {{:event, to_string(name), target}, check}
  end

  def route!({:async, _, [name, capture]}, env) when is_atom(name),
    do: target!(:async, name, capture, 3, env)

  def route!({:info, _, [name, capture]}, env) when is_atom(name) do
    {target, check} = DomainContract.Component.target!(capture, :any, env)
    unless elem(target, 2) in [1, 2], do: fail!(env, "info expects a /1 or /2 capture")
    {{:info, name, target}, check}
  end

  def route!({:info, _, [pattern, capture]}, env) do
    unless valid_pattern?(pattern),
      do: fail!(env, "info expects a literal message pattern with wildcards")

    pattern =
      Macro.prewalk(pattern, fn
        {form, _, args} -> {form, [], args}
        other -> other
      end)

    target!(:info, pattern, capture, 2, env)
  end

  def route!(form, env), do: fail!(env, "invalid contract declaration: #{Macro.to_string(form)}")

  def target!(kind, name, capture, arity, env) do
    {target, check} = DomainContract.Component.target!(capture, arity, env)
    {{kind, name, target}, check}
  end

  defp valid_pattern?({:_, _, context}), do: is_atom(context)

  defp valid_pattern?({op, _, args}) when op in [:{}, :%{}],
    do: Enum.all?(args, &valid_pattern?/1)

  defp valid_pattern?({a, b}), do: valid_pattern?(a) and valid_pattern?(b)
  defp valid_pattern?(v), do: is_atom(v) or is_binary(v) or is_number(v)

  def routes(declarations, owner \\ :live) do
    tasks = for {:async, name, target} <- declarations, do: async(name, target, owner)
    events = for {:event, name, target} <- declarations, do: event(name, target, owner)
    fallback = if owner == :html, do: :cont, else: :noreply

    quote do
      unquote_splicing(events)

      unquote(
        if owner == :html and events != [],
          do: quote(do: def(handle_event(_, _, socket), do: {:cont, socket}))
      )

      unquote_splicing(tasks)

      unquote(
        if tasks != [],
          do: quote(do: def(handle_async(_, _, socket), do: {unquote(fallback), socket}))
      )
    end
  end

  # Attachment validates the returned socket in the actual LiveView or LiveComponent.
  defp checked(:html), do: quote(do: next)
  defp checked(:live), do: quote(do: __domain_contract_transition__(socket, next))

  defp event(name, {_, _, arity} = target, owner) do
    params = if arity == 2, do: quote(do: params), else: quote(do: _params)
    args = if arity == 2, do: [params, quote(do: socket)], else: [quote(do: socket)]
    reply = if owner == :html, do: :halt, else: :reply
    handled = if owner == :html, do: :halt, else: :noreply

    quote generated: true do
      unquote(if owner == :live, do: quote(do: @impl(true)))

      def handle_event(unquote(name), unquote(params), socket) do
        case unquote(DomainContract.call(target, args)) do
          {:reply, payload, %Phoenix.LiveView.Socket{} = next} ->
            {unquote(reply), payload, unquote(checked(owner))}

          %Phoenix.LiveView.Socket{} = next ->
            {unquote(handled), unquote(checked(owner))}
        end
      end
    end
  end

  def info_routes(declarations, owner) do
    for {:info, pattern, target} <- declarations do
      {head, args} = info_args(pattern, target)
      info_clause(owner, head, DomainContract.call(target, args))
    end
  end

  defp info_args(name, {_, _, 1}), do: {name, [quote(do: socket)]}

  defp info_args(pattern, _target) do
    input = quote(do: input)

    head =
      if is_atom(pattern),
        do: {pattern, input},
        else: quote(do: unquote(pattern) = unquote(input))

    {head, [input, quote(do: socket)]}
  end

  defp info_clause(:view, head, call) do
    quote do
      @impl true
      def handle_info(unquote(head), socket), do: unquote(finish(call, :noreply))
    end
  end

  defp info_clause(:component, head, call) do
    quote do
      def update(
            %{id: id, __domain_contract_info__: unquote(head)} = envelope,
            %Phoenix.LiveView.Socket{assigns: %{id: id}} = socket
          )
          when map_size(envelope) == 2,
          do: unquote(finish(call, :ok))
    end
  end

  defp async(name, target, owner) do
    handled = if owner == :html, do: :halt, else: :noreply

    quote do
      unquote(if owner == :live, do: quote(do: @impl(true)))

      def handle_async(key, result, socket)
          when key == unquote(name) or (is_tuple(key) and elem(key, 0) == unquote(name)) do
        next =
          unquote(
            DomainContract.call(target, [quote(do: key), quote(do: result), quote(do: socket)])
          )

        {unquote(handled), unquote(checked(owner))}
      end
    end
  end

  defp fail!(env, message),
    do: raise(CompileError, file: env.file, line: env.line, description: message)
end

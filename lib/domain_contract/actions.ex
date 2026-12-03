defmodule DomainContract.Actions do
  @moduledoc false

  # Wire schemas remain independent of where the provider implements each operation.
  def compile(env, operations) do
    actions = Module.get_attribute(env.module, :domain_contract_actions)
    fallback = Module.get_attribute(env.module, :domain_contract_fallback)
    names = Enum.map(actions, fn {name, _} -> Atom.to_string(name) end)

    if actions == [] and is_nil(fallback) do
      {nil, []}
    else
      if names -- operations != [] or operations -- names != [],
        do: fail!(env, "declare an action for every operation: #{inspect(operations -- names)}")

      if Module.defines?(env.module, {:call, 3}),
        do: fail!(env, "call/3 is generated from operation actions")

      {clauses, targets} =
        Enum.map(actions, fn {name, capture} ->
          clause(env, Atom.to_string(name), capture)
        end)
        |> Enum.unzip()

      {default, targets} =
        if fallback do
          {default, target} = clause(env, nil, fallback)
          {default, [target | targets]}
        else
          {nil, targets}
        end

      if Enum.any?(targets, fn {module, _, _} -> module != nil end) do
        Domain.check_compiler!(env)

        Module.register_attribute(env.module, :domain_transitions,
          accumulate: true,
          persist: true
        )

        for target <- targets, elem(target, 0) != nil do
          Module.put_attribute(env.module, :domain_transitions, {:action, :operation, target})
        end
      end

      {quote do
         @impl DomainContract.Implementation
         unquote_splicing(clauses)
         unquote(default)
       end, names}
    end
  end

  defp clause(env, operation, capture) do
    {{module, name, arity} = target, check} = Domain.named_target!(capture, :any, env)

    if arity > 3 or (is_nil(operation) and arity != 3),
      do: fail!(env, "operation actions accept up to three arguments; fallback takes three")

    if is_nil(module) and not Module.defines?(env.module, {name, arity}, :defp),
      do: fail!(env, "declare private action target #{name}/#{arity}")

    input = Macro.var(if(arity >= 1, do: :input, else: :_), __MODULE__)
    context = Macro.var(if(arity >= 2, do: :context, else: :_), __MODULE__)
    wire_name = operation || quote(do: operation)

    args =
      if arity == 3, do: [wire_name, input, context], else: Enum.take([input, context], arity)

    {quote do
       unquote(check)

       def call(unquote(wire_name), unquote(input), unquote(context)),
         do: unquote(Domain.call(target, args))
     end, target}
  end

  defp fail!(env, message),
    do: raise(CompileError, file: env.file, line: env.line, description: message)
end

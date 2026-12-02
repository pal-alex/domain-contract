defmodule DomainContract.Owned do
  @moduledoc "Private helpers and hooks inherit their public owner's dependency restrictions."
  defmacro __using__(owner: owner) do
    owner = Macro.expand(owner, __CALLER__)

    quote do
      @domain_contract_owner unquote(owner)
      Module.register_attribute(__MODULE__, :domain_contract_calls, accumulate: true)
      require DomainContract
      require DomainContract.UI
      @before_compile DomainContract.Owned
    end
  end

  @doc false
  def owner(env) do
    if Module.get_attribute(env.module, :domain_contract_declared),
      do: env.module,
      else: Module.get_attribute(env.module, :domain_contract_owner) || env.module
  end

  def record(env, target, surface, name, input \\ nil) do
    target = Macro.expand(target, env)
    name = Macro.expand(name, env)

    if is_atom(target) and (is_atom(name) or is_binary(name)) do
      Module.put_attribute(
        env.module,
        :domain_contract_calls,
        {target, to_string(surface), to_string(name), input, env.line}
      )

      :recorded
    end
  end

  def validate(env, artifact) do
    for {target, surface, name, input, line} <-
          Module.get_attribute(env.module, :domain_contract_calls) || [] do
      provider =
        if Atom.to_string(target) == artifact["module"] and surface == "notifications" do
          artifact
        else
          reference = Enum.find(artifact["consumes"], &(&1["module"] == Atom.to_string(target)))

          unless reference,
            do:
              raise(CompileError,
                file: env.file,
                line: line,
                description: "undeclared dependency #{inspect(target)} for #{inspect(env.module)}"
              )

          DomainContract.Reference.definition(
            reference,
            Map.put(artifact, "schemas", DomainContract.Schemas.index([artifact]))
          )
        end

      unless Enum.any?(provider[surface], &(&1["name"] == name)),
        do:
          raise(CompileError,
            file: env.file,
            line: line,
            description: "undeclared #{surface} #{inspect(target)}.#{name}"
          )

      if surface == "operations" do
        case check_literal_input(provider, name, input) do
          :ok ->
            :ok

          {:error, reason} ->
            raise CompileError,
              file: env.file,
              line: line,
              description:
                "invalid literal input for #{inspect(target)}.#{name}: #{inspect(reason)}"
        end
      end
    end

    :ok
  end

  @doc false
  def check_literal_input(schema, operation, ast) do
    case literal(ast) do
      {:ok, value} -> DomainContract.Runtime.input(schema, operation, value)
      :dynamic -> :ok
    end
  end

  # Decode data only; checking a build must never evaluate application code.
  defp literal({:%{}, _, fields}) do
    case literal(fields) do
      {:ok, fields} -> {:ok, Map.new(fields)}
      :dynamic -> :dynamic
    end
  end

  defp literal({:{}, _, fields}) do
    case literal(fields) do
      {:ok, fields} -> {:ok, List.to_tuple(fields)}
      :dynamic -> :dynamic
    end
  end

  defp literal({left, right}) do
    with {:ok, left} <- literal(left), {:ok, right} <- literal(right), do: {:ok, {left, right}}
  end

  defp literal(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, values} ->
      case literal(item) do
        {:ok, value} -> {:cont, {:ok, [value | values]}}
        :dynamic -> {:halt, :dynamic}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      :dynamic -> :dynamic
    end
  end

  defp literal(value) when is_atom(value) or is_binary(value) or is_number(value),
    do: {:ok, value}

  defp literal(_), do: :dynamic

  defmacro __before_compile__(env) do
    owner = Module.get_attribute(env.module, :domain_contract_owner)
    Code.ensure_compiled!(owner)

    if Module.get_attribute(env.module, :domain_contract_declared) do
      unless Module.get_attribute(env.module, :contract_operations) == [],
        do:
          raise(CompileError,
            file: env.file,
            line: env.line,
            description: "a private declaration cannot publish domain operations"
          )
    else
      validate(env, DomainContract.Info.canonical(owner))
    end

    quote do
      Module.register_attribute(__MODULE__, :domain_contract_owner_metadata, persist: true)
      @domain_contract_owner_metadata unquote(owner)
    end
  end
end

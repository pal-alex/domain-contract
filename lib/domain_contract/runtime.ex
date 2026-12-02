defmodule DomainContract.Runtime do
  @moduledoc """
  Routes internal calls through declared operations. External dispatch also validates
  incoming requests, including the exact map key representation.

  Descriptions remain normative behavioral rules for implementations and callers;
  this validator does not interpret or enforce them. A successful structural check
  does not prove ownership, idempotency, lifecycle or other behavioral guarantees.
  """
  alias DomainContract.Info

  @doc "Invokes an admitted internal operation without walking the values crossing the call."
  def invoke(owner, target, operation, input, context) when is_atom(target) do
    name = to_string(operation)

    with :ok <- permitted(owner, target, name, context),
         {:ok, {_revision, call}} <- capture(target) do
      call.(name, input, context)
    end
  rescue
    error in DomainContract.InvocationError -> {:error, error.reason}
  end

  def invoke(_, _, _, _, _), do: {:error, {:invalid_contract, :invocation}}

  # The compiler checked this exact edge. Only an installed owner's own entry
  # can use it; adapters and explicitly narrowed contexts keep their boundary.
  defp permitted({:compiled, owner}, target, name, context) do
    case DomainContract.Context.fetch(context) do
      {:ok, %{compiled_owner: ^owner}} -> :ok
      _ -> permitted(owner, target, name, context)
    end
  end

  defp permitted(owner, target, name, nil) do
    if is_atom(owner) and function_exported?(owner, :__contract_routes__, 0) do
      case Map.fetch(owner.__contract_routes__(), Atom.to_string(target)) do
        {:ok, {names, _, _}} -> allowed_operation(names, name)
        :error -> {:error, {:invalid_contract, :undeclared_dependency}}
      end
    else
      # An older loaded owner only exports its canonical artifact.
      with {:ok, consumer, _} <- consumer(owner, nil),
           {:ok, ref} <- declared_dependency(consumer, target),
           {:ok, _} <- operation(definition(consumer, ref), name),
           do: :ok
    end
  end

  defp permitted(owner, target, name, context) do
    with {:ok, consumer, binding} <- consumer(owner, context),
         {:ok, ref} <- declared_dependency(consumer, target),
         {:ok, names} <- DomainContract.Context.allowed_operations(binding, ref["schema"]) do
      allowed_operation(names, name)
    end
  end

  defp allowed_operation(names, name) do
    if name in names, do: :ok, else: {:error, {:invalid_contract, :invalid_operation}}
  end

  defp capture(target) do
    if Code.ensure_loaded?(target) and function_exported?(target, :__contract_entry__, 0),
      do: {:ok, target.__contract_entry__()},
      else: {:error, {:unavailable, target}}
  end

  @doc "Admits an external operation, checks its input, and forwards the provider reply."
  def dispatch(owner, target, operation, input, context) when is_atom(target) do
    with {:ok, consumer, binding} <- consumer(owner, context),
         {:ok, reference} <- declared_dependency(consumer, target),
         {:ok, {revision, call}} <- capture(target),
         {:ok, schema} <-
           transport_schema(consumer, reference, target, revision, binding) do
      checked_call(schema, operation, input, fn -> call.(to_string(operation), input, context) end)
    else
      {:error, reason} -> {:failure, reason}
    end
  rescue
    error in DomainContract.InvocationError -> {:failure, error.reason}
  end

  def dispatch(_, _, _, _, _), do: {:failure, {:invalid_contract, :invocation}}

  @doc "Checks incoming peer input once and forwards the implementation's outcome."
  def checked_call(schema, operation, input, deliver) do
    with {:ok, declaration} <- operation(schema, operation),
         entities = Map.new(schema["entities"], &{&1["name"], &1}),
         :ok <- value(declaration, :input, input, entities) do
      case deliver.() do
        {status, _} = result when status in [:ok, :error, :failure] -> result
        _ -> {:failure, {:invalid_contract, :invalid_result}}
      end
    else
      {:invalid_value, path, expected} ->
        {:failure,
         {:invalid_contract,
          %{
            "module" => schema["module"],
            "operation" => to_string(operation),
            "path" => Enum.map(path, &diagnostic_key/1),
            "expected" => expected
          }}}

      {:error, reason} ->
        {:failure, reason}
    end
  end

  defp transport_schema(consumer, reference, target, revision, nil) do
    expected = definition(consumer, reference)

    if approved?(target, reference, revision, expected),
      do: {:ok, expected},
      else: {:error, {:invalid_contract, :provider_mismatch}}
  end

  defp transport_schema(_, reference, _, revision, _binding),
    do: DomainContract.SchemaStore.admitted_schema(reference["schema"], revision)

  defp approved?(target, reference, schema, expected) do
    if reference["schema"] == schema do
      true
    else
      provider = target.__contract__()

      DomainContract.Schemas.id(provider) == schema and
        DomainContract.Compatibility.satisfies(provider, expected) == :ok
    end
  end

  defp consumer(:context, nil), do: {:error, {:invalid_contract, :caller_context}}

  defp consumer(owner, nil) when is_atom(owner), do: {:ok, Info.canonical(owner), nil}

  defp consumer(owner, nil) do
    with :ok <- DomainContract.Artifact.validate(owner),
         do: {:ok, Info.canonical(owner), nil}
  end

  defp consumer(owner, context) do
    with {:ok, binding} <- DomainContract.Context.fetch(context),
         true <- not is_nil(binding.caller),
         true <-
           owner == :context or
             binding.consumer["module"] ==
               if(is_atom(owner), do: Atom.to_string(owner), else: owner) do
      {:ok, binding.consumer, binding}
    else
      {:error, _} = error -> error
      _ -> {:error, {:invalid_contract, :caller_context}}
    end
  end

  def input(source, operation, value), do: validate(source, operation, :input, value)
  def output(source, operation, value), do: validate(source, operation, :output, value)

  def dependency(%{"format_version" => version}, _module) when version != 9,
    do: {:error, {:invalid_contract, :format_version}}

  def dependency(owner, module) when is_atom(owner) do
    if function_exported?(owner, :__contract_binding__, 0),
      do: declared_dependency(owner.__contract_binding__(), module),
      else: declared_dependency(Info.canonical(owner), module)
  end

  def dependency(consumer, module) do
    consumer = canonical(consumer)

    declared_dependency(consumer, module)
  end

  defp declared_dependency(%{"format_version" => version}, _module) when version != 9,
    do: {:error, {:invalid_contract, :format_version}}

  defp declared_dependency(consumer, module) do
    name = if is_atom(module), do: Atom.to_string(module), else: module

    case Enum.filter(consumer["consumes"] || [], &(&1["module"] == name)) do
      [reference] -> {:ok, reference}
      [] -> {:error, {:invalid_contract, :undeclared_dependency}}
      _ -> {:error, {:invalid_contract, :ambiguous_contract}}
    end
  end

  # A compiled local owner carries its requirements inline. Bound platform
  # consumers use schemas owned by the selected installation.
  defp definition(
         %{"module" => module, "operations" => _} = consumer,
         %{"module" => module} = reference
       ) do
    Map.get_lazy(Map.get(consumer, "schemas", %{}), reference["schema"], fn ->
      DomainContract.Schemas.definition(consumer)
    end)
  end

  defp definition(consumer, reference),
    do: DomainContract.Reference.definition(reference, Map.get(consumer, "schemas", %{}))

  def reference_input(reference, operation, value),
    do: input(DomainContract.Reference.definition(reference), operation, value)

  def reference_output(reference, operation, value),
    do: output(DomainContract.Reference.definition(reference), operation, value)

  def validate_type(type, value, entities \\ [], path \\ []),
    do:
      check(
        type |> DomainContract.Type.encode() |> Info.encode() |> Jason.decode!(),
        value,
        Map.new(entities, &{&1["name"], &1}),
        path
      )
      |> validation_result()

  # Captured compiler metadata is already canonical. Invocation must not rescan
  # build inputs or serialize the complete dependency graph for each value.
  defp canonical(%{"format_version" => 9, "module" => module} = contract) when is_binary(module),
    do: contract

  defp canonical(source), do: Info.canonical(source)

  defp validate(source, operation, direction, value) do
    contract = canonical(source)

    with {:ok, declaration} <- operation(contract, operation),
         do:
           value(declaration, direction, value, Map.new(contract["entities"], &{&1["name"], &1}))
           |> validation_result()
  end

  defp diagnostic_key({:unknown_field, key}) when is_binary(key) or is_atom(key),
    do: to_string(key)

  defp diagnostic_key({:unknown_field, key}), do: inspect(key, limit: 3, printable_limit: 80)
  defp diagnostic_key(key), do: to_string(key)

  defp validation_result({:invalid_value, path, _}) do
    invalid(
      Enum.map(path, fn
        {:unknown_field, _} -> :unknown_field
        key -> key
      end)
    )
  end

  defp validation_result(result), do: result

  defp operation(contract, name) do
    case Enum.find(contract["operations"], &(&1["name"] == to_string(name))) do
      nil -> {:error, {:invalid_contract, :invalid_operation}}
      declaration -> {:ok, declaration}
    end
  end

  defp value(declaration, direction, value, entities) do
    if direction == :output and declaration["optional_output"] and is_nil(value) do
      :ok
    else
      key = to_string(direction)
      type = declaration[key <> "_type"] || ["entity", declaration[key]]
      check(type, value, entities, [declaration["name"], direction])
    end
  end

  defp check(type, value, entities, path) do
    case check_value(type, value, entities, path) do
      {:error, {:invalid_contract, invalid_path}} -> {:invalid_value, invalid_path, type}
      result -> result
    end
  end

  defp check_value(["struct", name, fields], %{__struct__: module} = value, entities, path)
       when is_atom(module) do
    with true <- Atom.to_string(module) == name,
         :ok <- check(fields, Map.delete(value, :__struct__), entities, path),
         true <- calendar_valid?(value) do
      :ok
    else
      _ -> invalid(path)
    end
  end

  defp check_value("atom", value, _, _) when is_atom(value), do: :ok
  defp check_value(["nullable", _], nil, _, _), do: :ok

  defp check_value(["nullable", type], value, entities, path),
    do: check(type, value, entities, path)

  defp check_value(["map", mode, fields], value, entities, path) when is_map(value) do
    with {:ok, indexed} <- keys(value, mode),
         [] <- Map.keys(indexed) -- Map.keys(fields) do
      each(fields, fn {key, type} ->
        case Map.fetch(indexed, key) do
          {:ok, item} -> check(type, item, entities, path ++ [key])
          :error -> {:invalid_value, path ++ [key], type}
        end
      end)
    else
      [unknown | _] -> invalid(path ++ [unknown])
      :error -> invalid(path)
    end
  end

  defp check_value(["tuple", types], value, entities, path) when is_tuple(value) do
    if tuple_size(value) == length(types),
      do:
        each(Enum.zip(types, Tuple.to_list(value)), fn {type, item} ->
          check(type, item, entities, path)
        end),
      else: invalid(path)
  end

  defp check_value("null", nil, _entities, _path), do: :ok
  defp check_value("binary", value, _, _) when is_binary(value), do: :ok

  defp check_value("string", value, _, path) when is_binary(value),
    do: if(String.valid?(value), do: :ok, else: invalid(path))

  defp check_value("json", value, _, path), do: if(json?(value), do: :ok, else: invalid(path))
  defp check_value("integer", value, _, _) when is_integer(value), do: :ok
  defp check_value("float", value, _, _) when is_number(value), do: :ok
  defp check_value("boolean", value, _, _) when is_boolean(value), do: :ok

  defp check_value("json_scalar", value, _, _)
       when is_nil(value) or is_boolean(value) or is_number(value),
       do: :ok

  defp check_value("json_scalar", value, entities, path) when is_binary(value),
    do: check("string", value, entities, path)

  defp check_value(["enum", values], value, _, path) do
    encoded =
      if is_atom(value) and value not in [true, false, nil],
        do: ["atom", Atom.to_string(value)],
        else: value

    if Enum.any?(values, &(&1 === encoded)), do: :ok, else: invalid(path)
  end

  defp check_value(["union", types], value, entities, path) do
    if Enum.any?(types, &(check(&1, value, entities, path) == :ok)),
      do: :ok,
      else: invalid(path)
  end

  defp check_value(["variant", choices], value, entities, path) when is_map(value) do
    unknown = Map.keys(value) -- ["type", "data"]

    cond do
      unknown != [] ->
        invalid(path ++ [{:unknown_field, hd(unknown)}])

      not Map.has_key?(choices, value["type"]) ->
        invalid(path ++ ["type"])

      not Map.has_key?(value, "data") ->
        invalid(path ++ ["data"])

      true ->
        check(Map.fetch!(choices, value["type"]), value["data"], entities, path ++ ["data"])
    end
  end

  defp check_value("datetime", value, _, path) when is_binary(value) do
    if match?({:ok, _, _}, DateTime.from_iso8601(value)), do: :ok, else: invalid(path)
  end

  defp check_value(["list", type], values, entities, path) when is_list(values),
    do:
      each(Stream.with_index(values), fn {item, index} ->
        check(type, item, entities, path ++ [index])
      end)

  defp check_value(["dictionary", type], values, entities, path)
       when is_map(values) and not is_struct(values) do
    each(values, fn {key, value} ->
      if is_binary(key), do: check(type, value, entities, path ++ [key]), else: invalid(path)
    end)
  end

  defp check_value(["entity", name], value, entities, path) when is_map(value) do
    entity = Map.fetch!(entities, name)
    fields = entity["fields"]
    names = Enum.map(fields, & &1["name"])

    with {:ok, indexed} <- keys(value, entity["keys"]),
         [] <- Map.keys(indexed) -- names do
      each(fields, &field(&1, indexed, entities, path))
    else
      [key | _] -> invalid(path ++ [{:unknown_field, key}])
      :error -> invalid(path ++ [:unknown_field])
    end
  end

  defp check_value(_, _, _, path), do: invalid(path)

  defp field(field, value, entities, path) do
    key = field["name"]

    cond do
      field["optional"] and not Map.has_key?(value, key) -> :ok
      not Map.has_key?(value, key) -> {:invalid_value, path ++ [key], field["type"]}
      true -> check(field["type"], value[key], entities, path ++ [key])
    end
  end

  defp each(items, check),
    do:
      Enum.reduce_while(items, :ok, fn item, _ ->
        case check.(item) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)

  defp keys(value, _) when is_struct(value), do: :error

  defp keys(value, "atoms") do
    if Enum.all?(Map.keys(value), &is_atom/1),
      do: {:ok, Map.new(value, fn {key, v} -> {Atom.to_string(key), v} end)},
      else: :error
  end

  defp keys(value, "strings") do
    if Enum.all?(Map.keys(value), &is_binary/1), do: {:ok, value}, else: :error
  end

  defp calendar_valid?(%{__struct__: module} = value)
       when module in [Date, DateTime, NaiveDateTime, Time] do
    date = module == Time or Calendar.ISO.valid_date?(value.year, value.month, value.day)

    time =
      module == Date or
        Calendar.ISO.valid_time?(value.hour, value.minute, value.second, value.microsecond)

    date and time
  end

  defp calendar_valid?(_), do: true

  defp json?(value) when is_nil(value) or is_boolean(value) or is_number(value), do: true
  defp json?(value) when is_binary(value), do: String.valid?(value)
  defp json?(value) when is_list(value), do: Enum.all?(value, &json?/1)

  defp json?(value) when is_map(value) and not is_struct(value),
    do:
      Enum.all?(value, fn {key, item} -> is_binary(key) and String.valid?(key) and json?(item) end)

  defp json?(_), do: false

  defp invalid(path), do: {:error, {:invalid_contract, path}}
end

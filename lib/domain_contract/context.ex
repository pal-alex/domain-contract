defmodule DomainContract.Context do
  @moduledoc """
  An invocation binding supplied by a trusted runtime adapter.

  `consumer` is a declaration module or immutable canonical export. `caller` is the
  runtime's trusted identity. The installed public module owns execution.
  A platform context may embed this struct in its `:domain_contract` field.

  This binding is not an authentication mechanism. Never construct it from request
  parameters. Availability, authorization, transport, storage
  and durable execution remain responsibilities of the adapter.
  """
  @enforce_keys [:consumer, :caller]
  defstruct [:consumer, :caller, :compiled_owner, schemas: [], operations: %{}]

  @type t :: %__MODULE__{
          consumer: module() | map(),
          caller: term()
        }

  @key {__MODULE__, :binding}
  def current, do: Process.get(@key)

  @doc false
  def entry(consumer, implementation) do
    fn operation, input, context ->
      enter(consumer, context, fn owner_context ->
        implementation.(operation, input, owner_context)
      end)
    end
  end

  @doc false
  def enter(_consumer, nil, function), do: function.(nil)

  def enter(consumer, context, function) do
    with {:ok, previous} <- fetch(context) do
      binding =
        if previous.consumer["module"] == consumer["module"],
          do: previous,
          else: captured(consumer, previous.caller)

      context = owner_context(context, binding)
      bind(context, fn -> function.(context) end)
    end
  end

  defp owner_context(%__MODULE__{}, binding), do: binding

  defp owner_context(%{domain_contract: _} = context, binding),
    do: %{context | domain_contract: binding}

  def bind(context, function) when is_function(function, 0) do
    with {:ok, _binding} <- fetch(context) do
      previous = Process.get(@key)
      Process.put(@key, context)

      try do
        function.()
      after
        if is_nil(previous), do: Process.delete(@key), else: Process.put(@key, previous)
      end
    end
  end

  @doc false
  def fetch(%__MODULE__{consumer: %{"format_version" => version}}) when version != 9,
    do: {:error, {:invalid_contract, :format_version}}

  def fetch(%__MODULE__{} = context), do: {:ok, context}

  def fetch(%{domain_contract: %__MODULE__{} = context}), do: fetch(context)
  def fetch(_), do: {:error, {:invalid_contract, :context}}

  @doc "Captures a validated consumer without retaining schemas. The trusted installer owns their lifetime."
  def new(module, caller) when is_atom(module) and not is_nil(caller) do
    if Code.ensure_loaded?(module) and function_exported?(module, :__contract_routes__, 0) do
      operations =
        Map.new(module.__contract_routes__(), fn {_provider, {names, required, _compiled}} ->
          {required, names}
        end)

      captured(module.__contract_binding__(), caller, operations)
    else
      new(DomainContract.Info.canonical(module), caller)
    end
  end

  def new(consumer, caller) when not is_nil(caller) do
    consumer = DomainContract.Info.canonical(consumer)

    consumer =
      if Map.has_key?(consumer, "schema"),
        do: DomainContract.Schemas.expand(consumer),
        else: consumer

    case DomainContract.Artifact.validate(consumer) do
      :ok -> :ok
      {:error, reason} -> raise ArgumentError, "invalid consumer contract: #{inspect(reason)}"
    end

    captured(DomainContract.Info.binding(consumer), caller, operation_grants(consumer))
  end

  @doc "Creates a trusted boundary consumer for a selected entry, without deriving nested rights."
  def for_entry(reference, caller) do
    captured(
      %{
        "format_version" => 9,
        "module" => "Elixir.DomainContract.Context",
        "version" => 1,
        "consumes" => [Map.put(reference, "optional", false)]
      },
      caller
    )
  end

  @doc "Binds already checked compact requirements without rebuilding or retaining schemas."
  def captured(consumer, caller), do: captured(consumer, caller, operation_grants(consumer))

  @doc false
  def captured(consumer, caller, operations) when is_map(consumer) and not is_nil(caller) do
    %__MODULE__{
      consumer: consumer,
      caller: caller,
      operations: operations,
      schemas:
        ((consumer["consumes"] || []) ++ (consumer["subscriptions"] || []))
        |> Enum.map(& &1["schema"])
        |> Enum.uniq()
    }
  end

  @doc "Captures operation names from the original requirements of a checked installation."
  def operation_grants(%{"operations" => _} = owner) do
    schemas = DomainContract.Schemas.index([owner])

    Map.new(owner["consumes"] || [], fn ref ->
      schema = Map.fetch!(schemas, ref["schema"])
      {ref["schema"], Enum.map(schema["operations"], & &1["name"])}
    end)
  end

  def operation_grants(consumer) do
    for ref <- consumer["consumes"] || [],
        id = ref["schema"],
        {:ok, names} <- [DomainContract.SchemaStore.names(id, "operations")],
        into: %{},
        do: {id, names}
  end

  @doc false
  def allowed_operations(context, id) do
    case Map.fetch(Map.get(context, :operations, %{}), id) do
      {:ok, names} -> {:ok, names}
      :error -> DomainContract.SchemaStore.original_operations(id)
    end
  end
end

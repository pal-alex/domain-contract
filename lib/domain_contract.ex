defmodule DomainContract do
  @moduledoc """
  Public modules own one inline contract. Consumers name modules and retain their
  compiled requirements. Descriptions are review obligations, not semantic proofs.
  Calls use lexical ownership and a scoped trusted runtime binding when provided.
  """
  @live_view_available :code.where_is_file(~c"phoenix_live_view.app") != :non_existing

  use Boundary,
    top_level?: true,
    type: :strict,
    deps:
      [Spark, Jason, Mix] ++
        if(@live_view_available,
          do: [Phoenix.Component, Phoenix.LiveView],
          else: []
        ),
    exports: [
      Artifact,
      Architecture,
      Compatibility,
      Context,
      {Dsl, []},
      {Compiler, []},
      Fragment,
      Implementation,
      Info,
      InvocationError,
      Reference,
      Schemas,
      SchemaStore,
      Runtime,
      Source,
      Stub,
      UI,
      Upgrade,
      Owned,
      Domain,
      Entity,
      Field,
      Operation,
      DeclarationReference,
      UI.Message
    ]

  use Spark.Dsl, default_extensions: [extensions: [DomainContract.Dsl]]

  # Umbrella apps share a build directory but can resolve different optional dependencies.
  @doc false
  def __mix_recompile__? do
    @live_view_available != (:code.where_is_file(~c"phoenix_live_view.app") != :non_existing)
  end

  defmacro __using__(options) do
    {entry, options} = Keyword.pop(options, :entry)
    code = super(options)

    entry_module =
      case entry do
        {module, options} when is_list(options) -> module
        module -> module
      end

    dependency = if entry_module, do: quote(do: require(unquote(entry_module)))

    quote do
      unquote(dependency)
      DomainContract.Compiler.capture_boundary(__MODULE__)
      unquote(code)
      import DomainContract, only: [defc: 2]
      @domain_contract_entry unquote(entry)
      @domain_contract_spark_options @opts
      DomainContract.Compiler.isolate_callbacks(__MODULE__)
    end
  end

  @doc """
  Implements a declared operation as a public `call/3` clause.

  Use `defc get()`, `defc get(input)`, or `defc get(input, context)`.
  Omitted arguments are ignored. Patterns and guards work as in `def`.
  """
  defmacro defc(head, body) do
    quote do
      def unquote(contract_call_head(head)), unquote(body)
    end
  end

  defp contract_call_head({:when, meta, [head, guard]}) do
    {:when, meta, [contract_call_head(head), guard]}
  end

  defp contract_call_head({{:unquote, _, [name]}, meta, args}) when is_atom(name) do
    contract_call_head({name, meta, args})
  end

  defp contract_call_head({name, meta, args})
       when is_atom(name) and is_list(args) and length(args) <= 2 do
    if Enum.any?(args, &match?({:\\, _, _}, &1)) do
      raise ArgumentError, "defc arguments cannot have default values"
    end

    [input, context] = Enum.take(args ++ [quote(do: _), quote(do: _)], 2)
    {:call, meta, [Atom.to_string(name), input, context]}
  end

  defp contract_call_head(head) do
    raise ArgumentError,
          "expected defc name(), name(input), or name(input, context), got: #{Macro.to_string(head)}"
  end

  @impl true
  def handle_opts(_options) do
    quote do
      @behaviour DomainContract.Implementation
      require DomainContract
      require DomainContract.UI
      Module.register_attribute(__MODULE__, :domain_contract_definitions, accumulate: true)
      Module.register_attribute(__MODULE__, :domain_contract_calls, accumulate: true)
      @on_definition {DomainContract.Implementation, :on_definition}
      @before_compile DomainContract.Compiler
    end
  end

  @doc "Calls a declared public module using lexical ownership and the current context."
  defmacro call(target, operation, input) do
    owner = DomainContract.Owned.owner(__CALLER__)

    checked? =
      Module.has_attribute?(__CALLER__.module, :domain_contract_owner) or
        Module.has_attribute?(__CALLER__.module, :domain_contract_declared)

    edge = DomainContract.Owned.record(__CALLER__, target, :operations, operation, input)
    # Older entries pass the original lexical owner to their Runtime.
    caller =
      if checked? and edge == :recorded do
        quote do
          case context do
            %{domain_contract: %{compiled_owner: unquote(owner)}} -> {:compiled, unquote(owner)}
            _ -> unquote(owner)
          end
        end
      else
        owner
      end

    quote do
      context = DomainContract.Context.current()

      DomainContract.Runtime.invoke(
        unquote(caller),
        unquote(target),
        unquote(operation),
        unquote(input),
        context
      )
    end
  end

  @doc "Calls a declared operation and returns its successful value, raising on failure."
  defmacro call!(target, operation, input) do
    quote do
      case DomainContract.call(unquote(target), unquote(operation), unquote(input)) do
        {:ok, value} -> value
        {:error, reason} -> raise "domain operation failed: #{inspect(reason)}"
      end
    end
  end

  @doc "Explicit trusted-context form for runtimes with captured execution contexts."
  def invoke(context, target, operation, input) do
    DomainContract.Runtime.invoke(:context, target, operation, input, context)
  end

  @doc "Validates incoming input using the external caller’s selected contract."
  def invoke_external(context, target, operation, input) do
    case DomainContract.Runtime.dispatch(:context, target, operation, input, context) do
      {:failure, reason} -> {:error, reason}
      result -> result
    end
  end

  @doc "Binds a trusted context for this process and restores the previous binding, including on errors."
  def with_context(context, function), do: DomainContract.Context.bind(context, function)
end

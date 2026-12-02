defmodule DomainContract do
  @moduledoc """
  Public modules own one inline contract. Consumers name modules and retain their
  compiled requirements. Descriptions are review obligations, not semantic proofs.
  Calls use lexical ownership and a scoped trusted runtime binding when provided.
  """
  use Boundary,
    top_level?: true,
    type: :strict,
    deps:
      [Spark, Jason, Mix] ++
        if(Code.ensure_loaded?(Phoenix.LiveView),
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
    DomainContract.Owned.record(__CALLER__, target, :operations, operation)

    quote do
      DomainContract.Runtime.invoke(
        unquote(owner),
        unquote(target),
        unquote(operation),
        unquote(input),
        DomainContract.Context.current()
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

  @doc "Binds a trusted context for this process and restores the previous binding, including on errors."
  def with_context(context, function), do: DomainContract.Context.bind(context, function)
end

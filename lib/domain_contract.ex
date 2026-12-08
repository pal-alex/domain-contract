defmodule DomainContract do
  @moduledoc """
  Declares the public functions of a domain using literal function captures.

  An action forwards its arguments to the named implementation. The capture
  determines the public arity, including zero-argument actions.

  A same-name capture such as `action :balance, &balance/1` declares a local public
  implementation. A nested domain can use `boundary: :inherit` to keep its
  enclosing Boundary while checking every local public definition.

  Actions can be declared at module level or grouped in a `contract do` block.

      contract do
        action :parts, &Parts.select/1
      end

  Compile with Boundary and the `:domain_contract` Mix compiler after `:elixir`.
  Add `Mix.Tasks.Compile.DomainContract` to the application's compilation tracers to include
  calls executed in module bodies. This checks static calls to implementations
  in the same Mix application. Use `--warnings-as-errors` for Boundary.

  The default `strict: true` requires a contract for every production renderer and HEEx
  template. Set `domain_contract: [strict: false]` in an application's `mix.exs` during
  migration to compile ordinary Phoenix components alongside contracted components.
  Declared contracts, literal render captures and calls to their implementations remain checked.

  Set `domain_contract: [require_contracts: true, callbacks: [Application, GenServer]]` in a migrated Mix application
  to check every production module under `lib`. A callback-only module may export the callbacks
  of the behaviours explicitly listed for that application. A module that also owns domain actions can name that
  behaviour explicitly, for example `use DomainContract, callbacks: GenServer`.

  Declare local public macros alongside actions, for example `macro field/2`.
  Include every public arity introduced by default arguments.
  """

  use Boundary,
    exports: [
      Action,
      Component,
      Component.Live,
      Component.Html,
      Component.Model,
      Internal,
      LiveView
    ]

  defmacro __using__(options) do
    check_compiler!(__CALLER__)
    {callbacks, options} = Keyword.pop(options, :callbacks)
    {boundary, options} = Keyword.pop(options, :boundary)

    if boundary not in [nil, :inherit] or (boundary == :inherit and options != []),
      do: fail!(__CALLER__, "an inherited boundary takes no Boundary options")

    declaration = unless boundary == :inherit, do: quote(do: use(Boundary, unquote(options)))

    quote do
      unquote(declaration)
      import DomainContract, only: [action: 2, contract: 1]
      Module.register_attribute(__MODULE__, :domain_contract_declarations, persist: true)
      @domain_contract_declarations %{}
      @domain_contract_callback_behaviour unquote(callbacks)
      @domain_contract_macros []
      @after_compile DomainContract
    end
  end

  @doc "Groups action, macro and spec declarations in the calling domain."
  defmacro contract(do: {:__block__, meta, forms}),
    do: {:__block__, meta, Enum.map(forms, &declaration!(&1, __CALLER__))}

  defmacro contract(do: form), do: declaration!(form, __CALLER__)

  defp declaration!({:macro, meta, [{:/, _, [{name, _, context}, arity]}]}, env)
       when is_atom(name) and is_atom(context) and is_integer(arity) and arity in 0..254 do
    quote line: meta[:line] || env.line do
      DomainContract.register_macro!(__ENV__, {unquote(name), unquote(arity)})
    end
  end

  defp declaration!({:macro, meta, _}, env),
    do:
      fail!(%{env | line: meta[:line] || env.line}, "expected a local macro name/arity (0..254)")

  defp declaration!(form, _env), do: form

  @doc false
  def register_macro!(env, {name, arity} = signature) do
    macros = Module.get_attribute(env.module, :domain_contract_macros)

    if signature in macros,
      do: fail!(env, "duplicate macro #{inspect(env.module)}.#{name}/#{arity}")

    Module.put_attribute(env.module, :domain_contract_macros, [signature | macros])
  end

  @doc false
  def check_compiler!(env) do
    Module.put_attribute(env.module, :external_resource, Mix.Project.project_file())
    compilers = Mix.Project.config()[:compilers] || []

    unless :boundary in compilers and
             :domain_contract in Enum.drop_while(compilers, &(&1 != :elixir)) do
      fail!(env, "enable :boundary and put :domain_contract after :elixir in the Mix compilers")
    end
  end

  # An implementation already owned by the domain needs no forwarding function.
  defmacro action(name, {:&, _, [{:/, _, [{name, _, context}, arity]}]})
           when is_atom(name) and is_atom(context) and is_integer(arity) and arity in 0..255 do
    quote do
      DomainContract.register!(__ENV__, unquote(name), {nil, unquote(name), unquote(arity)})
    end
  end

  defmacro action(name, capture) when is_atom(name) do
    {target, check} = target!(capture, :any, __CALLER__)

    quote do
      unquote(check)
      DomainContract.register!(__ENV__, unquote(name), unquote(Macro.escape(target)))
      unquote(forward(name, target))
    end
  end

  @doc false
  def forward(name, {_, _, arity} = target) do
    args = Macro.generate_arguments(arity, __MODULE__)
    call = call(target, args)

    quote do
      def unquote(name)(unquote_splicing(args)), do: unquote(call)
    end
  end

  @doc false
  def call({nil, name, _arity}, args), do: {name, [], args}

  def call({module, name, _arity}, args),
    do: declared(quote(do: unquote(module).unquote(name)(unquote_splicing(args))))

  # Mark only references emitted from a validated declaration. The compiler can
  # still distinguish a handwritten call in the very same function.
  @doc false
  def declared({form, meta, args}),
    do: {form, Keyword.put(meta, :domain_contract_ref, true), args}

  @doc false
  def target!({:&, _, [{:/, _, [{{:., _, [module, fun]}, _, []}, arity]}]}, expected, env)
      when is_atom(fun) and is_integer(arity) and arity in 0..255 and expected in [:any, arity] do
    mod = Macro.expand(module, env)
    unless is_atom(mod), do: fail!(env, "expected a named module in &Module.function/#{arity}")

    check =
      quote do
        require unquote(mod)
        DomainContract.check_export!(__ENV__, unquote(mod), unquote(fun), unquote(arity))
      end

    {{mod, fun, arity}, check}
  end

  def target!(_, :any, env), do: fail!(env, "expected a literal &Module.function/arity")

  def target!(_, arity, env), do: fail!(env, "expected a literal &Module.function/#{arity}")

  @doc false
  def check_export!(env, module, name, arity) do
    unless function_exported?(module, name, arity),
      do: fail!(env, "undefined action target #{inspect(module)}.#{name}/#{arity}")
  end

  @doc false
  def register!(env, name, {_, _, arity} = target) do
    signature = {name, arity}
    actions = Module.get_attribute(env.module, :domain_contract_declarations)

    if Map.has_key?(actions, signature) or
         (elem(target, 0) != nil and Module.defines?(env.module, signature)),
       do: fail!(env, "duplicate action #{inspect(env.module)}.#{name}/#{arity}")

    Module.put_attribute(
      env.module,
      :domain_contract_declarations,
      Map.put(actions, signature, target)
    )
  end

  @doc false
  def __after_compile__(env, _bytecode) do
    declared = declared_functions!(env)
    macros = Module.get_attribute(env.module, :domain_contract_macros)

    for {name, arity} = signature <- macros,
        not Module.defines?(env.module, signature, :defmacro) do
      fail!(env, "missing local public macro #{inspect(env.module)}.#{name}/#{arity}")
    end

    behaviour = Module.get_attribute(env.module, :domain_contract_callback_behaviour)

    callbacks =
      if behaviour do
        unless behaviour in Module.get_attribute(env.module, :behaviour, []) do
          fail!(env, "expected #{inspect(env.module)} to implement #{inspect(behaviour)}")
        end

        for signature <- Module.definitions_in(env.module, :def),
            {:v1, :def, meta, _} = Module.get_definition(env.module, signature),
            callback?(signature, meta, [behaviour]),
            do: signature
      else
        []
      end

    check_public!(env, declared ++ callbacks, macros)
  end

  @doc false
  def declared_functions!(env) do
    declarations = Module.get_attribute(env.module, :domain_contract_declarations)

    for {signature = {name, arity}, {nil, _, _}} <- declarations,
        not Module.defines?(env.module, signature, :def) do
      fail!(env, "missing local action #{inspect(env.module)}.#{name}/#{arity}")
    end

    Map.keys(declarations)
  end

  @doc false
  def callback?(signature, meta, behaviours) do
    Enum.any?(behaviours, fn behaviour ->
      # Frameworks also generate entry points such as GenServer.child_spec/1.
      meta[:context] == behaviour or signature in behaviour.behaviour_info(:callbacks)
    end)
  end

  @doc false
  def check_public!(env, allowed, macros \\ []) do
    for {kind, signatures} <- [{:def, allowed}, {:defmacro, macros}],
        {name, arity} = definition <- Module.definitions_in(env.module, kind) -- signatures do
      {:v1, _, meta, _} = Module.get_definition(env.module, definition)

      unless reflection?(name, meta) do
        mfa = Exception.format_mfa(env.module, name, arity)

        message =
          case kind do
            :def -> "declare #{mfa} with action/2"
            :defmacro -> "undeclared public macro #{mfa}"
          end

        fail!(%{env | line: meta[:line] || env.line}, message)
      end
    end
  end

  @doc false
  def reflection?(name, meta) do
    text = Atom.to_string(name)

    not is_nil(meta[:context]) and String.starts_with?(text, "__") and
      String.ends_with?(text, "__")
  end

  defp fail!(env, message),
    do: raise(CompileError, file: env.file, line: env.line, description: message)
end

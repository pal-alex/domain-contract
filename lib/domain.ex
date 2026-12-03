defmodule Domain do
  @moduledoc """
  Declares the public functions of a domain using literal function captures.

  An async starter receives `(input, context, %{operation: name, on_success: callback})`.
  It may pass the callback straight to a local task. A durable adapter can store
  the operation name and resolve the current callback with `fetch_on_success/2`.
  Keep that name stable while requests are outstanding.
  The adapter owns storage, delivery and the state used to apply the result.

  Compile with Boundary and the `:domain_contract` Mix compiler after `:elixir`.
  Add `Mix.Tasks.Compile.DomainContract` to the application's compilation tracers to include
  calls executed in module bodies. This checks static calls to implementations
  in the same Mix application. Use `--warnings-as-errors` for Boundary.
  """

  use Boundary, exports: [Action, Component, Component.Live, Component.Html, Component.Model]

  defmacro __using__(options) do
    check_compiler!(__CALLER__)

    quote do
      use Boundary, unquote(options)
      import Domain, only: [action: 2, async_action: 2]
      Module.register_attribute(__MODULE__, :domain_actions, persist: true)
      @domain_actions %{}
      @after_compile Domain
    end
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

  defmacro action(name, capture) when is_atom(name) do
    {target, check} = target!(capture, 2, __CALLER__)

    quote do
      unquote(check)
      Domain.register!(__ENV__, unquote(name), unquote(Macro.escape(target)), nil)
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

  defmacro async_action(name, options) when is_atom(name) do
    unless Keyword.keyword?(options) and Enum.sort(Keyword.keys(options)) == [:on_success, :start] do
      fail!(
        __CALLER__,
        "async_action requires start: &Module.function/3 and on_success: &Module.function/2"
      )
    end

    {start, check_start} = target!(options[:start], 3, __CALLER__)
    {success, check_success} = target!(options[:on_success], 2, __CALLER__)
    {module, function, 3} = start

    call =
      quote do
        unquote(module).unquote(function)(input, context, %{
          operation: unquote(Atom.to_string(name)),
          on_success: unquote(capture(success))
        })
      end

    quote do
      unquote(check_start)
      unquote(check_success)

      Domain.register!(
        __ENV__,
        unquote(name),
        unquote(Macro.escape(start)),
        unquote(Macro.escape(success))
      )

      def unquote(name)(input, context), do: unquote(declared(call))
    end
  end

  @doc "Fetches the declared callback for a saved operation name. Unknown names return :error."
  defmacro fetch_on_success(domain, operation) do
    module = Macro.expand(domain, __CALLER__)
    Code.ensure_compiled!(module)
    attrs = Macro.compile_apply(module, :__info__, [:attributes], __CALLER__)

    case Keyword.fetch(attrs, :domain_actions) do
      {:ok, [actions]} ->
        entries =
          for {{name, 2}, {_, {_, _, 2} = success}} <- actions,
              do: {Atom.to_string(name), capture(success)}

        if entries == [] do
          quote do
            _ = unquote(operation)
            :error
          end
        else
          quote do: Map.fetch(unquote({:%{}, [], entries}), unquote(operation))
        end

      :error ->
        fail!(__CALLER__, "#{inspect(module)} must use Domain")
    end
  end

  defp capture({module, function, arity}) do
    reference = declared(quote do: unquote(module).unquote(function)())
    declared(quote do: &(unquote(reference) / unquote(arity)))
  end

  # Mark only references emitted from a validated declaration. The compiler can
  # still distinguish a handwritten call in the very same function.
  @doc false
  def declared({form, meta, args}), do: {form, Keyword.put(meta, :domain_action_ref, true), args}

  @doc false
  def named_target!({:&, _, [{:/, _, [{name, _, context}, arity]}]}, expected, env)
      when is_atom(name) and is_atom(context) and is_integer(arity) and arity in 0..255 do
    unless expected in [:any, arity], do: fail!(env, "expected a local function/#{expected}")
    {{nil, name, arity}, nil}
  end

  def named_target!(capture, arity, env), do: target!(capture, arity, env)

  @doc false
  def target!({:&, _, [{:/, _, [{{:., _, [module, fun]}, _, []}, arity]}]}, expected, env)
      when is_atom(fun) and is_integer(arity) and arity in 0..255 and expected in [:any, arity] do
    mod = Macro.expand(module, env)
    unless is_atom(mod), do: fail!(env, "expected a named module in &Module.function/#{arity}")

    check =
      quote do
        require unquote(mod)
        Domain.check_export!(__ENV__, unquote(mod), unquote(fun), unquote(arity))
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
  def register!(env, name, target, on_success) do
    if Module.defines?(env.module, {name, 2}),
      do: fail!(env, "duplicate action #{inspect(env.module)}.#{name}/2")

    actions = Module.get_attribute(env.module, :domain_actions)

    Module.put_attribute(
      env.module,
      :domain_actions,
      Map.put(actions, {name, 2}, {target, on_success})
    )
  end

  @doc false
  def __after_compile__(env, _bytecode) do
    declared = env.module |> Module.get_attribute(:domain_actions) |> Map.keys()
    check_public!(env, declared)
  end

  @doc false
  def check_public!(env, allowed) do
    extra = Module.definitions_in(env.module, :def) -- allowed

    for {name, arity} = definition <- extra ++ Module.definitions_in(env.module, :defmacro) do
      {:v1, _, meta, _} = Module.get_definition(env.module, definition)

      fail!(
        %{env | line: meta[:line] || env.line},
        "declare #{inspect(env.module)}.#{name}/#{arity} with action/2"
      )
    end
  end

  defp fail!(env, message),
    do: raise(CompileError, file: env.file, line: env.line, description: message)
end

defmodule Domain.Component do
  @moduledoc "Common model and transition declarations for Domain.Component.Live and Domain.Component.Html."

  alias Domain.Component.Event

  @callbacks [mount: 1, update: 2, update_many: 1, handle_event: 3, handle_async: 3, on_mount: 4]
  @private_adapter [
    transition: 2,
    domain_event: 3,
    domain_derive: 2,
    domain_render: 1,
    hook_model: 1,
    derive_model: 2,
    commit_model: 3,
    validate_transition!: 2
  ]
  @phoenix_exports [__live__: 0, __components__: 0, __phoenix_component_verify__: 1]
  @reserved @callbacks ++ @phoenix_exports ++ [render: 1, live: 1, html: 1]

  @doc false
  def prepare(env, type) do
    Domain.check_compiler!(env)
    Module.register_attribute(env.module, :domain_component, persist: true)
    Module.put_attribute(env.module, :domain_component, type)

    quote do
      Domain.Component.check_existing!(__ENV__)
      @before_compile {Domain.Component, :__phoenix_codegen__}
    end
  end

  @doc false
  def check_existing!(env) do
    Domain.check_public!(env, [])

    for {name, arity} = signature <- @private_adapter ++ @callbacks,
        Module.defines?(env.module, signature),
        do: fail!(env, "declare transitions instead of #{name}/#{arity}")
  end

  @doc false
  def declarations do
    quote do
      @on_definition {Domain.Component, :check_definition!}
      Module.register_attribute(__MODULE__, :domain_transitions, accumulate: true, persist: true)
      @before_compile Domain.Component
      @after_compile Domain.Component
    end
  end

  # Phoenix emits its HEEx metadata and attr wrappers after the author's module body.
  @doc false
  defmacro __phoenix_codegen__(_env), do: quote(do: @domain_phoenix_codegen(true))

  @doc false
  def check_definition!(env, kind, name, args, _guards, _body) do
    signature = {name, length(args)}

    unless Module.get_attribute(env.module, :domain_generating_adapter) do
      cond do
        signature in @callbacks or signature in @private_adapter ->
          fail!(env, "declare transitions instead of #{name}/#{length(args)}")

        kind == :def and signature == {:render, 1} ->
          fail!(env, "declare render &template/1 in contract")

        kind not in [:def, :defmacro] ->
          :ok

        kind == :def and signature in (@phoenix_exports ++ [live: 1, html: 1]) and
            Module.get_attribute(env.module, :domain_phoenix_codegen) ->
          :ok

        true ->
          fail!(
            env,
            "declare #{Exception.format_mfa(env.module, name, length(args))} with action/2"
          )
      end
    end
  end

  @doc false
  def define(contract, adapter, env) do
    exports = public_api(contract.declarations)
    if Enum.uniq(exports) != exports, do: fail!(env, "conflicting action and command")

    for {name, arity} = signature <- exports,
        signature in @reserved or signature in @private_adapter,
        do: fail!(env, "public declaration conflicts with #{name}/#{arity}")

    quote do
      if Module.has_attribute?(__MODULE__, :domain_private_targets),
        do:
          raise(CompileError,
            file: __ENV__.file,
            line: __ENV__.line,
            description: "declare contract once"
          )

      @domain_private_targets unquote(contract.private_targets)
      for declaration <- unquote(Macro.escape(contract.declarations)) do
        Module.put_attribute(__MODULE__, :domain_transitions, declaration)
      end

      unquote_splicing(contract.checks)
      @domain_generating_adapter true
      unquote_splicing(Domain.Component.Model.builders(contract.fields))
      unquote_splicing(contract.actions)
      unquote(Event.decoder(contract.events))
      unquote(adapter)

      if unquote(contract.events != [] or contract.commands != []) do
        defp validate_transition!(previous, next) do
          if not is_map(next) or
               Map.drop(next, unquote(contract.locals)) !==
                 Map.drop(previous, unquote(contract.locals)) or
               map_size(next) != map_size(previous) do
            raise ArgumentError, "transition must preserve the model shape and read-only attrs"
          end
        end
      end

      Module.delete_attribute(__MODULE__, :domain_generating_adapter)
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    private_targets =
      Module.get_attribute(env.module, :domain_private_targets) ||
        fail!(env, "declare contract do ... end")

    for {name, arity} = signature <- private_targets,
        signature in @private_adapter or not Module.defines?(env.module, signature, :defp),
        do: fail!(env, "expected defp #{name}/#{arity} for the local contract implementation")

    quote(do: :ok)
  end

  @doc false
  def __after_compile__(env, _bytecode) do
    declarations = Module.get_attribute(env.module, :domain_transitions)
    Domain.check_public!(env, @reserved ++ public_api(declarations))
  end

  defp public_api(declarations) do
    for {kind, name, {_, _, arity}} <- declarations,
        kind in [:action, :command],
        do: {name, arity}
  end

  defp fail!(env, message),
    do: raise(CompileError, file: env.file, line: env.line, description: message)
end

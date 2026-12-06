defmodule DomainContract.Component do
  @moduledoc "Shared contract and callback checks for pages and components."

  alias DomainContract.Component.Model

  @callbacks [mount: 1, update: 2, update_many: 1, handle_event: 3, handle_async: 3, on_mount: 4]
  @page_callbacks [
    mount: 3,
    handle_info: 2,
    handle_params: 3,
    handle_call: 3,
    handle_cast: 2,
    terminate: 2
  ]
  @private_adapter [
    domain_contract_finish: 3,
    domain_contract_validate: 2,
    domain_contract_notification: 3,
    domain_contract_defaults: 1,
    __domain_contract_transition__: 2,
    __domain_contract_upload__: 3,
    domain_contract_derive: 2,
    domain_contract_render: 1,
    derive_model: 2
  ]
  @phoenix_exports [
    __live__: 0,
    __components__: 0,
    __phoenix_component_verify__: 1,
    __phoenix_verify_routes__: 1
  ]
  @phoenix_generated @phoenix_exports ++ [live: 1, html: 1]
  @reserved @callbacks ++ @phoenix_generated ++ [render: 1]

  @doc false
  def prepare(env, type) do
    DomainContract.check_compiler!(env)
    Module.register_attribute(env.module, :domain_contract_component, persist: true)
    Module.put_attribute(env.module, :domain_contract_component, type)

    quote do
      DomainContract.Component.check_existing!(__ENV__)
      @before_compile {DomainContract.Component, :__phoenix_codegen__}
    end
  end

  @doc false
  def check_existing!(env) do
    DomainContract.check_public!(env, [])

    for {name, arity} = signature <- @private_adapter ++ @callbacks ++ page_callbacks(env),
        Module.defines?(env.module, signature),
        do: fail!(env, "declare transitions instead of #{name}/#{arity}")
  end

  @doc false
  def declarations do
    quote do
      @on_definition {DomainContract.Component, :check_definition!}
      Module.register_attribute(__MODULE__, :domain_contract_transitions,
        accumulate: true,
        persist: true
      )

      @before_compile DomainContract.Component
      @after_compile DomainContract.Component
    end
  end

  @doc false
  def target!({:&, _, [{:/, _, [{name, _, context}, arity]}]}, expected, env)
      when is_atom(name) and is_atom(context) and is_integer(arity) and arity in 0..255 do
    unless expected in [:any, arity], do: fail!(env, "expected a local function/#{expected}")
    {{nil, name, arity}, nil}
  end

  def target!(capture, arity, env), do: DomainContract.target!(capture, arity, env)

  # Phoenix emits its HEEx metadata and attr wrappers after the author's module body.
  @doc false
  defmacro __phoenix_codegen__(_env), do: quote(do: @domain_contract_phoenix_codegen(true))

  @doc false
  def check_definition!(env, kind, name, args, _guards, _body) do
    unless Module.get_attribute(env.module, :domain_contract_generating_adapter) == true or
             generated_definition?(env, name, length(args)),
           do: check_user_definition!(env, kind, {name, length(args)})
  end

  defp generated_definition?(env, name, arity) do
    case Module.get_definition(env.module, {name, arity}) do
      {:v1, :def, meta, clauses} ->
        codegen? = Module.get_attribute(env.module, :domain_contract_phoenix_codegen) == true

        DomainContract.reflection?(name, meta) or
          (codegen? and {name, arity} == {:render, 1} and
             Map.has_key?(Module.get_attribute(env.module, :__components__) || %{}, :render)) or
          (codegen? and meta[:context] not in [nil, env.module] and
             {name, arity} in (@callbacks ++ [render: 1, live: 1, html: 1]) and
             Enum.any?(clauses, fn {_, _, _, body} ->
               Enum.any?(Macro.prewalker(body), &match?({:super, _, _}, &1))
             end))

      _ ->
        false
    end
  end

  defp check_user_definition!(env, kind, {name, arity} = signature) do
    cond do
      signature in (@callbacks ++ @private_adapter ++ page_callbacks(env)) ->
        fail!(env, "declare transitions instead of #{name}/#{arity}")

      kind == :def and signature == {:render, 1} ->
        fail!(env, "declare render &template/1 in contract")

      kind not in [:def, :defmacro] ->
        :ok

      phoenix_definition?(env, kind, signature) ->
        :ok

      true ->
        fail!(env, "declare #{Exception.format_mfa(env.module, name, arity)} with action/2")
    end
  end

  defp phoenix_definition?(env, :def, signature) when signature in @phoenix_generated,
    do: Module.get_attribute(env.module, :domain_contract_phoenix_codegen)

  defp phoenix_definition?(_env, _kind, _signature), do: false

  @doc false
  def define(contract, adapter, env) do
    check_exports!(contract.declarations, env)

    quote do
      if Module.has_attribute?(__MODULE__, :domain_contract_private_targets),
        do:
          raise(CompileError,
            file: __ENV__.file,
            line: __ENV__.line,
            description: "declare contract once"
          )

      @domain_contract_private_targets unquote(contract.private_targets)
      for declaration <- unquote(Macro.escape(contract.declarations)) do
        Module.put_attribute(__MODULE__, :domain_contract_transitions, declaration)
      end

      unquote_splicing(contract.checks)
      @domain_contract_generating_adapter true
      unquote_splicing(Model.builders(contract.fields))
      unquote_splicing(contract.actions)

      unquote(adapter)

      Module.delete_attribute(__MODULE__, :domain_contract_generating_adapter)
    end
  end

  defp check_exports!(declarations, env) do
    for {name, arity} = signature <- public_api(declarations),
        signature in (@reserved ++ @private_adapter ++ page_callbacks(env)),
        do: fail!(env, "public declaration conflicts with #{name}/#{arity}")
  end

  @doc false
  defmacro __before_compile__(env) do
    DomainContract.Component.Html.check_attachments!(
      env,
      Module.get_attribute(env.module, :domain_contract_transitions)
    )

    private_targets =
      Module.get_attribute(env.module, :domain_contract_private_targets) ||
        fail!(env, "declare contract do ... end")

    for {name, arity} = signature <- private_targets,
        signature in @private_adapter or not Module.defines?(env.module, signature, :defp),
        do: fail!(env, "expected defp #{name}/#{arity} for the local contract implementation")

    quote(do: :ok)
  end

  @doc false
  def __after_compile__(env, _bytecode) do
    declarations = Module.get_attribute(env.module, :domain_contract_transitions)

    DomainContract.check_public!(
      env,
      @reserved ++ page_callbacks(env) ++ public_api(declarations)
    )
  end

  defp page_callbacks(env) do
    if Module.get_attribute(env.module, :domain_contract_component) == :live_view,
      do: @page_callbacks,
      else: []
  end

  defp public_api(declarations) do
    for {:action, name, {_, _, arity}} <- declarations, do: {name, arity}
  end

  defp fail!(env, message),
    do: raise(CompileError, file: env.file, line: env.line, description: message)
end

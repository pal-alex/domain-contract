defmodule DomainContract.Component.Contract do
  @moduledoc false

  alias DomainContract.Component.Model

  # Live identity and socket fields come from Phoenix. HTML inputs are ordinary attrs.
  @reserved_fields [
    :id,
    :module,
    :myself,
    :socket,
    :flash,
    :uploads,
    :streams,
    :__changed__,
    :__given__,
    :__slot__
  ]

  def parse!(block, env, kind) when kind in [:html, :live] do
    parse!(block, env, &operation!(&1, kind, env), [])
  end

  def parse!(block, env, parse_operation, reserved_fields) do
    {slots, forms} = Enum.split_with(forms(block), &match?({:slot, _, _}, &1))

    slot_names = Enum.map(slots, &slot_name!(&1, env))
    {model, forms} = take_one!(forms, :model, env)

    reserved =
      if Module.get_attribute(env.module, :domain_contract_component) == :html,
        do: [:__changed__, :__given__, :__slot__],
        else: @reserved_fields

    fields =
      model_fields!(
        model,
        env,
        [:inner_block | reserved] ++ reserved_fields ++ slot_names
      )

    {render, forms} = take_one!(forms, :render, env)
    {renderer, render_check} = render_target!(render, env)

    {streams, forms} = Enum.split_with(forms, &match?({:stream, _, [_]}, &1))

    streams =
      for {:stream, _, [name]} <- streams do
        unless is_atom(name) and
                 Module.get_attribute(env.module, :domain_contract_component) == :live_view,
               do: fail!(env, "expected a named LiveView stream")

        name
      end

    if length(streams) != length(Enum.uniq(streams)), do: fail!(env, "duplicate stream")
    operations = Enum.map(forms, parse_operation)
    entries = [{{:render, :render, renderer}, render_check} | operations]
    {declarations, checks} = Enum.unzip(entries)

    signatures = Enum.map(declarations, &signature/1)
    if Enum.uniq(signatures) != signatures, do: fail!(env, "duplicate transition")

    builders = for %{kind: :derived} = field <- fields, do: field
    targets = Enum.map(declarations, &elem(&1, 2)) ++ Enum.map(builders, & &1.target)

    %{
      fields: fields,
      streams: streams,
      slots: slots,
      slot_names: slot_names,
      render: renderer,
      declarations: declarations,
      checks: checks ++ Enum.map(builders, & &1.check),
      locals: for(%{kind: :local, name: name} <- fields, do: name),
      private_targets: for({nil, name, arity} <- targets, do: {name, arity}),
      actions:
        for({:action, name, target} <- declarations, do: DomainContract.forward(name, target))
    }
  end

  defp forms({:__block__, _, forms}), do: forms
  defp forms(nil), do: []
  defp forms(form), do: [form]

  defp slot_name!({:slot, meta, [name | _]}, env) when is_atom(name) do
    Model.validate_name!(name, at(env, meta))
    if name in @reserved_fields, do: fail!(env, "slot #{inspect(name)} is reserved")
    name
  end

  defp slot_name!(_, env), do: fail!(env, "expected a named Phoenix slot")

  defp model_fields!({:model, meta, [[do: attrs]]}, env, reserved),
    do: Model.fields!(attrs, at(env, meta), reserved)

  defp model_fields!(_, env, _), do: fail!(env, "expected model do ... end")

  defp render_target!({:render, meta, [capture]}, env),
    do: DomainContract.Component.target!(capture, 1, at(env, meta))

  defp render_target!(_, env),
    do: fail!(env, "expected render &template/1 or render &View.template/1")

  defp signature({kind, name, _target}) when kind in [:event, :info], do: {kind, name}
  defp signature({kind, name, {_, _, arity}}), do: {kind, name, arity}

  defp take_one!(forms, name, env) do
    case Enum.split_with(forms, &match?({^name, _, _}, &1)) do
      {[form], rest} -> {form, rest}
      _ -> fail!(env, "declare exactly one #{name} in contract")
    end
  end

  defp operation!({:mount, meta, [capture]}, :live, env),
    do: DomainContract.Component.Socket.target!(:mount, :mount, capture, 1, at(env, meta))

  defp operation!({:update, meta, [capture]}, :live, env),
    do: DomainContract.Component.Socket.target!(:update, :update, capture, 2, at(env, meta))

  defp operation!({:notification, meta, [name, capture]}, :live, env)
       when is_atom(name) or is_binary(name) do
    wire = if is_atom(name), do: Atom.to_string(name), else: name
    DomainContract.Component.Socket.target!(:notification, wire, capture, 2, at(env, meta))
  end

  defp operation!({kind, meta, [_, _]} = form, _, env) when kind in [:event, :async],
    do: DomainContract.Component.Socket.route!(form, at(env, meta))

  defp operation!({:upload, meta, [name, capture]}, :live, env) when is_atom(name),
    do: DomainContract.Component.Socket.target!(:upload, name, capture, 3, at(env, meta))

  defp operation!({:action, meta, [name, capture]}, _, env) when is_atom(name),
    do: DomainContract.Component.Socket.target!(:action, name, capture, :any, at(env, meta))

  defp operation!(form, _, env),
    do: fail!(env, "invalid contract declaration: #{Macro.to_string(form)}")

  defp at(env, meta), do: %{env | line: meta[:line] || env.line}

  defp fail!(env, message),
    do: raise(CompileError, file: env.file, line: env.line, description: message)
end

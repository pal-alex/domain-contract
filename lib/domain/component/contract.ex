defmodule Domain.Component.Contract do
  @moduledoc false

  alias Domain.Component.{Event, Model}

  def parse!(block, env, allowed_operations, reserved_fields \\ []) do
    forms =
      case block do
        {:__block__, _, forms} -> forms
        nil -> []
        form -> [form]
      end

    {model, forms} = take_one!(forms, :model, env)

    fields =
      case model do
        {:model, meta, [[do: attrs]]} -> Model.fields!(attrs, at(env, meta), reserved_fields)
        _ -> fail!(env, "expected model do ... end")
      end

    {render, forms} = take_one!(forms, :render, env)

    {renderer, render_check} =
      case render do
        {:render, meta, [capture]} -> Domain.named_target!(capture, 1, at(env, meta))
        _ -> fail!(env, "expected render &template/1 or render &View.template/1")
      end

    operations = Enum.map(forms, &operation!(&1, allowed_operations, env))
    entries = [{{:render, :render, renderer}, render_check} | operations]
    {declarations, checks} = Enum.unzip(entries)
    signatures = for {kind, name, {_, _, arity}} <- declarations, do: {kind, name, arity}
    if Enum.uniq(signatures) != signatures, do: fail!(env, "duplicate transition")

    builders = for %{kind: :derived} = field <- fields, do: field
    targets = Enum.map(declarations, &elem(&1, 2)) ++ Enum.map(builders, & &1.target)

    %{
      fields: fields,
      render: renderer,
      declarations: declarations,
      checks: checks ++ Enum.map(builders, & &1.check),
      locals: for(%{kind: :local, name: name} <- fields, do: name),
      private_targets: for({nil, name, arity} <- targets, do: {name, arity}),
      events:
        for({:event, name, target} <- declarations, do: {Event.route!(name, target, env), target}),
      commands: for({:command, name, target} <- declarations, do: {name, target}),
      actions: for({:action, name, target} <- declarations, do: Domain.forward(name, target))
    }
  end

  defp take_one!(forms, name, env) do
    case Enum.split_with(forms, &match?({^name, _, _}, &1)) do
      {[form], rest} -> {form, rest}
      _ -> fail!(env, "declare exactly one #{name} in contract")
    end
  end

  defp operation!({kind, meta, [name, capture]}, operations, env)
       when is_atom(kind) and is_atom(name) do
    env = at(env, meta)

    arity =
      Keyword.get(operations, kind) || fail!(env, "unsupported contract declaration #{kind}")

    {target, check} = Domain.named_target!(capture, arity, env)
    {{kind, name, target}, check}
  end

  defp operation!(form, _, env),
    do: fail!(env, "invalid contract declaration: #{Macro.to_string(form)}")

  defp at(env, meta), do: %{env | line: meta[:line] || env.line}

  defp fail!(env, message),
    do: raise(CompileError, file: env.file, line: env.line, description: message)
end

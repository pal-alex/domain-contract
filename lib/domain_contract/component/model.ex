defmodule DomainContract.Component.Model do
  @moduledoc false

  def fields!(block, env, reserved \\ []) do
    fields = Enum.map(block_forms(block), &field!(&1, env))
    names = Enum.map(fields, & &1.name)
    base = for field <- fields, field.kind != :derived, do: field.name

    if Enum.uniq(names) != names, do: fail!(env, "model attrs must be unique")
    for name <- names, name in reserved, do: fail!(env, "model attr #{inspect(name)} is reserved")

    for field <- fields,
        name <- field.from,
        name not in base,
        do: fail!(env, "#{field.name} depends on unknown or derived attr #{inspect(name)}")

    fields
  end

  def validate_name!(name, env) do
    unless Regex.match?(~r/^[a-z_][a-zA-Z0-9_]*[!?]?$/, Atom.to_string(name)),
      do: fail!(env, "expected a field name, got #{inspect(name)}")
  end

  def phoenix_attr(field) do
    options = if field.kind == :prop, do: field.options, else: [default: field.default]
    quote(do: attr(unquote(field.name), unquote(field.type), unquote(options)))
  end

  def wrapper(name, template, env) do
    definition =
      Code.string_to_quoted!("def #{name}(%{} = assigns), do: ~H|#{template}|",
        line: env.line,
        file: env.file
      )

    quote do
      @spec unquote(name)(map()) :: Phoenix.LiveView.Rendered.t()
      unquote(definition)
    end
  end

  # Both HEEx and transitions call the same checked builder for each derived field.
  def builders(fields) do
    for %{kind: :derived, name: name, target: {_, _, arity} = target} <- fields do
      args = Macro.generate_arguments(arity, __MODULE__)

      quote do
        defp domain_contract_derive(unquote(name), unquote(args)),
          do: unquote(DomainContract.call(target, args))
      end
    end
  end

  @doc false
  def derive(fields) do
    builders =
      for field <- fields, field.kind == :derived do
        keys = field.from
        args = Enum.map(keys, fn key -> quote(do: Map.fetch!(base, unquote(key))) end)

        quote do
          model =
            if is_nil(previous) or
                 Enum.any?(unquote(keys), &(Map.fetch!(previous, &1) !== Map.fetch!(base, &1))) do
              Map.put(
                model,
                unquote(field.name),
                domain_contract_derive(unquote(field.name), [unquote_splicing(args)])
              )
            else
              Map.put(model, unquote(field.name), Map.fetch!(previous, unquote(field.name)))
            end
        end
      end

    quote do
      defp derive_model(previous, base) do
        _ = previous
        model = base
        unquote_splicing(builders)
        model
      end
    end
  end

  defp block_forms(nil), do: []
  defp block_forms({:__block__, _, fields}), do: fields
  defp block_forms(field), do: [field]

  defp field!({:attr, _, [name, type, opts]}, env) when is_atom(name) and is_list(opts) do
    validate_name!(name, env)

    field = %{name: name, type: type, from: [], default: nil}

    if Keyword.has_key?(opts, :prop) do
      options = Keyword.delete(opts, :prop)

      unless opts[:prop] == true and
               Keyword.keys(options) -- [:default, :doc, :values, :examples, :include] == [],
             do: fail!(env, "expected prop: true with Phoenix attr options on #{name}")

      options =
        cond do
          type == :global -> Keyword.put_new(options, :default, quote(do: %{}))
          Keyword.has_key?(options, :default) -> options
          true -> Keyword.put(options, :required, true)
        end

      Map.merge(field, %{kind: :prop, options: options})
    else
      model_field!(field, opts, env)
    end
  end

  defp field!(_, env), do: fail!(env, "expected an attr in model")

  defp model_field!(%{name: name} = field, opts, env) do
    case Enum.sort(Keyword.keys(opts)) do
      [:default] ->
        Map.merge(field, %{kind: :local, default: opts[:default]})

      keys when keys in [[:via], [:from, :via]] ->
        from = Keyword.get(opts, :from, [])

        unless is_list(from) and Enum.all?(from, &is_atom/1),
          do: fail!(env, "from must list model attrs")

        {target, check} = DomainContract.Component.target!(opts[:via], length(from), env)
        Map.merge(field, %{kind: :derived, from: from, check: check, target: target})

      _ ->
        fail!(env, "expected prop: true, default: value, or via: capture on #{name}")
    end
  end

  defp fail!(env, message),
    do: raise(CompileError, file: env.file, line: env.line, description: message)
end

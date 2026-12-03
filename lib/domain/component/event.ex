defmodule Domain.Component.Event do
  @moduledoc false

  def route!(name, {_, _, 1}, _) when name != :edit, do: {:named, Atom.to_string(name)}
  def route!(name, {_, _, 2}, _), do: {:field, Atom.to_string(name)}

  def route!(_, _, env) do
    raise CompileError,
      file: env.file,
      line: env.line,
      description: "use a named event with /1 or an edit field with /2; edit is reserved"
  end

  def wire_name({:named, name}), do: name
  def wire_name({:field, _}), do: "edit"

  # Looking up the transition first lets unrelated hooks skip constructing a model.
  def decoder([]), do: nil

  def decoder(events) do
    fields = for {{:field, name}, _} <- events, do: name

    quote do
      unquote_splicing(Enum.map(events, &clause/1))

      unquote(
        if fields != [] do
          quote do
            defp transition("edit", %{"_target" => [field]}) when field in unquote(fields),
              do: {:skip, :halt}
          end
        end
      )

      defp transition(_, _), do: {:skip, :cont}
    end
  end

  defp clause({{:named, name}, target}) do
    quote do
      defp transition(unquote(name), _params),
        do: fn model ->
          unquote(Domain.call(target, [quote(do: model)]))
        end
    end
  end

  defp clause({{:field, name}, target}) do
    quote do
      defp transition("edit", %{"_target" => [unquote(name)], unquote(name) => value})
           when is_binary(value),
           do: fn model ->
             unquote(Domain.call(target, [quote(do: value), quote(do: model)]))
           end
    end
  end
end

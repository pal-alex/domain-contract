defmodule DomainContractTest do
  use ExUnit.Case, async: true

  defmodule Double do
    use DomainContract.Action
    def answer, do: 42
    def double(number), do: twice(number)
    def sum(a, b, c), do: a + b + c
    defp twice(number), do: number * 2
  end

  defmodule Calculator do
    use DomainContract
    action(:double, &Double.double/1)

    contract do
      action(:value, &Double.answer/0)
      action(:value, &Double.sum/3)
    end
  end

  test "a registered action is an ordinary function with the implementation's return value" do
    assert Calculator.double(21) == 42
    assert Calculator.value() == 42
    assert Calculator.value(1, 2, 3) == 6
    assert Calculator.__info__(:functions) == [double: 1, value: 0, value: 3]
  end

  test "a domain exposes only its declared actions" do
    error =
      assert_raise CompileError, fn ->
        defmodule OpenDomain do
          use DomainContract
          action(:double, &Double.double/1)
          def shortcut(_, value), do: value
        end
      end

    assert error.description == "declare DomainContractTest.OpenDomain.shortcut/2 with action/2"
  end

  test "registration rejects duplicate names and non-actions" do
    assert_raise CompileError, ~r/duplicate action/, fn ->
      defmodule Duplicate do
        use DomainContract
        action(:double, &Double.double/1)

        contract do
          action(:double, &Double.double/1)
        end
      end
    end

    assert_raise CompileError, ~r/expected a literal/, fn ->
      defmodule Invalid do
        use DomainContract
        action(:fetch, Map)
      end
    end
  end

  test "macro declarations check kind, visibility, every public arity and unrelated exports" do
    cases = [
      {"macro lookup/1", "", "missing local public macro"},
      {"macro lookup/1", "def lookup(x), do: x", "missing local public macro"},
      {"macro lookup/1", "defmacrop lookup(x), do: x\ndef call(x), do: lookup(x)",
       "missing local public macro"},
      {"macro lookup/1", "defmacro lookup(x \\\\ nil), do: x", ".lookup/0"},
      {"", "defmacro __using__(_), do: :ok", ".__using__/1"},
      {"macro lookup/1", "defmacro lookup(x), do: x\ndef leak, do: :oops",
       "leak/0 with action/2"},
      {"action :lookup, &lookup/1", "defmacro lookup(x), do: x", "missing local action"},
      {"macro lookup/1\nmacro lookup/1", "", "duplicate macro"},
      {"macro lookup/255", "", "local macro name/arity"},
      {"macro Other.lookup/1", "", "local macro name/arity"},
      {"macro lookup/count", "", "local macro name/arity"}
    ]

    for {{declarations, definition, message}, index} <- Enum.with_index(cases) do
      error =
        assert_raise CompileError, fn ->
          Code.compile_string("""
          defmodule InvalidMacroContract#{index} do
            use DomainContract
            contract do
              #{declarations}
            end
            #{definition}
          end
          """)
        end

      assert error.description =~ message
    end
  end
end

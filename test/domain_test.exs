defmodule DomainTest do
  use ExUnit.Case, async: true

  defmodule Double do
    use Domain.Action
    def double(number, _context), do: twice(number)
    defp twice(number), do: number * 2
  end

  defmodule Calculator do
    use Domain
    action(:double, &Double.double/2)
  end

  test "a registered action is an ordinary function with the implementation's return value" do
    assert Calculator.double(21, nil) == 42
    assert Calculator.__info__(:functions) == [double: 2]
  end

  test "a domain exposes only its declared actions" do
    error =
      assert_raise CompileError, fn ->
        defmodule OpenDomain do
          use Domain
          action(:double, &Double.double/2)
          def shortcut(_, value), do: value
        end
      end

    assert error.description == "declare DomainTest.OpenDomain.shortcut/2 with action/2"
  end

  test "registration rejects duplicate names and non-actions" do
    assert_raise CompileError, ~r/duplicate action/, fn ->
      defmodule Duplicate do
        use Domain
        action(:double, &Double.double/2)
        action(:double, &Double.double/2)
      end
    end

    assert_raise CompileError, ~r/expected a literal/, fn ->
      defmodule Invalid do
        use Domain
        action(:fetch, Map)
      end
    end
  end
end

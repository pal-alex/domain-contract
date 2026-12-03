defmodule Domain.AsyncActionTest do
  use ExUnit.Case, async: true

  defmodule Transport do
    def start(input, caller, %{operation: key}), do: {:accepted, key, input, caller}

    def start_task(input, balance, %{on_success: callback}) do
      Task.async(fn -> callback.(input, balance) end)
    end

    def credit(amount, balance), do: balance + amount
    def debit(amount, balance), do: balance - amount
  end

  defmodule Ledger do
    use Domain
    action(:balance_after_credit, &Transport.credit/2)
    async_action(:credit, start: &Transport.start/3, on_success: &Transport.credit/2)
    async_action(:task_credit, start: &Transport.start_task/3, on_success: &Transport.credit/2)
    async_action(:debit, start: &Transport.start/3, on_success: &Transport.debit/2)
  end

  defmodule Delivery do
    require Domain

    def apply_result(key, amount, balance) do
      with {:ok, handler} <- Domain.fetch_on_success(Ledger, key),
           do: handler.(amount, balance)
    end
  end

  test "the submitted key routes the result using the state at delivery" do
    assert {:accepted, key, 5, :owner} = Ledger.debit(5, :owner)
    assert key == "debit"
    assert Delivery.apply_result(key, 5, 20) == 15
    assert Delivery.apply_result("credit", 5, 20) == 25
    assert Delivery.apply_result("unknown", 5, 20) == :error
    assert Delivery.apply_result("balance_after_credit", 5, 20) == :error

    assert Ledger.__info__(:functions) == [
             balance_after_credit: 2,
             credit: 2,
             debit: 2,
             task_credit: 2
           ]
  end

  test "a local task receives the declared callback directly" do
    assert Ledger.task_credit(7, 10) |> Task.await() == 17
  end

  test "only a domain can supply the callbacks" do
    assert_raise CompileError, ~r/Map must use Domain/, fn ->
      defmodule InvalidSource do
        require Domain
        def lookup(key), do: Domain.fetch_on_success(Map, key)
      end
    end
  end

  test "incomplete routes and invalid targets fail at compile time" do
    start = "&Transport.start/3"
    success = "&Transport.credit/2"
    register = "async_action(:credit, start: #{start}, on_success: #{success})"

    for {body, reason} <- [
          {"async_action(:credit, start: #{start})", "requires start:"},
          {"async_action(:credit, start: &Transport.start/2, on_success: #{success})",
           "function/3"},
          {"async_action(:credit, start: #{start}, on_success: &Transport.missing/2)",
           "undefined action target"},
          {"#{register}\n#{register}", "duplicate action"}
        ] do
      error =
        assert_raise CompileError, fn ->
          Code.compile_string("""
          defmodule InvalidAsyncDeclaration do
            use Domain
            alias Domain.AsyncActionTest.Transport
            #{body}
          end
          """)
        end

      assert error.description =~ reason
    end
  end
end

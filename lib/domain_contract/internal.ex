defmodule DomainContract.Internal do
  @moduledoc """
  Restricts the public functions of a helper to named callers in its Mix application.

      use DomainContract.Internal, callers: [Ledger.Posting]

  Each public definition needs a static call or capture from an allowed module.
  Private helpers can be added freely. A function with defaults is one definition.
  The compiler checks application modules and references from dependent applications
  using the DomainContract compiler, including incremental builds. Caller lists describe
  static references. Fully dynamic dispatch is outside the check.
  """

  defmacro __using__(options) do
    env = __CALLER__
    DomainContract.check_compiler!(env)

    callers =
      case options do
        [callers: [_ | _] = names] ->
          # A caller declaration describes an incoming edge. It must not introduce
          # a compile-time dependency on the module that will call this helper.
          Enum.map(names, &Macro.expand(&1, %{env | tracers: [], lexical_tracker: nil}))

        _ ->
          raise ArgumentError, "expected use DomainContract.Internal, callers: [Module, ...]"
      end

    unless Enum.all?(callers, &(is_atom(&1) and &1 not in [nil, true, false, env.module])) and
             Enum.uniq(callers) == callers do
      raise ArgumentError, "expected distinct caller modules other than #{inspect(env.module)}"
    end

    quote do
      Module.register_attribute(__MODULE__, :domain_contract_internal_callers, persist: true)
      @domain_contract_internal_callers unquote(callers)
    end
  end
end

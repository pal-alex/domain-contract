defmodule DomainContract.Action do
  @moduledoc """
  A Boundary whose public functions must all be declared by a domain.
  Use ordinary named functions and private helpers.
  """

  defmacro __using__(options) do
    DomainContract.check_compiler!(__CALLER__)

    quote do
      use Boundary, unquote(options)
      Module.register_attribute(__MODULE__, :domain_contract_implementation, persist: true)
      @domain_contract_implementation true
    end
  end
end

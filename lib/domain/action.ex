defmodule Domain.Action do
  @moduledoc """
  A Boundary whose public functions must all be declared by a domain.
  Use ordinary named functions and private helpers.
  """

  defmacro __using__(options) do
    Domain.check_compiler!(__CALLER__)

    quote do
      use Boundary, unquote(options)
      Module.register_attribute(__MODULE__, :domain_implementation, persist: true)
      @domain_implementation true
    end
  end
end

# DomainContract 4

DomainContract declares the public functions of an Elixir domain and the model,
renderer and events of a Phoenix component. Callers invoke ordinary named
functions. Boundary checks dependencies between domains, and the DomainContract
compiler checks references to action implementations and component renderers.

## Install from Git

Add the library to the application's Mix dependencies. Enable Boundary before
the Elixir compiler and DomainContract after it. The tracer records calls made
while evaluating module bodies.

```elixir
def project do
  [
    app: :my_app,
    version: "0.1.0",
    compilers: [:boundary] ++ Mix.compilers() ++ [:domain_contract],
    elixirc_options: [tracers: [Mix.Tasks.Compile.DomainContract]],
    deps: [
      {:boundary, "~> 0.11", runtime: false},
      {:domain_contract, github: "pal-alex/domain-contract", branch: "release/domain-contract-4", runtime: false}
    ]
  ]
end
```

Run `mix compile --warnings-as-errors` to enforce Boundary warnings during
verification. Applications using the component adapters also declare
`phoenix_live_view` in their own dependencies.

## Domain actions

```elixir
defmodule Ledger do
  use DomainContract

  contract do
    action :balance, &balance/1
  end

  def balance(%{credits: credits, debits: debits}), do: credits - debits
end
```

Call `Ledger.balance(account)` directly. An action can also capture an
implementation in another module, such as `action :balance, &Totals.balance/1`.
Mark that implementation with `use DomainContract.Action` to check its public
exports. Use `DomainContract.Internal` with `callers: [...]` to restrict the
callers of an internal helper.

## Local public macros

On the 4.x release branch, a domain can declare its compile-time API alongside
its actions. List every exported macro arity, including arities introduced by
default arguments.

```elixir
defmodule Ledger.Schema do
  use DomainContract, macros: [field: 2, field: 3]

  defmacro field(name, type, opts \\ []) do
    quote do
      @fields {unquote(name), unquote(type), unquote(opts)}
    end
  end
end
```

The compiler checks each signature against a public `defmacro` in the same
module. Use `action/2` for its public functions. The `:macros` option also
works with `boundary: :inherit` and `callbacks:`.

## Generated CLDR backends

For applications using `require_contracts: true`, name each generated ex_cldr
backend in the application's Mix project options.

```elixir
domain_contract: [
  require_contracts: true,
  cldr_backends: [Solokeeper.Cldr]
]
```

Give each backend a dedicated file under `lib/` with a single module declaration,
an optional literal `@moduledoc`, and `use Cldr` with literal options.

```elixir
defmodule Solokeeper.Cldr do
  @moduledoc false
  use Cldr, locales: ["en", "uk"], default_locale: "en",
    providers: [Cldr.Number, Cldr.Calendar, Cldr.DateTime]
end
```

The compiler verifies the backend source and its compiled CLDR metadata. The
declaration covers the backend and its descendants emitted from that file.
Put handwritten child modules in their own files with their own contracts.
Protocol implementations can use the existing `callbacks:` configuration.

## Phoenix components

`DomainContract.Component.Html` generates a function component with an
`html/1` entry. `DomainContract.Component.Live` generates a stateful component
with a `live/1` entry. Use `DomainContract.LiveView` for routed pages.

```elixir
defmodule Dashboard.Counter do
  use DomainContract.Component.Html

  contract do
    model do
      attr :count, :integer, prop: true
    end

    event :increment, &increment/1
    render &template/1
  end

  defp increment(socket), do: assign(socket, :count, socket.assigns.count + 1)

  defp template(assigns) do
    ~H"""
    <button phx-click="increment">{@count}</button>
    """
  end
end

defmodule Dashboard.Page do
  use DomainContract.LiveView
  attach_html Dashboard.Counter

  contract do
    model do
      attr :count, :integer, default: 0
    end

    mount &open/3
    render &template/1
  end

  defp open(_params, _session, socket), do: socket

  defp template(assigns) do
    ~H"""
    <Dashboard.Counter.html count={@count} />
    """
  end
end
```

`attach_html` installs the child's declared `event` and `async` handlers on
the owner's socket at mount. The owner checks changes to its model. An
`event` handler receives the socket, or the browser params and socket for
a two-argument capture. It can return a socket or `{:reply, payload, socket}`.

## Upgrading from 3.x

Replace each `operation` with an `action` capture and call its named function.
Move cross-domain dependencies to Boundary. Version 4 removes the v3 entity
and wire-schema DSL, runtime dispatcher, schema store and JSON export tasks.
Replace v3 `use Domain` and `Domain.Component.*` names with `DomainContract`
and `DomainContract.Component.*`. Configure the compiler and tracer as shown
above. The previous API remains available at tag `v3.0.2`.

Run `mix deps.get` and `mix verify` in this repository to check formatting,
compile with warnings as errors and run the test suite.

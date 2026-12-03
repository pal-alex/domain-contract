defmodule Domain.ComponentContractTest do
  use ExUnit.Case, async: false

  test "a component requires a single contract, model and renderer" do
    contract = "contract do\nmodel do end\nrender &template/1\nend"

    for {body, message} <- [
          {"", "declare contract do"},
          {contract <> "\n" <> contract, "declare contract once"},
          {"contract do\nmodel do end\nend", "declare exactly one render"},
          {"contract do\nrender &template/1\nend", "declare exactly one model"},
          {"contract do\nmodel do end\nrender &missing/1\nend", "expected defp missing/1"}
        ] do
      assert_raise CompileError, ~r/#{Regex.escape(message)}/, fn ->
        Code.compile_string("""
        defmodule Fixture.Incomplete do
          use Domain.Component.Html
          #{body}
          defp template(assigns), do: ~H|<p />|
        end
        """)
      end
    end
  end

  @tag :tmp_dir
  test "the compiler closes callback and implementation bypasses on an incremental build", %{
    tmp_dir: dir
  } do
    on_exit(fn -> File.rm_rf!(dir) end)
    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Fixture.MixProject do
      use Mix.Project
      def project do
        [app: :component_fixture, version: "0.1.0",
         compilers: [:boundary] ++ Mix.compilers() ++ [:domain_contract],
         elixirc_options: [tracers: [Mix.Tasks.Compile.DomainContract]]]
      end
    end
    """)

    File.write!(Path.join(dir, "lib/draft.ex"), """
    defmodule Fixture.Draft do
      def edit(value, model), do: %{model | text: value}
      def label, do: "Draft"
      def address(id), do: "editor-" <> id
    end
    """)

    component = fn declarations, extra ->
      File.write!(Path.join(dir, "lib/editor.ex"), """
      defmodule Fixture.Editor do
        use Domain.Component.Live
        contract do
          model do
            attr :text, :string, default: ""
            attr :label, :string, via: &Fixture.Draft.label/0
          end
          render &template/1
          event :edit_text, &Fixture.Draft.edit/2
          action :id, &Fixture.Draft.address/1
          command :load, &Fixture.Draft.edit/2
          #{declarations}
        end
        defp title(label), do: label
        defp template(%{model: _} = assigns), do: ~H|<label>{title(@model.label)}<input name="edit_text" value={@model.text} phx-change="edit" phx-target={@myself} /></label>|
        #{extra}
      end
      """)
    end

    build = fn ->
      System.cmd("mix", ["compile", "--no-deps-check", "--no-prune-code-paths"],
        cd: dir,
        stderr_to_stdout: true,
        env: [{"ERL_LIBS", Path.join(Mix.Project.build_path(), "lib")}, {"ERL_FLAGS", "+S 2:2"}]
      )
    end

    component.("", "")
    assert {output, code} = build.()
    assert code == 0, output

    for {extra, message} <- [
          {"def handle_event(\"other\", _, s), do: {:noreply, s}",
           "declare transitions instead of handle_event/3"},
          {"def update(%{other: _}, s), do: {:ok, s}", "declare transitions instead of update/2"},
          {"def update_many(pairs), do: Enum.map(pairs, &elem(&1, 1))",
           "declare transitions instead of update_many/1"},
          {"def shortcut(value), do: value", "declare Fixture.Editor.shortcut/1 with action/2"},
          {"def id(:other), do: :other", "declare Fixture.Editor.id/1 with action/2"},
          {"def live(:other), do: :other", "declare Fixture.Editor.live/1 with action/2"},
          {"defmacro shortcut(value), do: value",
           "declare Fixture.Editor.shortcut/1 with action/2"},
          {"def __shortcut__(), do: :ok", "declare Fixture.Editor.__shortcut__/0 with action/2"},
          {"event :other, &Fixture.Draft.edit/2", "undefined function event/2"},
          {"def render(assigns), do: template(assigns)",
           "declare render &template/1 in contract"},
          {"defp template(%{install: s}), do: Phoenix.LiveView.attach_hook(s, :other, :handle_event, fn _, _, s -> {:cont, s} end)",
           "declare transitions instead of attaching a hook"}
        ] do
      component.("", extra)
      assert {error, 1} = build.()
      assert error =~ message, error
    end

    for {declaration, message} <- [
          {"action :load, &Fixture.Draft.edit/2", "conflicting action and command"},
          {"event :edit_text, &Fixture.Draft.edit/2", "duplicate transition"},
          {"command :missing, &Fixture.Draft.unknown/2", "undefined action target"},
          {"render &template/1", "declare exactly one render"},
          {"event :missing, &missing/2", "expected defp missing/2"},
          {"action :missing, &title/2", "expected defp title/2"},
          {"command :missing, &title/1", "expected a local function/2"},
          {"defp helper(), do: :ok", "invalid contract declaration"}
        ] do
      component.(declaration, "")
      assert {error, 1} = build.()
      assert error =~ message, error
    end

    component.("", "")

    for {call, message} <- [
          {"Fixture.Draft.edit(value, model)", "bypasses its domain declaration"},
          {"Fixture.Draft.address({value, model})", "bypasses its domain declaration"},
          {"Phoenix.LiveView.send_update(Fixture.Editor, id: value, domain_command: {:load, model})",
           "use a declared command"}
        ] do
      File.write!(Path.join(dir, "lib/neighbor.ex"), """
      defmodule Fixture.Neighbor do
        def bypass(value, model), do: #{call}
      end
      """)

      assert {error, 1} = build.()
      assert error =~ message, error
    end

    File.write!(Path.join(dir, "lib/neighbor.ex"), """
    defmodule Fixture.Neighbor do
      def load(id, text), do: Fixture.Editor.load(Fixture.Editor.id(id), text)
    end
    """)

    assert {output, code} = build.()
    assert code == 0, output

    File.write!(Path.join(dir, "lib/view.ex"), """
    defmodule Fixture.View do
      use Phoenix.Component
      def template(assigns), do: ~H|<input phx-change="edit" name="edit_text" value={@text} />|
    end
    """)

    panel = fn extra ->
      File.write!(Path.join(dir, "lib/panel.ex"), """
      defmodule Fixture.Panel do
        use Domain.Component.Html
        contract do
          model do
            attr :text, :string, default: ""
            attr :label, :string, via: &Fixture.Draft.label/0
          end
          render &Fixture.View.template/1
          action :label, &Fixture.Draft.label/0
          event :edit_text, &edit/2
          event :reset, &reset/1
        end
        defp edit(value, model), do: %{model | text: value}
        defp reset(model), do: edit("", model)
        #{extra}
      end
      """)
    end

    host = fn attachment ->
      File.write!(Path.join(dir, "lib/host.ex"), """
      defmodule Fixture.Host do
        use Phoenix.LiveView
        import Domain.Component.Html, only: [attach_html: 1]
        #{attachment}
        def render(assigns), do: ~H|<Fixture.Panel.html text={@text} />|
      end
      """)
    end

    binding = "attach_html Fixture.Panel"
    panel.("")
    host.(binding)
    assert {output, code} = build.()
    assert code == 0, output

    for {extra, message} <- [
          {"defp domain_event(_, _, socket), do: {:halt, socket}",
           "declare transitions instead of domain_event/3"},
          {"def on_mount(_, _, _, s), do: {:cont, s}",
           "declare transitions instead of on_mount/4"},
          {"def html(:other), do: :other", "declare Fixture.Panel.html/1"},
          {"defp domain_render(assigns), do: Fixture.View.template(assigns)",
           "declare transitions instead of domain_render/1"},
          {"action :other, &Fixture.Draft.address/1", "undefined function action/2"},
          {"command :load, &Fixture.Draft.edit/2", "undefined function command/2"}
        ] do
      panel.(extra)
      assert {error, 1} = build.()
      assert error =~ message, error
    end

    panel.("")

    for {attachment, message} <- [
          {"", "declare attach_html for Fixture.Panel"},
          {"on_mount({Fixture.Panel, :domain_html})", "declare attach_html for Fixture.Panel"},
          {"attach_html Fixture.Editor", "must be an Html component with events"},
          {binding <> "\n" <> binding, "both handle"}
        ] do
      host.(attachment)
      assert {error, 1} = build.()
      assert error =~ message, error
    end

    host.(binding)

    File.write!(Path.join(dir, "lib/neighbor.ex"), """
    defmodule Fixture.Neighbor do
      def render(assigns), do: Fixture.View.template(assigns)
    end
    """)

    assert {error, 1} = build.()
    assert error =~ "bypasses its domain declaration", error
    File.rm!(Path.join(dir, "lib/neighbor.ex"))
    assert {output, code} = build.()
    assert code == 0, output
  end
end
